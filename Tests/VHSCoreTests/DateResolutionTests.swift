import XCTest
@testable import VHSCore

final class DateResolutionTests: XCTestCase {

    private func stamp(_ day: Int, hour: Int? = nil, minute: Int? = nil) -> BurnInStamp {
        BurnInStamp(year: 1991, month: 12, day: day, hour: hour, minute: minute)
    }

    // MARK: - Voting

    func testMajorityWins() {
        let observations = [
            StampObservation(time: 0, stamp: stamp(26)),
            StampObservation(time: 10, stamp: stamp(26)),
            StampObservation(time: 20, stamp: stamp(29)),
        ]
        let result = DateResolver.vote(on: observations)
        XCTAssertEqual(result?.stamp.dateOnly, stamp(26))
        XCTAssertEqual(result?.source, .burnIn)
        XCTAssertEqual(result?.confidence ?? 0, 2.0 / 3.0, accuracy: 0.001)
    }

    func testSingleFrameIsNotEnough() {
        // Analog noise produces plausible misreads. One frame agreeing with
        // itself proves nothing, and a wrong date looks authoritative.
        let observations = [StampObservation(time: 0, stamp: stamp(26))]
        XCTAssertNil(DateResolver.vote(on: observations))
    }

    func testNoObservationsYieldsNothing() {
        XCTAssertNil(DateResolver.vote(on: []))
    }

    func testClockComesFromEarliestAgreeingFrameThatHadOne() {
        let observations = [
            StampObservation(time: 0, stamp: stamp(26)),
            StampObservation(time: 10, stamp: stamp(26, hour: 1, minute: 34)),
            StampObservation(time: 20, stamp: stamp(26, hour: 1, minute: 40)),
        ]
        let result = DateResolver.vote(on: observations)
        XCTAssertEqual(result?.stamp.hour, 1)
        XCTAssertEqual(result?.stamp.minute, 34)
    }

    // MARK: - Resolving a segment's date

    /// `08. Home Movies 7-6-90 - 12-12-90` — a whole cassette, not a recording.
    private let tapeSpan = FilenameDateRange(
        start: PartialDate(year: 1990, month: 7, day: 6),
        end: PartialDate(year: 1990, month: 12, day: 12)
    )

    func testConfirmedReadingInsideTheSpanDatesTheSegment() {
        let observations = [
            StampObservation(time: 0, stamp: BurnInStamp(year: 1990, month: 9, day: 3)),
            StampObservation(time: 10, stamp: BurnInStamp(year: 1990, month: 9, day: 3)),
        ]
        let result = DateResolver.resolve(observations: observations, filenameRange: tapeSpan)
        XCTAssertEqual(result?.source, .burnIn)
        XCTAssertEqual(result?.stamp.dateOnly, BurnInStamp(year: 1990, month: 9, day: 3))
    }

    func testSingleDayLabelWithoutAReadingYieldsNoDate() {
        let result = DateResolver.resolve(
            observations: [],
            filenameRange: FilenameDateRange(start: PartialDate(year: 1994, month: 2, day: 19))
        )
        XCTAssertNil(result)
    }

    func testSpanningLabelWithoutAReadingYieldsNoDate() {
        XCTAssertNil(DateResolver.resolve(observations: [], filenameRange: tapeSpan))
    }

    func testNoLabelAndNoReadingYieldsNoDate() {
        XCTAssertNil(DateResolver.resolve(observations: [], filenameRange: nil))
    }

    func testTwoReadingsThatDisagreeYieldNoDate() {
        let observations = [
            StampObservation(time: 0, stamp: BurnInStamp(year: 1990, month: 9, day: 3)),
            StampObservation(time: 10, stamp: BurnInStamp(year: 1990, month: 9, day: 4)),
        ]
        XCTAssertNil(DateResolver.resolve(observations: observations, filenameRange: tapeSpan))
    }

    // MARK: - The label as a validator

    func testReadingsOutsideTheLabelledSpanAreDiscarded() {
        // Two frames agreeing on 1996 would otherwise win the vote outright,
        // on a cassette the label says ended in 1990.
        let observations = [
            StampObservation(time: 0, stamp: BurnInStamp(year: 1996, month: 3, day: 2)),
            StampObservation(time: 10, stamp: BurnInStamp(year: 1996, month: 3, day: 2)),
        ]
        XCTAssertNil(DateResolver.resolve(observations: observations, filenameRange: tapeSpan))
    }

    func testReadingJustOutsideTheSlackIsDiscarded() {
        // 12-12-90 plus 45 days is 1991-01-26; the 27th is out.
        let inside = BurnInStamp(year: 1991, month: 1, day: 26)
        let outside = BurnInStamp(year: 1991, month: 1, day: 27)
        let insideReadings = [
            StampObservation(time: 0, stamp: inside),
            StampObservation(time: 10, stamp: inside),
        ]
        let outsideReadings = [
            StampObservation(time: 0, stamp: outside),
            StampObservation(time: 10, stamp: outside),
        ]
        XCTAssertEqual(
            DateResolver.resolve(observations: insideReadings, filenameRange: tapeSpan)?.stamp.dateOnly,
            inside
        )
        XCTAssertNil(DateResolver.resolve(observations: outsideReadings, filenameRange: tapeSpan))
    }

    func testSingleDayLabelDiscardsReadingsLongAfterThatDay() {
        let label = FilenameDateRange(start: PartialDate(year: 1994, month: 2, day: 19))
        let late = BurnInStamp(year: 1996, month: 3, day: 2)
        let observations = [
            StampObservation(time: 0, stamp: late),
            StampObservation(time: 10, stamp: late),
        ]
        XCTAssertNil(DateResolver.resolve(observations: observations, filenameRange: label))
    }

    func testMisreadsLoseToPlausibleReadings() {
        let observations = [
            StampObservation(time: 0, stamp: BurnInStamp(year: 1996, month: 3, day: 2)),
            StampObservation(time: 10, stamp: BurnInStamp(year: 1996, month: 3, day: 2)),
            StampObservation(time: 20, stamp: BurnInStamp(year: 1990, month: 9, day: 3)),
            StampObservation(time: 30, stamp: BurnInStamp(year: 1990, month: 9, day: 3)),
        ]
        let result = DateResolver.resolve(
            observations: observations,
            filenameRange: tapeSpan
        )
        XCTAssertEqual(result?.source, .burnIn)
        XCTAssertEqual(result?.stamp.dateOnly, BurnInStamp(year: 1990, month: 9, day: 3))
    }

    func testFilteringIsSkippedWhenTheLabelSaysNothing() {
        let observations = [
            StampObservation(time: 0, stamp: stamp(26)),
            StampObservation(time: 10, stamp: stamp(26)),
        ]
        XCTAssertEqual(DateResolver.plausible(observations, within: nil).count, 2)
    }

    func testAMisreadCannotManufactureABoundary() {
        // A stray 1996 reading in the middle of a 1990 tape would otherwise
        // look like a date change and split the tape there.
        let real = BurnInStamp(year: 1990, month: 9, day: 3)
        let misread = BurnInStamp(year: 1996, month: 3, day: 2)
        let observations = [
            StampObservation(time: 0, stamp: real),
            StampObservation(time: 30, stamp: real),
            StampObservation(time: 45, stamp: real),
            StampObservation(time: 60, stamp: misread),
            StampObservation(time: 90, stamp: misread),
        ]
        XCTAssertFalse(DateResolver.clockBoundaries(from: observations).isEmpty)

        // Enough readings survive the filter to still be able to find a
        // boundary — there just isn't one, which is the point.
        let credible = DateResolver.plausible(observations, within: tapeSpan)
        XCTAssertEqual(credible.count, 3)
        XCTAssertTrue(DateResolver.clockBoundaries(from: credible).isEmpty)
    }

    // MARK: - Clock jumps

    func testDateChangeCreatesABoundary() {
        let observations = [
            StampObservation(time: 0, stamp: stamp(26, hour: 10, minute: 0)),
            StampObservation(time: 30, stamp: stamp(26, hour: 10, minute: 0)),
            StampObservation(time: 60, stamp: stamp(27, hour: 9, minute: 0)),
            StampObservation(time: 90, stamp: stamp(27, hour: 9, minute: 0)),
        ]
        let boundaries = DateResolver.clockBoundaries(from: observations)
        XCTAssertEqual(boundaries, [45.0])
    }

    func testLargeForwardClockJumpOnTheSameDayCreatesABoundary() {
        // Ninety minutes of clock across thirty seconds of tape means the
        // camera was stopped in between.
        let observations = [
            StampObservation(time: 0, stamp: stamp(26, hour: 10, minute: 0)),
            StampObservation(time: 30, stamp: stamp(26, hour: 10, minute: 0)),
            StampObservation(time: 60, stamp: stamp(26, hour: 11, minute: 30)),
            StampObservation(time: 90, stamp: stamp(26, hour: 11, minute: 30)),
        ]
        XCTAssertEqual(DateResolver.clockBoundaries(from: observations), [45.0])
    }

    func testClockRunningNormallyCreatesNoBoundary() {
        let observations = (0..<6).map { index in
            StampObservation(
                time: Double(index) * 60,
                stamp: stamp(26, hour: 10, minute: index)
            )
        }
        XCTAssertTrue(DateResolver.clockBoundaries(from: observations).isEmpty)
    }

    func testUnconfirmedMisreadDoesNotSplitTheTape() {
        // A single frame reading the wrong day would otherwise cut the tape at
        // random, which is exactly the failure this guard exists to prevent.
        let observations = [
            StampObservation(time: 0, stamp: stamp(26, hour: 10, minute: 0)),
            StampObservation(time: 30, stamp: stamp(26, hour: 10, minute: 0)),
            StampObservation(time: 60, stamp: stamp(28, hour: 10, minute: 0)),
            StampObservation(time: 90, stamp: stamp(26, hour: 10, minute: 0)),
        ]
        XCTAssertTrue(DateResolver.clockBoundaries(from: observations).isEmpty)
    }

    func testBackwardsClockIsDiscontinuous() {
        XCTAssertTrue(
            DateResolver.isDiscontinuous(
                from: StampObservation(time: 0, stamp: stamp(26, hour: 11, minute: 0)),
                to: StampObservation(time: 30, stamp: stamp(26, hour: 10, minute: 0)),
                toleranceMinutes: 5
            )
        )
    }

    func testStampWithoutAClockCannotShowATimeJump() {
        XCTAssertFalse(
            DateResolver.isDiscontinuous(
                from: StampObservation(time: 0, stamp: stamp(26)),
                to: StampObservation(time: 30, stamp: stamp(26)),
                toleranceMinutes: 5
            )
        )
    }

    func testTooFewObservationsToConfirmAnything() {
        let observations = [
            StampObservation(time: 0, stamp: stamp(26)),
            StampObservation(time: 30, stamp: stamp(27)),
        ]
        XCTAssertTrue(DateResolver.clockBoundaries(from: observations).isEmpty)
    }

    // MARK: - Day arithmetic

    func testDayNumbersOrderCorrectlyAcrossMonthsAndYears() {
        XCTAssertEqual(
            BurnInStamp(year: 1991, month: 12, day: 32 - 1).dayNumber
                - BurnInStamp(year: 1991, month: 12, day: 30).dayNumber,
            1
        )
        XCTAssertEqual(
            BurnInStamp(year: 1992, month: 1, day: 1).dayNumber
                - BurnInStamp(year: 1991, month: 12, day: 31).dayNumber,
            1
        )
        XCTAssertEqual(
            BurnInStamp(year: 1992, month: 3, day: 1).dayNumber
                - BurnInStamp(year: 1992, month: 2, day: 29).dayNumber,
            1
        )
    }
}
