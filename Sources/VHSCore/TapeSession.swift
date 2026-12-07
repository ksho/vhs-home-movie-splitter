import CryptoKit
import Foundation

/// Identifies a tape by what is in the file, not what it is called, so a
/// session survives the file being renamed or moved.
///
/// It is the size, the duration, and a hash of the first, middle and last
/// megabyte. Reading three megabytes is quick even on a very large capture,
/// and a re-captured or edited file differs in at least one of them.
public struct TapeFingerprint: Codable, Equatable, Sendable {
    public var size: Int64
    public var duration: Double
    public var contentHash: String

    public init(size: Int64, duration: Double, contentHash: String) {
        self.size = size
        self.duration = duration
        self.contentHash = contentHash
    }

    static let blockSize: Int64 = 1_048_576

    public static func compute(for url: URL, duration: Double) throws -> TapeFingerprint {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0

        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        let middle = max(0, size / 2 - blockSize / 2)
        let last = max(0, size - blockSize)
        let offsets: [Int64] = [0, middle, last]

        var hasher = SHA256()
        for offset in offsets {
            try handle.seek(toOffset: UInt64(offset))
            if let block = try handle.read(upToCount: Int(blockSize)) {
                hasher.update(data: block)
            }
        }
        let digest = hasher.finalize()
        let hash = digest.map { String(format: "%02x", $0) }.joined()

        // Rounded to the millisecond so the same file probed twice agrees.
        let rounded = (duration * 1000).rounded() / 1000
        return TapeFingerprint(size: size, duration: rounded, contentHash: hash)
    }
}

public enum TapeSessionError: LocalizedError, Equatable {
    case unreadable(String)
    case unsupportedVersion(found: Int, supported: Int)
    case wrongTape

    public var errorDescription: String? {
        switch self {
        case .unreadable(let detail):
            return "The session file could not be read: \(detail)"
        case .unsupportedVersion(let found, let supported):
            return """
            The session file is version \(found), but this tool reads version \
            \(supported). It was left untouched; use the tool that wrote it, or \
            move the file aside to start a new session.
            """
        case .wrongTape:
            return """
            The session file belongs to a different tape: the size, length or \
            content of this file does not match. It was left untouched.
            """
        }
    }
}

/// A tape's review decisions, saved apart from the sample cache so that
/// analysing the tape again never discards them.
public struct TapeSession: Codable, Equatable, Sendable {

    public static let currentVersion = 1

    public var version: Int
    public var fingerprint: TapeFingerprint
    /// Every edit in the order it was made.
    public var edits: [TapeEdit]

    public init(fingerprint: TapeFingerprint, edits: [TapeEdit] = [], version: Int = TapeSession.currentVersion) {
        self.version = version
        self.fingerprint = fingerprint
        self.edits = edits
    }

    public mutating func append(_ edit: TapeEdit) {
        edits.append(edit)
    }

    /// Takes back the last edit, which is all undo is.
    @discardableResult
    public mutating func undo() -> TapeEdit? {
        edits.popLast()
    }

    public func applied(to analysis: TapeAnalysis, settings: DetectionSettings = .default) -> EditedTape {
        TapeEditor.apply(edits, to: analysis, settings: settings)
    }

    // MARK: - File

    /// Reads the session at `url`, or starts an empty one when there is no
    /// file yet. A file of another version, or for another tape, is refused
    /// rather than ignored: ignoring it would quietly drop someone's work.
    public static func loadOrCreate(at url: URL, fingerprint: TapeFingerprint) throws -> TapeSession {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return TapeSession(fingerprint: fingerprint)
        }

        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw TapeSessionError.unreadable(error.localizedDescription)
        }

        // The version is read on its own first: a newer file may have a shape
        // this code cannot decode, and should be refused for its version, not
        // for a confusing decoding error.
        struct VersionOnly: Decodable {
            var version: Int
        }
        let decoder = JSONDecoder()
        let found: VersionOnly
        do {
            found = try decoder.decode(VersionOnly.self, from: data)
        } catch {
            throw TapeSessionError.unreadable("it has no version number")
        }
        guard found.version == currentVersion else {
            throw TapeSessionError.unsupportedVersion(found: found.version, supported: currentVersion)
        }

        let session: TapeSession
        do {
            session = try decoder.decode(TapeSession.self, from: data)
        } catch {
            throw TapeSessionError.unreadable(error.localizedDescription)
        }
        guard session.fingerprint == fingerprint else {
            throw TapeSessionError.wrongTape
        }
        return session
    }

    public func save(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        try data.write(to: url, options: .atomic)
    }
}
