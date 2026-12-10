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

    func testDryRunNamesAreTheNamesExportWrites() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vhs-naming-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // A file the export must not overwrite, differing only in case.
        let existing = directory.appendingPathComponent("1992-04-05 - 01.MP4")
        try Data("original".utf8).write(to: existing)

        let source = URL(fileURLWithPath: "/tapes/\(tapeName).mp4")
        let info = try await FakeMediaBackend(duration: 180).probe(source)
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

        let results = try await SplitterPipeline(backend: FakeMediaBackend(duration: 180)).export(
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

    // MARK: - Names typed in during review

    private func named(_ name: String?, date: DatedStamp? = nil) -> Segment {
        var result = segment(date: date)
        result.name = name
        return result
    }

    func testTypedNameReplacesTheDateAndKeepsThePosition() {
        let names = namer.filenames(
            for: [
                segment(date: dated(1992, 4, 5)),
                named("Grandma's birthday", date: dated(1992, 4, 6)),
                named("Beach"),
            ],
            fileExtension: "mp4",
            sourceName: tapeName
        )
        XCTAssertEqual(names, [
            "1992-04-05 - 01.mp4",
            "Grandma's birthday - 02.mp4",
            "Beach - 03.mp4",
        ])
    }

    func testTypedNameIsMadeSafeForAFilename() {
        let names = namer.filenames(
            for: [named("Trip: Hawaii / day 1"), named("  ..secret\u{7}\n  ")],
            fileExtension: "mp4",
            sourceName: tapeName
        )
        XCTAssertEqual(names, ["Trip- Hawaii - day 1 - 01.mp4", "secret - 02.mp4"])
    }

    func testVeryLongTypedNameIsShortened() {
        let long = String(repeating: "a", count: 300)
        let names = namer.filenames(for: [named(long)], fileExtension: "mp4", sourceName: tapeName)
        XCTAssertEqual(names, [String(repeating: "a", count: SegmentNamer.longestName) + " - 01.mp4"])
    }

    func testTypedNameWithNothingUsableFallsBackToTheDateOrTheSource() {
        let names = namer.filenames(
            for: [named("...", date: dated(1992, 4, 5)), named("///"), named(nil)],
            fileExtension: "mp4",
            sourceName: tapeName
        )
        // A slash becomes a dash, which is something, so only the dots go.
        XCTAssertEqual(names, [
            "1992-04-05 - 01.mp4",
            "--- - 02.mp4",
            "\(tapeName) - 03.mp4",
        ])
    }

    func testTwoSegmentsWithTheSameNameStayDistinct() {
        let names = namer.filenames(
            for: [named("Party"), named("Party")],
            fileExtension: "mp4",
            sourceName: tapeName
        )
        XCTAssertEqual(Set(names).count, 2)
    }

    func testDryRunAndExportBothUseTheTypedName() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vhs-naming-typed-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = URL(fileURLWithPath: "/tapes/\(tapeName).mp4")
        let info = try await FakeMediaBackend(duration: 120).probe(source)
        let analysis = TapeAnalysis(
            sourceURL: source,
            info: info,
            samples: [],
            segments: [
                named("First day", date: dated(1992, 4, 5)),
                named(nil),
            ]
        )

        let dryRun = namer.outputFilenames(for: analysis, in: directory)
        XCTAssertEqual(dryRun.first, "First day - 01.mp4")

        let results = try await SplitterPipeline(backend: FakeMediaBackend(duration: 120)).export(
            analysis: analysis,
            to: directory
        )
        XCTAssertEqual(results.map { $0.outputURL.lastPathComponent }.sorted(), dryRun.sorted())
    }
}
