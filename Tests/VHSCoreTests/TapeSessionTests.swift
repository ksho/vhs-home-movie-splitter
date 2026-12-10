import XCTest
@testable import VHSCore

final class TapeSessionTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TapeSessionTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func file(_ name: String, bytes: Int, patching patches: [Int: UInt8] = [:]) throws -> URL {
        var data = Data(repeating: 7, count: bytes)
        for (offset, value) in patches { data[offset] = value }
        let url = directory.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private func analysis() -> TapeAnalysis {
        let settings = DetectionSettings.default
        let gaps: [Gap] = [
            Gap(start: 100, end: 104, kind: .black, audio: .silent),
            Gap(start: 300, end: 304, kind: .black, audio: .silent),
        ]
        let info = MediaInfo(
            duration: 600,
            videoCodec: "avc1",
            width: 720,
            height: 480,
            nominalFrameRate: 29.97,
            hasAudio: true,
            passthroughFileExtension: "mp4"
        )
        let segments = GapDetector.partition(gaps: gaps, duration: 600, settings: settings)
        return TapeAnalysis(
            sourceURL: URL(fileURLWithPath: "/tmp/tape.mp4"),
            info: info,
            samples: [],
            segments: segments,
            gaps: gaps
        )
    }

    private func shape(_ edited: EditedTape) -> [String] {
        edited.analysis.segments.map { "\($0.start)|\($0.end)|\($0.isEnabled)|\($0.name ?? "")" }
    }

    private let fingerprint = TapeFingerprint(size: 10, duration: 60, contentHash: "abc")

    func testFingerprintIgnoresTheFileNameAndFollowsTheContent() throws {
        let size = 3_000_000
        let original = try file("tape-a.mp4", bytes: size)
        let first = try TapeFingerprint.compute(for: original, duration: 120.0004)

        let renamed = directory.appendingPathComponent("renamed.mov")
        try FileManager.default.moveItem(at: original, to: renamed)
        let second = try TapeFingerprint.compute(for: renamed, duration: 120.0004)
        XCTAssertEqual(first, second)

        let changed = try file("tape-b.mp4", bytes: size, patching: [size / 2: 9])
        let third = try TapeFingerprint.compute(for: changed, duration: 120.0004)
        XCTAssertNotEqual(first, third)
        XCTAssertEqual(first.size, third.size)
        XCTAssertNotEqual(first.contentHash, third.contentHash)
    }

    func testFingerprintDiffersWhenSizeOrDurationDiffers() throws {
        let a = try file("a.mp4", bytes: 2_000_000)
        let b = try file("b.mp4", bytes: 2_000_001)
        let base = try TapeFingerprint.compute(for: a, duration: 60)
        let longer = try TapeFingerprint.compute(for: b, duration: 60)
        let otherLength = try TapeFingerprint.compute(for: a, duration: 61)
        XCTAssertNotEqual(base, longer)
        XCTAssertNotEqual(base, otherLength)
    }

    func testSessionRoundTripsThroughAFile() throws {
        var session = TapeSession(fingerprint: fingerprint)
        session.append(.rejectCut(at: 750))
        session.append(.moveCut(from: 10, to: 12))
        session.append(.renameSegment(at: 5, name: "Beach"))

        let url = directory.appendingPathComponent("tape.session.json")
        try session.save(to: url)
        let loaded = try TapeSession.loadOrCreate(at: url, fingerprint: fingerprint)
        XCTAssertEqual(loaded, session)
        XCTAssertEqual(loaded.version, TapeSession.currentVersion)
    }

    func testMissingFileStartsAnEmptySession() throws {
        let url = directory.appendingPathComponent("none.json")
        let session = try TapeSession.loadOrCreate(at: url, fingerprint: fingerprint)
        XCTAssertTrue(session.edits.isEmpty)
        XCTAssertEqual(session.fingerprint, fingerprint)
    }

    func testUnknownVersionIsRefusedWithAMessage() throws {
        let url = directory.appendingPathComponent("future.json")
        let text = "{\"version\": 99, \"somethingNew\": [1, 2, 3]}"
        try text.write(to: url, atomically: true, encoding: .utf8)

        XCTAssertThrowsError(try TapeSession.loadOrCreate(at: url, fingerprint: fingerprint)) { error in
            XCTAssertEqual(
                error as? TapeSessionError,
                TapeSessionError.unsupportedVersion(found: 99, supported: TapeSession.currentVersion)
            )
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("99"), message)
        }
        // Refused, not rewritten.
        let after = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(after, text)
    }

    func testAnOlderVersionIsRefusedAndLeftUntouched() throws {
        let url = directory.appendingPathComponent("older.json")
        let text = "{\"version\": 1, \"edits\": []}"
        try text.write(to: url, atomically: true, encoding: .utf8)

        XCTAssertThrowsError(try TapeSession.loadOrCreate(at: url, fingerprint: fingerprint)) { error in
            XCTAssertEqual(
                error as? TapeSessionError,
                TapeSessionError.unsupportedVersion(found: 1, supported: TapeSession.currentVersion)
            )
        }
        let after = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(after, text)
    }

    func testSessionForAnotherTapeIsRefused() throws {
        var session = TapeSession(fingerprint: fingerprint)
        session.append(.addCut(at: 5))
        let url = directory.appendingPathComponent("tape.session.json")
        try session.save(to: url)

        let other = TapeFingerprint(size: 11, duration: 60, contentHash: "abc")
        XCTAssertThrowsError(try TapeSession.loadOrCreate(at: url, fingerprint: other)) { error in
            XCTAssertEqual(error as? TapeSessionError, TapeSessionError.wrongTape)
        }
    }

    func testUndoAfterThreeEditsRestoresTheStateAfterTwo() {
        let tape = analysis()
        let settings = DetectionSettings.default
        var session = TapeSession(fingerprint: fingerprint)
        session.append(.rejectCut(at: 102))
        session.append(.addCut(at: 50))
        let afterTwo = shape(session.applied(to: tape, settings: settings))

        session.append(.excludeSegment(at: 200, start: 50, end: 300.5))
        let afterThree = shape(session.applied(to: tape, settings: settings))
        XCTAssertNotEqual(afterTwo, afterThree)

        let removed = session.undo()
        XCTAssertEqual(removed, TapeEdit.excludeSegment(at: 200, start: 50, end: 300.5))
        XCTAssertEqual(session.edits.count, 2)
        XCTAssertEqual(shape(session.applied(to: tape, settings: settings)), afterTwo)
    }

    func testUndoOnAnEmptySessionDoesNothing() {
        var session = TapeSession(fingerprint: fingerprint)
        XCTAssertNil(session.undo())
    }

    func testEditsSurviveSavingAndReplayingOverAFreshAnalysis() throws {
        var session = TapeSession(fingerprint: fingerprint)
        session.append(.rejectCut(at: 102))
        let url = directory.appendingPathComponent("tape.session.json")
        try session.save(to: url)

        let loaded = try TapeSession.loadOrCreate(at: url, fingerprint: fingerprint)
        let edited = loaded.applied(to: analysis(), settings: .default)
        XCTAssertEqual(edited.analysis.segments.count, 2)
        XCTAssertTrue(edited.analysis.ledger.check().isClean)
    }
}
