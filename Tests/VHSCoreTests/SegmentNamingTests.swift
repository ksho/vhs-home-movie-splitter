import XCTest
@testable import VHSCore

final class SegmentNamingTests: XCTestCase {

    private let namer = SegmentNamer()

    /// A real label from the collection: a whole cassette, not a date.
    private let tapeName = "08. Home Movies 7-6-90 - 12-12-92"

    private func segment(
        date: DatedStamp? = nil,
        start: Double = 0,
        end: Double = 60,
        isEnabled: Bool = true
    ) -> Segment {
        Segment(
            start: start,
            end: end,
            startReason: .startOfTape,
            endReason: .endOfTape,
            date: date,
            isEnabled: isEnabled
        )
    }

    private func dated(
        _ year: Int, _ month: Int, _ day: Int,
        source: DateSource = .burnIn
    ) -> DatedStamp {
        DatedStamp(
            stamp: BurnInStamp(year: year, month: month, day: day),
            source: source,
            confidence: 1.0
        )
    }

    // MARK: - Shape

    func testConfirmedReadingNamesTheSegmentByDate() {
        let names = namer.filenames(
            for: [segment(date: dated(1992, 4, 5))],
            fileExtension: "mp4",
            sourceName: tapeName
        )
        XCTAssertEqual(names, ["1992-04-05 - 01.mp4"])
    }

    func testSegmentWithoutAReadingIsNamedFromTheSourceAndItsPosition() {
        let names = namer.filenames(
            for: [segment(date: dated(1992, 4, 5)), segment(), segment()],
            fileExtension: "mp4",
            sourceName: tapeName
        )
        XCTAssertEqual(names, [
            "1992-04-05 - 01.mp4",
            "08. Home Movies 7-6-90 - 12-12-92 - 02.mp4",
            "08. Home Movies 7-6-90 - 12-12-92 - 03.mp4",
        ])
    }

    func testManuallyEnteredDateNamesTheSegment() {
        let names = namer.filenames(
            for: [segment(date: dated(1992, 4, 5, source: .manual))],
            fileExtension: "mp4",
            sourceName: tapeName
        )
        XCTAssertEqual(names, ["1992-04-05 - 01.mp4"])
    }

    func testDateLeadsSoFoldersSortChronologically() {
        let names = namer.filenames(
            for: [
                segment(date: dated(1993, 7, 4)),
                segment(date: dated(1991, 12, 26)),
            ],
            fileExtension: "mp4",
            sourceName: tapeName
        )
        XCTAssertEqual(names, ["1993-07-04 - 01.mp4", "1991-12-26 - 02.mp4"])
        XCTAssertTrue(names.sorted()[0].hasPrefix("1991-12-26"))
    }

    func testIndexWidthGrowsWithSegmentCount() {
        let many = (0..<12).map { _ in segment(date: dated(1992, 4, 5)) }
        let names = namer.filenames(for: many, fileExtension: "mp4", sourceName: tapeName)
        XCTAssertEqual(names.first, "1992-04-05 - 01.mp4")
        XCTAssertEqual(names.last, "1992-04-05 - 12.mp4")
    }

    func testExtensionFollowsWhatTheContainerCanHold() {
        let names = namer.filenames(
            for: [segment(date: dated(1992, 4, 5))],
            fileExtension: "mov",
            sourceName: tapeName
        )
        XCTAssertEqual(names, ["1992-04-05 - 01.mov"])
    }

    func testBlankSourceNameFallsBackToUntitled() {
        let names = namer.filenames(for: [segment()], fileExtension: "mp4", sourceName: "   ")
        XCTAssertEqual(names, ["Untitled - 01.mp4"])
    }

    // MARK: - Collisions

    func testNamesAreUniqueAmongThemselves() {
        let segments = (0..<2).map { _ in segment(date: dated(1992, 4, 5)) }
        let names = namer.filenames(for: segments, fileExtension: "mp4", sourceName: tapeName)
        XCTAssertEqual(Set(names).count, names.count)
    }

    func testTakenNameIsAvoidedWhateverItsCase() {
        let names = namer.filenames(
            for: [segment(date: dated(1992, 4, 5))],
            fileExtension: "mp4",
            sourceName: tapeName,
            avoiding: ["1992-04-05 - 01.MP4"]
        )
        XCTAssertEqual(names, ["1992-04-05 - 01 (2).mp4"])
    }

    // MARK: - Source names

    func testPathSeparatorsAndColonsAreReplaced() {
        // A slash in a filename is not a character, it is a directory.
        XCTAssertEqual(SegmentNamer.sanitised("Mom's 50th / Party"), "Mom's 50th - Party")
        XCTAssertEqual(SegmentNamer.sanitised("Trip: Hawaii"), "Trip- Hawaii")
    }

    func testLeadingDotsAreDropped() {
        XCTAssertEqual(SegmentNamer.sanitised("..hidden"), "hidden")
    }

    func testEmptySourceNamesYieldNothing() {
        XCTAssertNil(SegmentNamer.sanitised(""))
        XCTAssertNil(SegmentNamer.sanitised("   "))
        XCTAssertNil(SegmentNamer.sanitised("..."))
    }

    // MARK: - One naming path for dry run and export

    private struct StubBackend: MediaBackend {
        var name: String { "stub" }

        func canOpen(_ url: URL) async -> Bool { true }

        func probe(_ url: URL) async throws -> MediaInfo {
            MediaInfo(
                duration: 180,
                videoCodec: "avc1",
                width: 640,
                height: 480,
                nominalFrameRate: 30,
                hasAudio: false,
                passthroughFileExtension: "mp4"
            )
        }

        func sampleFrames(
            url: URL,
            info: MediaInfo,
            settings: SamplingSettings,
            progress: @Sendable @escaping (Double) -> Void
        ) async throws -> [FrameSample] { [] }

        func denseSamples(
            url: URL,
            start: Double,
            end: Double,
            settings: SamplingSettings
        ) async throws -> [FrameSample] { [] }

        func ocrFrames(
            url: URL,
            at times: [Double],
            bottomStripFraction: Double
        ) async throws -> [OCRFrame] { [] }

        func exportSegment(url: URL, start: Double, end: Double, to output: URL) async throws {
            FileManager.default.createFile(atPath: output.path, contents: Data("segment".utf8))
        }
    }

    func testDryRunNamesAreTheNamesExportWrites() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vhs-naming-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // A file the export must not overwrite, differing only in case.
        let existing = directory.appendingPathComponent("1992-04-05 - 01.MP4")
        try Data("original".utf8).write(to: existing)

        let source = URL(fileURLWithPath: "/tapes/\(tapeName).mp4")
        let info = try await StubBackend().probe(source)
        let analysis = TapeAnalysis(
            sourceURL: source,
            info: info,
            samples: [],
            segments: [
                segment(date: dated(1992, 4, 5), start: 0, end: 60),
                segment(start: 60, end: 120),
                segment(date: dated(1992, 4, 5), start: 120, end: 180, isEnabled: false),
            ]
        )

        let dryRun = namer.outputFilenames(for: analysis, in: directory)
        XCTAssertEqual(dryRun, [
            "1992-04-05 - 01 (2).mp4",
            "\(tapeName) - 02.mp4",
        ])

        let results = try await SplitterPipeline(backend: StubBackend()).export(
            analysis: analysis,
            to: directory
        )
        XCTAssertEqual(results.count, 2)
        XCTAssertTrue(results.allSatisfy(\.succeeded))
        XCTAssertEqual(
            Set(results.map { $0.outputURL.lastPathComponent }),
            Set(dryRun)
        )
        XCTAssertEqual(try Data(contentsOf: existing), Data("original".utf8))
    }
}
