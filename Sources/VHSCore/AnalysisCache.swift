import CryptoKit
import Foundation

/// Persists the expensive part of analysis.
///
/// Decoding a multi-gigabyte tape takes minutes; re-running detection over
/// already-computed samples takes milliseconds. Caching the samples is what
/// makes threshold tuning practical — change a number, see the new
/// segmentation immediately, without touching the source file again.
public struct AnalysisCache: Sendable {

    /// Bumped whenever the shape or meaning of a stored entry changes, so an
    /// entry written by an older build is ignored rather than misread.
    public static let currentFormatVersion = 3

    /// The decoded frame samples. Expensive to make, and independent of
    /// everything about reading dates.
    public struct SamplesEntry: Codable, Sendable {
        public var formatVersion: Int
        public var samples: [FrameSample]
        public var info: MediaInfo
        public var samplingSettings: SamplingSettings

        public init(
            samples: [FrameSample],
            info: MediaInfo,
            samplingSettings: SamplingSettings,
            formatVersion: Int = AnalysisCache.currentFormatVersion
        ) {
            self.formatVersion = formatVersion
            self.samples = samples
            self.info = info
            self.samplingSettings = samplingSettings
        }
    }

    /// The settings that shape what text recognition reads off the tape.
    public struct ReadingSettings: Codable, Equatable, Sendable {
        public var numericOrder: NumericDateOrder
        public var sweepInterval: Double
        public var bottomStripFraction: Double

        public init(numericOrder: NumericDateOrder, sweepInterval: Double, bottomStripFraction: Double) {
            self.numericOrder = numericOrder
            self.sweepInterval = sweepInterval
            self.bottomStripFraction = bottomStripFraction
        }
    }

    /// The whole-tape timestamp sweep. Kept apart from the samples so that a
    /// run which only made samples can never hide the sweep from a later one.
    public struct ReadingsEntry: Codable, Sendable {
        public var formatVersion: Int
        public var observations: [CachedObservation]
        public var readingSettings: ReadingSettings

        public init(
            observations: [CachedObservation],
            readingSettings: ReadingSettings,
            formatVersion: Int = AnalysisCache.currentFormatVersion
        ) {
            self.formatVersion = formatVersion
            self.observations = observations
            self.readingSettings = readingSettings
        }
    }

    /// `StampObservation` is not `Codable` in its own right; this is its
    /// on-disk shape.
    public struct CachedObservation: Codable, Sendable {
        public var time: Double
        public var stamp: BurnInStamp

        public init(time: Double, stamp: BurnInStamp) {
            self.time = time
            self.stamp = stamp
        }
    }

    private let directory: URL

    public init(directory: URL? = nil) {
        if let directory {
            self.directory = directory
        } else {
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            self.directory = base.appendingPathComponent("VHSSplitter/Analysis", isDirectory: true)
        }
    }

    public func loadSamples(for url: URL, settings: SamplingSettings) -> SamplesEntry? {
        guard let path = samplesPath(for: url, settings: settings) else { return nil }
        guard let data = try? Data(contentsOf: path) else { return nil }
        guard let entry = try? JSONDecoder().decode(SamplesEntry.self, from: data) else { return nil }
        guard entry.formatVersion == Self.currentFormatVersion else { return nil }
        return entry
    }

    public func storeSamples(_ entry: SamplesEntry, for url: URL, settings: SamplingSettings) {
        guard let path = samplesPath(for: url, settings: settings) else { return }
        write(entry, to: path)
    }

    public func loadReadings(
        for url: URL,
        sampling: SamplingSettings,
        reading: ReadingSettings
    ) -> ReadingsEntry? {
        guard let path = readingsPath(for: url, sampling: sampling, reading: reading) else { return nil }
        guard let data = try? Data(contentsOf: path) else { return nil }
        guard let entry = try? JSONDecoder().decode(ReadingsEntry.self, from: data) else { return nil }
        guard entry.formatVersion == Self.currentFormatVersion else { return nil }
        return entry
    }

    public func storeReadings(
        _ entry: ReadingsEntry,
        for url: URL,
        sampling: SamplingSettings,
        reading: ReadingSettings
    ) {
        guard let path = readingsPath(for: url, sampling: sampling, reading: reading) else { return }
        write(entry, to: path)
    }

    public func clear() throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try FileManager.default.removeItem(at: directory)
    }

    private func samplesPath(for url: URL, settings: SamplingSettings) -> URL? {
        guard let parts = try? identityParts(for: url, settings: settings) else { return nil }
        return directory.appendingPathComponent("samples-\(hash(parts)).json")
    }

    private func readingsPath(
        for url: URL,
        sampling: SamplingSettings,
        reading: ReadingSettings
    ) -> URL? {
        guard var parts = try? identityParts(for: url, settings: sampling) else { return nil }
        parts.append(reading.numericOrder.rawValue)
        parts.append(String(reading.sweepInterval))
        parts.append(String(reading.bottomStripFraction))
        return directory.appendingPathComponent("readings-\(hash(parts)).json")
    }

    /// Written to a temporary file and moved into place, so a crash or a full
    /// disk leaves the old entry or none, never half of one.
    private func write<T: Encodable>(_ entry: T, to path: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(entry) else { return }
        try? data.write(to: path, options: .atomic)
    }

    /// File identity plus the settings that produced the samples, so a changed
    /// sample rate never silently reuses the wrong data. Detection thresholds
    /// are deliberately excluded — those replay from cache, which is the
    /// entire point. The format version is part of the stored entry, not the
    /// key, so an old entry is found and rejected rather than left to pile up
    /// unnoticed under a new name.
    private func identityParts(for url: URL, settings: SamplingSettings) throws -> [String] {
        // Asked of the file system each time. A URL remembers the size and
        // date it last reported, so asking the URL would miss a file that
        // changed while the same URL value was still in use.
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0

        var parts: [String] = []
        parts.append(url.standardizedFileURL.path)
        parts.append(String(size))
        parts.append(String(format: "%.0f", modified))
        parts.append(String(settings.samplesPerSecond))
        parts.append(String(settings.analysisWidth))
        parts.append(String(settings.analysisHeight))
        return parts
    }

    private func hash(_ parts: [String]) -> String {
        let digest = SHA256.hash(data: Data(parts.joined(separator: "|").utf8))
        return hexString(digest)
    }
}

/// A digest as lowercase hexadecimal.
func hexString<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
    digest.map { String(format: "%02x", $0) }.joined()
}
