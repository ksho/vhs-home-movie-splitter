import XCTest
@testable import VHSCore

/// Cases here are taken from real captures. The two canonical ones are:
///
///     PM12:17          AM 1:34
///     APR. 5 1992      DEC.26 1991
///
/// The first sits over bright daylight footage and picks up speckle between
/// the day and the year; the second is clean white-on-black.
final class BurnInDateParserTests: XCTestCase {

    // MARK: - The real samples

    func testParsesDaylightSample() {
        let stamp = BurnInDateParser.parse(lines: ["PM12:17", "APR. 5 1992"])
        XCTAssertEqual(stamp, BurnInStamp(year: 1992, month: 4, day: 5, hour: 12, minute: 17))
    }

    func testParsesBlackBackgroundSample() {
        let stamp = BurnInDateParser.parse(lines: ["AM 1:34", "DEC.26 1991"])
        XCTAssertEqual(stamp, BurnInStamp(year: 1991, month: 12, day: 26, hour: 1, minute: 34))
    }

    func testMissingSpaceAfterMonthPeriod() {
        // `DEC.26` has no space; `APR. 5` does. Both occur.
        XCTAssertEqual(
            BurnInDateParser.parse(lines: ["DEC.26 1991"])?.dateOnly,
            BurnInStamp(year: 1991, month: 12, day: 26)
        )
    }

    func testDateAndTimeMergedOntoOneLine() {
        // Vision sometimes returns both rows as a single observation.
        let stamp = BurnInDateParser.parse(lines: ["PM12:17 APR. 5 1992"])
        XCTAssertEqual(stamp, BurnInStamp(year: 1992, month: 4, day: 5, hour: 12, minute: 17))
    }

    // MARK: - Analog noise tolerance

    func testSpeckleBetweenDayAndYearIsIgnored() {
        // Noise landing between the day and the year reads as a stray glyph.
        XCTAssertEqual(
            BurnInDateParser.parse(lines: ["APR. 5A1992"])?.dateOnly,
            BurnInStamp(year: 1992, month: 4, day: 5)
        )
    }

    func testSpeckleReadAsADigitWeldsDayToYear() {
        // Worse case: the speckle reads as `O`, normalises to `0`, and the day
        // and year become one six-digit run — `5O1992` -> `501992`.
        XCTAssertEqual(
            BurnInDateParser.parse(lines: ["APR. 5O1992"])?.dateOnly,
            BurnInStamp(year: 1992, month: 4, day: 5)
        )
    }

    func testDigitLookalikesAndMisreadMonth() {
        // `DEC` read as `OEC`, and `1991` read with a lowercase L for the one.
        XCTAssertEqual(
            BurnInDateParser.parse(lines: ["OEC.26 l991"])?.dateOnly,
            BurnInStamp(year: 1991, month: 12, day: 26)
        )
    }

    func testColonMisreadAsSemicolon() {
        let stamp = BurnInDateParser.parse(lines: ["PM12;17", "APR. 5 1992"])
        XCTAssertEqual(stamp?.hour, 12)
        XCTAssertEqual(stamp?.minute, 17)
    }

    // MARK: - Clock handling

    func testNoonAndMidnightConvertCorrectly() {
        let midnight = BurnInDateParser.parse(lines: ["AM 12:05", "JAN 1 1990"])
        XCTAssertEqual(midnight?.hour, 0)
        XCTAssertEqual(midnight?.minute, 5)

        let noon = BurnInDateParser.parse(lines: ["PM 12:05", "JAN 1 1990"])
        XCTAssertEqual(noon?.hour, 12)
    }

    func testEveningConvertsToTwentyFourHour() {
        XCTAssertEqual(BurnInDateParser.parse(lines: ["PM 9:45", "JUL 4 1993"])?.hour, 21)
    }

    func testTrailingMeridiemForm() {
        XCTAssertEqual(BurnInDateParser.parse(lines: ["10:30 PM", "JUL 4 1993"])?.hour, 22)
    }

    func testDateWithoutLegibleClock() {
        let stamp = BurnInDateParser.parse(lines: ["DEC.26 1991"])
        XCTAssertNotNil(stamp)
        XCTAssertNil(stamp?.hour)
        XCTAssertNil(stamp?.minute)
    }

    func testClockAloneIsNotADate() {
        XCTAssertNil(BurnInDateParser.parse(lines: ["AM 1:34"]))
    }

    // MARK: - Numeric forms

    func testNumericDateUsesConfiguredOrder() {
        XCTAssertEqual(
            BurnInDateParser.parse(lines: ["04/05/1992"], numericOrder: .monthDayYear)?.dateOnly,
            BurnInStamp(year: 1992, month: 4, day: 5)
        )
        XCTAssertEqual(
            BurnInDateParser.parse(lines: ["04/05/1992"], numericOrder: .dayMonthYear)?.dateOnly,
            BurnInStamp(year: 1992, month: 5, day: 4)
        )
    }

    func testValuesOverrideConfiguredOrderWhenTheyCan() {
        // 25 cannot be a month, so this is unambiguous regardless of setting.
        XCTAssertEqual(
            BurnInDateParser.parse(lines: ["25/12/1991"], numericOrder: .monthDayYear)?.dateOnly,
            BurnInStamp(year: 1991, month: 12, day: 25)
        )
    }

    func testTwoDigitYearsAreNineteenHundreds() {
        // This is VHS. There is no ambiguity worth entertaining.
        XCTAssertEqual(
            BurnInDateParser.parse(lines: ["JAN 3 95"])?.dateOnly,
            BurnInStamp(year: 1995, month: 1, day: 3)
        )
    }

    // MARK: - Rejection

    func testImpossibleDayIsRejected() {
        // A wrong date is worse than no date, because it looks authoritative.
        XCTAssertNil(BurnInDateParser.parse(lines: ["FEB 30 1992"]))
    }

    func testGarbageIsRejected() {
        XCTAssertNil(BurnInDateParser.parse(lines: ["", "   ", "%%%"]))
        XCTAssertNil(BurnInDateParser.parse(lines: ["THE END"]))
    }

    // MARK: - Month matching

    func testExactMonthBeatsNearNeighbour() {
        // MAR and MAY are one edit apart; an exact hit must never lose to fuzz.
        XCTAssertEqual(BurnInDateParser.fuzzyMonthIndex("MAY"), 5)
        XCTAssertEqual(BurnInDateParser.fuzzyMonthIndex("MAR"), 3)
    }

    func testMonthWithinOneEdit() {
        XCTAssertEqual(BurnInDateParser.fuzzyMonthIndex("OEC"), 12)
        XCTAssertEqual(BurnInDateParser.fuzzyMonthIndex("APB"), 4)
    }

    func testUnrelatedTokenIsNotAMonth() {
        XCTAssertNil(BurnInDateParser.fuzzyMonthIndex("XYZ"))
    }
}
