import XCTest
@testable import VHSCore

/// Filenames are not a fallback here — plenty of tapes carry no burned-in
/// stamp at all, and for those the name is the only date that exists.
final class FilenameParserTests: XCTestCase {

    private func parse(_ name: String, dayFirst: Bool = false) -> ParsedFilename {
        FilenameParser.parse(
            basename: name,
            numericOrder: dayFirst ? .dayMonthYear : .monthDayYear
        )
    }

    // MARK: - Dates

    func testISODate() {
        let result = parse("1992-04-05 Marching Band")
        XCTAssertEqual(result.stamp, BurnInStamp(year: 1992, month: 4, day: 5))
        XCTAssertEqual(result.eventName, "Marching Band")
    }

    func testCompactISODate() {
        let result = parse("19920405_band")
        XCTAssertEqual(result.stamp, BurnInStamp(year: 1992, month: 4, day: 5))
        XCTAssertEqual(result.eventName, "band")
    }

    func testDottedISODate() {
        XCTAssertEqual(
            parse("1992.04.05 - Band").stamp,
            BurnInStamp(year: 1992, month: 4, day: 5)
        )
    }

    func testUSNumericDate() {
        let result = parse("04-05-1992_Easter")
        XCTAssertEqual(result.stamp, BurnInStamp(year: 1992, month: 4, day: 5))
        XCTAssertEqual(result.eventName, "Easter")
    }

    func testTextMonthDate() {
        let result = parse("Apr 5 1992 band")
        XCTAssertEqual(result.stamp, BurnInStamp(year: 1992, month: 4, day: 5))
        XCTAssertEqual(result.eventName, "band")
    }

    func testDayOverTwelveDisambiguatesOrder() {
        let result = parse("25-12-1991 Christmas")
        XCTAssertEqual(result.stamp, BurnInStamp(year: 1991, month: 12, day: 25))
        XCTAssertEqual(result.eventName, "Christmas")
    }

    func testAmbiguousNumericDateFollowsConfiguredOrder() {
        XCTAssertEqual(parse("04-05-1992").stamp, BurnInStamp(year: 1992, month: 4, day: 5))
        XCTAssertEqual(
            parse("04-05-1992", dayFirst: true).stamp,
            BurnInStamp(year: 1992, month: 5, day: 4)
        )
    }

    func testDateSurroundedByUnderscores() {
        // Underscores are word characters, so a naive \b boundary never fires
        // here — and this is the commonest shape these filenames take.
        let result = parse("vhs_1992-06-14_Graduation")
        XCTAssertEqual(result.stamp, BurnInStamp(year: 1992, month: 6, day: 14))
        XCTAssertEqual(result.eventName, "Graduation")
    }

    func testBareYearIsNotADate() {
        // A year alone cannot make YYYY-MM-DD, so it stays part of the name
        // rather than being invented into one.
        let result = parse("Christmas 1991")
        XCTAssertNil(result.stamp)
        XCTAssertEqual(result.eventName, "Christmas 1991")
    }

    func testImpossibleDateIsRejected() {
        XCTAssertNil(parse("1992-13-45 Party").stamp)
    }

    // MARK: - Event names

    func testTransferBoilerplateIsStripped() {
        XCTAssertEqual(parse("1993-07-04_VHS_Fireworks_converted").eventName, "Fireworks")
    }

    func testCameraGeneratedNameYieldsNothing() {
        let result = parse("MVI_1234")
        XCTAssertNil(result.stamp)
        XCTAssertNil(result.eventName)
    }

    func testCameraNameAlongsideRealName() {
        XCTAssertEqual(parse("DSC0042 Birthday").eventName, "Birthday")
    }

    func testNameThatIsOnlyADateHasNoEvent() {
        XCTAssertNil(parse("1992-04-05").eventName)
    }

    func testStrayShortNumbersAreDropped() {
        // Leftovers from a stripped date or a sequence counter.
        XCTAssertEqual(parse("1992-04-05_02_Recital").eventName, "Recital")
    }

    func testPunctuationOnlyNameYieldsNothing() {
        XCTAssertNil(parse("___---___").eventName)
    }
}
