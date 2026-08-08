import XCTest
@testable import VHSCore

/// Every case below is a real filename from the collection this is being built
/// for. They matter because a tape label almost never dates a *recording* — it
/// spans a whole cassette, at whatever precision the writer bothered with.
final class FilenameParserTests: XCTestCase {

    private func parse(_ name: String, dayFirst: Bool = false) -> ParsedFilename {
        FilenameParser.parse(
            basename: name,
            numericOrder: dayFirst ? .dayMonthYear : .monthDayYear
        )
    }

    // MARK: - Real labels

    func testDateSpanAcrossAWholeTape() {
        let result = parse("08. Home Movies 7-6-90 - 12-12-90")
        XCTAssertEqual(result.tapeNumber, "08")
        XCTAssertEqual(result.range?.start, PartialDate(year: 1990, month: 7, day: 6))
        XCTAssertEqual(result.range?.end, PartialDate(year: 1990, month: 12, day: 12))
        XCTAssertNil(result.eventName)
        // Crucially not a date for any single recording on the tape.
        XCTAssertNil(result.stamp)
    }

    func testAndAsARangeSeparator() {
        let result = parse("12. Home Movies 8-17-91 and 9-6-91")
        XCTAssertEqual(result.range?.start, PartialDate(year: 1991, month: 8, day: 17))
        XCTAssertEqual(result.range?.end, PartialDate(year: 1991, month: 9, day: 6))
        // The connector goes with the dates rather than surviving as a name.
        XCTAssertNil(result.eventName)
    }

    func testMonthYearWithoutADay() {
        let result = parse("19. Home Movies 8-93 - 12-25-93")
        XCTAssertEqual(result.range?.start, PartialDate(year: 1993, month: 8))
        XCTAssertEqual(result.range?.end, PartialDate(year: 1993, month: 12, day: 25))
        XCTAssertFalse(result.range?.start.isExact ?? true)
    }

    func testBothEndsMonthPrecision() {
        let result = parse("28. Home Movies 5-97 - 11-97")
        XCTAssertEqual(result.range?.start, PartialDate(year: 1997, month: 5))
        XCTAssertEqual(result.range?.end, PartialDate(year: 1997, month: 11))
    }

    func testMixedPrecisionRange() {
        let result = parse("27. Home Movies 1-25-97 - 5-97")
        XCTAssertEqual(result.range?.start, PartialDate(year: 1997, month: 1, day: 25))
        XCTAssertEqual(result.range?.end, PartialDate(year: 1997, month: 5))
    }

    func testFourDigitYearInMonthYearForm() {
        let result = parse("33. Home Movies 10-29-99 - 6-2000")
        XCTAssertEqual(result.range?.start, PartialDate(year: 1999, month: 10, day: 29))
        XCTAssertEqual(result.range?.end, PartialDate(year: 2000, month: 6))
    }

    func testOpenEndedLabel() {
        let result = parse("07. Home Movies 2-24-90 -")
        XCTAssertEqual(result.tapeNumber, "07")
        // The start day is known exactly; only the extent is not.
        XCTAssertEqual(result.range?.start, PartialDate(year: 1990, month: 2, day: 24))
        XCTAssertNil(result.range?.end)
        XCTAssertTrue(result.range?.isOpenEnded ?? false)
        // So it must not be mistaken for a tape holding a single day.
        XCTAssertNil(result.stamp)
        XCTAssertNil(result.eventName)
    }

    func testSingleDayTapeWithAnEventName() {
        let result = parse("20A. Home Movies 2-19-94 only Alice Shouler's 60th Bday")
        XCTAssertEqual(result.tapeNumber, "20A")
        XCTAssertEqual(result.stamp, BurnInStamp(year: 1994, month: 2, day: 19))
        XCTAssertFalse(result.range?.isOpenEnded ?? true)
        // "only" is a qualifier on the date, not part of the name.
        XCTAssertEqual(result.eventName, "Alice Shouler's 60th Bday")
    }

    func testEventNameBeforeTheDate() {
        let result = parse("35. Home Movies St. Patrick's Christmas Show 12-2001")
        XCTAssertEqual(result.tapeNumber, "35")
        XCTAssertEqual(result.range?.start, PartialDate(year: 2001, month: 12))
        XCTAssertEqual(result.eventName, "St Patrick's Christmas Show")
        // Month precision cannot date a recording.
        XCTAssertNil(result.stamp)
    }

    func testTwoDigitYearAfterTwoThousand() {
        let result = parse("36. Home Movies Tom's Bicycle Accident 4-3-02")
        XCTAssertEqual(result.stamp, BurnInStamp(year: 2002, month: 4, day: 3))
        XCTAssertEqual(result.eventName, "Tom's Bicycle Accident")
    }

    func testPlusSignSurvivesInNames() {
        let result = parse("38. Home Movies Karl+Stephanie Bungee Jump 8-2003")
        XCTAssertEqual(result.range?.start, PartialDate(year: 2003, month: 8))
        XCTAssertEqual(result.eventName, "Karl+Stephanie Bungee Jump")
    }

    func testChristmasSpanningNewYear() {
        let result = parse("16. Home Movies 12-25-92 - 1-24-93")
        XCTAssertEqual(result.range?.start, PartialDate(year: 1992, month: 12, day: 25))
        XCTAssertEqual(result.range?.end, PartialDate(year: 1993, month: 1, day: 24))
    }

    // MARK: - Catalogue numbers

    func testTapeNumberIsNeverReadAsADate() {
        // `07.` sits exactly where a date could, and must not be mistaken for one.
        XCTAssertEqual(parse("07. Home Movies 2-24-90 -").range?.start.year, 1990)
        XCTAssertEqual(parse("13. Home Movies 12-25-91 - 5-19-92").range?.start.month, 12)
    }

    func testTapeNumberWithLetterSuffix() {
        XCTAssertEqual(parse("20A. Home Movies 2-19-94 only Party").tapeNumber, "20A")
    }

    func testNoTapeNumber() {
        XCTAssertNil(parse("Home Movies 4-22-92 - 10-31-92").tapeNumber)
    }

    // MARK: - Range as a validator

    func testReadingsInsideTheSpanAreAccepted() {
        let range = parse("08. Home Movies 7-6-90 - 12-12-90").range
        XCTAssertTrue(range?.contains(BurnInStamp(year: 1990, month: 9, day: 1)) ?? false)
        XCTAssertTrue(range?.contains(BurnInStamp(year: 1990, month: 7, day: 6)) ?? false)
        XCTAssertTrue(range?.contains(BurnInStamp(year: 1990, month: 12, day: 12)) ?? false)
    }

    func testReadingsOutsideTheSpanAreRejected() {
        let range = parse("08. Home Movies 7-6-90 - 12-12-90").range
        XCTAssertFalse(range?.contains(BurnInStamp(year: 1996, month: 3, day: 2)) ?? true)
        XCTAssertFalse(range?.contains(BurnInStamp(year: 1988, month: 1, day: 1)) ?? true)
    }

    func testSpanIsGenerousAboutHandwrittenLabels() {
        // These were written from memory, years later. The job is to reject a
        // reading wrong by years, not to police one wrong by a fortnight.
        let range = parse("08. Home Movies 7-6-90 - 12-12-90").range
        XCTAssertTrue(range?.contains(BurnInStamp(year: 1990, month: 12, day: 30)) ?? false)
        XCTAssertTrue(range?.contains(BurnInStamp(year: 1990, month: 6, day: 20)) ?? false)
    }

    func testMonthPrecisionEndCoversTheWholeMonth() {
        let range = parse("28. Home Movies 5-97 - 11-97").range
        XCTAssertTrue(range?.contains(BurnInStamp(year: 1997, month: 11, day: 30)) ?? false)
        XCTAssertTrue(range?.contains(BurnInStamp(year: 1997, month: 5, day: 1)) ?? false)
    }

    func testOpenEndedSpanHasNoUpperBound() {
        let range = parse("20. Home Movies 12-25-93 -").range
        XCTAssertTrue(range?.contains(BurnInStamp(year: 1995, month: 6, day: 1)) ?? false)
        XCTAssertFalse(range?.contains(BurnInStamp(year: 1985, month: 6, day: 1)) ?? true)
    }

    // MARK: - Other shapes

    func testISODate() {
        let result = parse("1992-04-05 Marching Band")
        XCTAssertEqual(result.stamp, BurnInStamp(year: 1992, month: 4, day: 5))
        XCTAssertEqual(result.eventName, "Marching Band")
    }

    func testCompactISODate() {
        XCTAssertEqual(parse("19920405_band").stamp, BurnInStamp(year: 1992, month: 4, day: 5))
    }

    func testTextMonthDate() {
        let result = parse("Apr 5 1992 band")
        XCTAssertEqual(result.stamp, BurnInStamp(year: 1992, month: 4, day: 5))
        XCTAssertEqual(result.eventName, "band")
    }

    func testDayOverTwelveDisambiguatesOrder() {
        XCTAssertEqual(
            parse("25-12-1991 Christmas").stamp,
            BurnInStamp(year: 1991, month: 12, day: 25)
        )
    }

    func testAmbiguousNumericDateFollowsConfiguredOrder() {
        XCTAssertEqual(parse("04-05-1992").stamp, BurnInStamp(year: 1992, month: 4, day: 5))
        XCTAssertEqual(
            parse("04-05-1992", dayFirst: true).stamp,
            BurnInStamp(year: 1992, month: 5, day: 4)
        )
    }

    func testDateSurroundedByUnderscores() {
        // Underscores are word characters, so a naive \b boundary never fires.
        let result = parse("vhs_1992-06-14_Graduation")
        XCTAssertEqual(result.stamp, BurnInStamp(year: 1992, month: 6, day: 14))
        XCTAssertEqual(result.eventName, "Graduation")
    }

    func testBareYearIsNotADate() {
        let result = parse("Christmas 1991")
        XCTAssertNil(result.range)
        XCTAssertEqual(result.eventName, "Christmas 1991")
    }

    func testImpossibleDateIsRejected() {
        XCTAssertNil(parse("1992-13-45 Party").range)
    }

    func testDayValueIsNotMistakenForAYear() {
        // `12-25` must not read as December 2025 — the month-year form only
        // applies when the trailing value cannot be a day.
        XCTAssertEqual(parse("12-25-91 Party").stamp, BurnInStamp(year: 1991, month: 12, day: 25))
    }

    // MARK: - Event names

    func testTransferBoilerplateIsStripped() {
        XCTAssertEqual(parse("1993-07-04_VHS_Fireworks_converted").eventName, "Fireworks")
    }

    func testCameraGeneratedNameYieldsNothing() {
        let result = parse("MVI_1234")
        XCTAssertNil(result.range)
        XCTAssertNil(result.eventName)
    }

    func testCameraNameAlongsideRealName() {
        XCTAssertEqual(parse("DSC0042 Birthday").eventName, "Birthday")
    }

    func testRepeatedCollectionPhraseIsStripped() {
        // "Home Movies" is on every file in the collection, so it distinguishes
        // nothing.
        XCTAssertNil(parse("21. Home Movies 4-22-94 - 10-15-94").eventName)
    }

    func testCustomIgnoredPhrases() {
        let result = FilenameParser.parse(
            basename: "Smith Family Archive 1992-04-05 Recital",
            ignoredPhrases: ["Smith Family Archive"]
        )
        XCTAssertEqual(result.eventName, "Recital")
    }

    func testPunctuationOnlyNameYieldsNothing() {
        XCTAssertNil(parse("___---___").eventName)
    }
}
