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

    // MARK: - Source precedence

    func testBurnInBeatsFilename() {
        let observations = [
            StampObservation(time: 0, stamp: stamp(26)),
            StampObservation(time: 10, stamp: stamp(26)),
        ]
        let result = DateResolver.resolve(
            observations: observations,
            filenameStamp: BurnInStamp(year: 1985, month: 1, day: 1),
            fileCreationDate: Date()
        )
        XCTAssertEqual(result?.source, .burnIn)
        XCTAssertEqual(result?.stamp.dateOnly, stamp(26))
    }

    func testFilenameUsedWhenNothingIsLegible() {
        let result = DateResolver.resolve(
            observations: [],
            filenameStamp: BurnInStamp(year: 1992, month: 4, day: 5),
            fileCreationDate: Date()
        )
        XCTAssertEqual(result?.source, .filename)
        XCTAssertEqual(result?.stamp.dateOnly, BurnInStamp(year: 1992, month: 4, day: 5))
    }

    func testFileDateIsTheLastResortAndIsMarkedAsAGuess() {
        let result = DateResolver.resolve(
            observations: [],
            filenameStamp: nil,
            fileCreationDate: Date()
        )
        XCTAssertEqual(result?.source, .fileCreation)
        XCTAssertFalse(result?.source.isTrustworthy ?? true)
    }

    func testNothingAvailableYieldsNothing() {
        XCTAssertNil(
            DateResolver.resolve(observations: [], filenameStamp: nil, fileCreationDate: nil)
        )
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
