import XCTest
@testable import VHSCore

final class SegmentNamingTests: XCTestCase {

    private let namer = SegmentNamer()

    private func segment(
        date: DatedStamp? = nil,
        event: String? = nil,
        start: Double = 0,
        end: Double = 60
    ) -> Segment {
        Segment(
            start: start,
            end: end,
            startReason: .startOfTape,
            endReason: .endOfTape,
            date: date,
            eventName: event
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

    func testDateEventIndex() {
        let names = namer.filenames(
            for: [segment(date: dated(1992, 4, 5), event: "Marching Band")],
            fileExtension: "mp4"
        )
        XCTAssertEqual(names, ["1992-04-05_Marching-Band_01.mp4"])
    }

    func testDateLeadsSoFoldersSortChronologically() {
        let names = namer.filenames(
            for: [
                segment(date: dated(1993, 7, 4), event: "Fireworks"),
                segment(date: dated(1991, 12, 26), event: "Christmas"),
            ],
            fileExtension: "mp4"
        )
        // Sorted alphabetically, the earlier recording comes first — which is
        // the whole reason the date leads.
        XCTAssertTrue(names.sorted()[0].hasPrefix("1991-12-26"))
        XCTAssertTrue(names.sorted()[1].hasPrefix("1993-07-04"))
    }

    func testNoEventNameLeavesDateAndIndex() {
        let names = namer.filenames(for: [segment(date: dated(1992, 4, 5))], fileExtension: "mp4")
        XCTAssertEqual(names, ["1992-04-05_01.mp4"])
    }

    func testIndexWidthGrowsWithSegmentCount() {
        let many = (0..<12).map { _ in segment(date: dated(1992, 4, 5)) }
        let names = namer.filenames(for: many, fileExtension: "mp4")
        XCTAssertEqual(names.first, "1992-04-05_01.mp4")
        XCTAssertEqual(names.last, "1992-04-05_12.mp4")
    }

    func testExtensionFollowsWhatTheContainerCanHold() {
        let names = namer.filenames(for: [segment(date: dated(1992, 4, 5))], fileExtension: "mov")
        XCTAssertEqual(names, ["1992-04-05_01.mov"])
    }

    // MARK: - Undated segments

    func testFileDateFallbackIsMarked() {
        // The file's own timestamp is the date of the transfer, not of the
        // recording. Passing it off unmarked would be a lie.
        var components = DateComponents()
        components.year = 2026
        components.month = 8
        components.day = 4
        let fallback = Calendar.current.date(from: components)

        let names = namer.filenames(
            for: [segment()],
            fileExtension: "mp4",
            fallbackDate: fallback
        )
        XCTAssertEqual(names, ["2026-08-04_01_undated.mp4"])
    }

    func testNoDateAndNoFallbackStillProducesAUsableName() {
        let names = namer.filenames(for: [segment()], fileExtension: "mp4")
        XCTAssertEqual(names, ["undated_01.mp4"])
    }

    func testFilenameDatesAreNotMarkedAsGuesses() {
        let names = namer.filenames(
            for: [segment(date: dated(1992, 4, 5, source: .filename))],
            fileExtension: "mp4"
        )
        XCTAssertEqual(names, ["1992-04-05_01.mp4"])
    }

    func testDateInferredFromATapeSpanIsMarkedEstimated() {
        // `7-6-90 - 12-12-90` covers a whole cassette. The opening date sorts
        // the segment; the marker stops it passing for a reading.
        let names = namer.filenames(
            for: [segment(date: dated(1990, 7, 6, source: .filenameRange), event: "Christmas")],
            fileExtension: "mp4"
        )
        XCTAssertEqual(names, ["1990-07-06_Christmas_01_est.mp4"])
    }

    func testMarkersDistinguishTheTwoKindsOfGuess() {
        XCTAssertNil(DateSource.burnIn.marker)
        XCTAssertNil(DateSource.filename.marker)
        XCTAssertEqual(DateSource.filenameRange.marker, "est")
        XCTAssertEqual(DateSource.fileCreation.marker, "undated")
    }

    // MARK: - Collisions

    func testNamesAreAlwaysUnique() {
        let segments = (0..<5).map { _ in segment(date: dated(1992, 4, 5), event: "Party") }
        let names = namer.filenames(for: segments, fileExtension: "mp4")
        XCTAssertEqual(Set(names).count, names.count)
    }

    // MARK: - Slugs

    func testSpacesBecomeHyphens() {
        XCTAssertEqual(SegmentNamer.slug("Marching Band"), "Marching-Band")
    }

    func testPathSeparatorsAndPunctuationAreRemoved() {
        // A slash in a filename is not a character, it is a directory.
        XCTAssertEqual(SegmentNamer.slug("Mom's 50th / Party"), "Mom's-50th-Party")
        XCTAssertEqual(SegmentNamer.slug("Trip: Hawaii"), "Trip-Hawaii")
    }

    func testAmpersandAndPlusSurvive() {
        // `Karl+Stephanie Bungee Jump` is a real label; the join is the name.
        XCTAssertEqual(SegmentNamer.slug("Karl+Stephanie Bungee Jump"), "Karl+Stephanie-Bungee-Jump")
    }

    func testRunsOfSeparatorsCollapse() {
        XCTAssertEqual(SegmentNamer.slug("Easter    1992"), "Easter-1992")
    }

    func testLongNamesAreTruncatedOnAWordBoundary() {
        let long = "The Very Long Description Of An Event That Goes On And On Forever And Ever"
        let slug = SegmentNamer.slug(long, limit: 30)
        XCTAssertNotNil(slug)
        XCTAssertLessThanOrEqual(slug!.count, 30)
        XCTAssertFalse(slug!.hasSuffix("-"))
    }

    func testEmptyAndPunctuationOnlySlugsYieldNothing() {
        XCTAssertNil(SegmentNamer.slug(""))
        XCTAssertNil(SegmentNamer.slug("///"))
        XCTAssertNil(SegmentNamer.slug("   "))
    }
}
