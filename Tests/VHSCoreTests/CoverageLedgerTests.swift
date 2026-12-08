import XCTest
@testable import VHSCore

final class CoverageLedgerTests: XCTestCase {

    private enum Look {
        static let content = (mean: 0.40, stdDev: 0.15, delta: 0.05)
        static let black = (mean: 0.03, stdDev: 0.01, delta: 0.005)
    }

    private struct Run {
        var look: (mean: Double, stdDev: Double, delta: Double)
        var seconds: Double
    }

    /// Samples at two a second, starting at `origin`.
    private func samples(_ runs: [Run], origin: Double = 0) -> [FrameSample] {
        var result: [FrameSample] = []
        var time = origin
        for run in runs {
            let count = Int((run.seconds * 2).rounded())
            for _ in 0..<count {
                result.append(
                    FrameSample(
                        time: time,
                        meanLuma: run.look.mean,
                        stdDevLuma: run.look.stdDev,
                        temporalDelta: run.look.delta
                    )
                )
                time += 0.5
            }
        }
        return result
    }

    private func ledger(
        samples: [FrameSample],
        duration: Double,
        disabling disabled: Set<Int> = []
    ) -> CoverageLedger {
        let settings = DetectionSettings.default
        let gaps = GapDetector.findGaps(in: samples, settings: settings, duration: duration)
        let holes = GapDetector.findHoles(in: samples, duration: duration, settings: settings)
        var segments = GapDetector.partition(gaps: gaps, duration: duration, settings: settings)
        for index in disabled where index < segments.count {
            segments[index].isEnabled = false
        }
        return CoverageLedger.build(duration: duration, segments: segments, gaps: gaps, holes: holes)
    }

    private func assertTiles(_ ledger: CoverageLedger, file: StaticString = #filePath, line: UInt = #line) {
        let report = ledger.check()
        XCTAssertTrue(report.uncovered.isEmpty, "uncovered: \(report.uncovered)", file: file, line: line)
        XCTAssertTrue(report.doublyCovered.isEmpty, "doubly covered: \(report.doublyCovered)", file: file, line: line)
    }

    private func blankEntries(_ ledger: CoverageLedger) -> [CoverageLedger.Entry] {
        ledger.entries.filter { entry in
            if case .discardedBlank = entry.kind { return true }
            return false
        }
    }

    func testLastSampleBeforeTheEndStillCoversTheWholeFile() {
        // Samples stop 2 seconds short of the file's end.
        let input = samples([Run(look: Look.content, seconds: 100)])
        let duration = 102.0
        let result = ledger(samples: input, duration: duration)

        assertTiles(result)
        XCTAssertEqual(result.entries.last?.range.end ?? 0, duration, accuracy: 0.001)
    }

    func testLeadingAndTrailingBlankAreDiscardedBlankNotSegments() {
        let input = samples([
            Run(look: Look.black, seconds: 5),
            Run(look: Look.content, seconds: 60),
            Run(look: Look.black, seconds: 5),
        ])
        let result = ledger(samples: input, duration: 70)

        assertTiles(result)
        XCTAssertEqual(result.entries.count, 3)
        XCTAssertEqual(result.entries[0].kind, .discardedBlank(.black))
        XCTAssertEqual(result.entries[0].range.start, 0, accuracy: 0.001)
        XCTAssertEqual(result.entries[1].kind, .exported(isShort: false))
        XCTAssertEqual(result.entries[2].kind, .discardedBlank(.black))
        XCTAssertEqual(result.entries[2].range.end, 70, accuracy: 0.001)
    }

    func testFourSecondGapLeavesTwoSegmentsAndInteriorBlank() {
        let input = samples([
            Run(look: Look.content, seconds: 60),
            Run(look: Look.black, seconds: 4),
            Run(look: Look.content, seconds: 60),
        ])
        let result = ledger(samples: input, duration: 124)

        assertTiles(result)
        let blanks = blankEntries(result)
        XCTAssertEqual(blanks.count, 1)
        // The gap runs 60...64; each segment reaches 0.5 into it.
        XCTAssertEqual(blanks[0].range.start, 60.5, accuracy: 0.001)
        XCTAssertEqual(blanks[0].range.end, 63.5, accuracy: 0.001)
        let exported = result.entries.filter { $0.kind == .exported(isShort: false) }
        XCTAssertEqual(exported.count, 2)
    }

    func testShortSegmentIsFlaggedShortInTheLedger() {
        let input = samples([
            Run(look: Look.content, seconds: 60),
            Run(look: Look.black, seconds: 3),
            Run(look: Look.content, seconds: 12),
            Run(look: Look.black, seconds: 3),
            Run(look: Look.content, seconds: 60),
        ])
        let result = ledger(samples: input, duration: 138)

        assertTiles(result)
        let shorts = result.entries.filter { $0.kind == .exported(isShort: true) }
        XCTAssertEqual(shorts.count, 1)
    }

    func testThirtySecondRunWithoutSamplesIsAHoleInsideOneSegment() {
        let before = samples([Run(look: Look.content, seconds: 60)])
        let after = samples([Run(look: Look.content, seconds: 60)], origin: 90)
        let input = before + after
        let duration = 150.0

        let holes = GapDetector.findHoles(in: input, duration: duration, settings: .default)
        XCTAssertEqual(holes.count, 1)
        XCTAssertEqual(holes[0].start, 59.5, accuracy: 0.001)
        XCTAssertEqual(holes[0].end, 90, accuracy: 0.001)

        let gaps = GapDetector.findGaps(in: input, settings: .default, duration: duration)
        XCTAssertTrue(gaps.isEmpty)
        let segments = GapDetector.partition(gaps: gaps, duration: duration, settings: .default)
        XCTAssertEqual(segments.count, 1)

        let analysis = TapeAnalysis(
            sourceURL: URL(fileURLWithPath: "/tapes/test.mp4"),
            info: MediaInfo(
                duration: duration,
                videoCodec: "avc1",
                width: 720,
                height: 480,
                nominalFrameRate: 30,
                hasAudio: true,
                passthroughFileExtension: "mp4"
            ),
            samples: input,
            segments: segments,
            gaps: gaps,
            holes: holes
        )
        XCTAssertTrue(analysis.isIncomplete)
        XCTAssertEqual(analysis.ledger.holes, holes)
        assertTiles(analysis.ledger)
    }

    func testLedgerWithAMissingRangeReportsIt() {
        let entries: [CoverageLedger.Entry] = [
            CoverageLedger.Entry(
                range: TimeRange(start: 0, end: 60),
                kind: .exported(isShort: false)
            ),
            CoverageLedger.Entry(
                range: TimeRange(start: 60.4, end: 100),
                kind: .exported(isShort: false)
            ),
        ]
        let report = CoverageLedger(duration: 100, entries: entries).check()

        XCTAssertEqual(report.uncovered.count, 1)
        XCTAssertEqual(report.uncovered[0].start, 60, accuracy: 0.001)
        XCTAssertEqual(report.uncovered[0].end, 60.4, accuracy: 0.001)
        XCTAssertTrue(report.doublyCovered.isEmpty)
        XCTAssertFalse(report.isClean)
    }

    func testLedgerReportsUncoveredTailAndOverlap() {
        let entries: [CoverageLedger.Entry] = [
            CoverageLedger.Entry(
                range: TimeRange(start: 0, end: 60),
                kind: .exported(isShort: false)
            ),
            CoverageLedger.Entry(
                range: TimeRange(start: 59, end: 90),
                kind: .discardedBlank(.black)
            ),
        ]
        let report = CoverageLedger(duration: 100, entries: entries).check()

        XCTAssertEqual(report.doublyCovered.count, 1)
        XCTAssertEqual(report.doublyCovered[0].start, 59, accuracy: 0.001)
        XCTAssertEqual(report.doublyCovered[0].end, 60, accuracy: 0.001)
        XCTAssertEqual(report.uncovered.count, 1)
        XCTAssertEqual(report.uncovered[0].start, 90, accuracy: 0.001)
        XCTAssertEqual(report.uncovered[0].end, 100, accuracy: 0.001)
    }

    func testDisabledSegmentIsExcludedByUser() {
        let input = samples([
            Run(look: Look.content, seconds: 60),
            Run(look: Look.black, seconds: 3),
            Run(look: Look.content, seconds: 60),
        ])
        let result = ledger(samples: input, duration: 123, disabling: [1])

        assertTiles(result)
        let excluded = result.entries.filter { $0.kind == .excludedByUser }
        XCTAssertEqual(excluded.count, 1)
        XCTAssertEqual(excluded[0].range.end, 123, accuracy: 0.001)
    }

    // MARK: - Repeated footage

    private func plainSegment(_ start: Double, _ end: Double) -> Segment {
        Segment(start: start, end: end, startReason: .userCut, endReason: .userCut)
    }

    func testCutWithNoGapRepeatsTheFootageFromTheKeyframeBeforeIt() {
        let segments = [plainSegment(0, 60), plainSegment(60, 120)]
        let ranges = CoverageLedger.repeatedRanges(
            for: segments[1],
            among: segments,
            keyframes: [0, 30, 58, 90]
        )
        XCTAssertEqual(ranges.count, 1)
        XCTAssertEqual(ranges[0].start, 58, accuracy: 1e-9)
        XCTAssertEqual(ranges[0].end, 60, accuracy: 1e-9)
    }

    func testKeyframeInsideTheGapRepeatsNothing() {
        // The first segment ends at 58 and the second starts at 62; the
        // keyframe at 60 lies in blank tape between them.
        let segments = [plainSegment(0, 58), plainSegment(62, 120)]
        let ranges = CoverageLedger.repeatedRanges(
            for: segments[1],
            among: segments,
            keyframes: [0, 30, 60, 90]
        )
        XCTAssertTrue(ranges.isEmpty)
    }

    func testKeyframeBeforeTheGapRepeatsOnlyTheTailOfTheEarlierSegment() {
        let segments = [plainSegment(0, 58), plainSegment(62, 120)]
        let ranges = CoverageLedger.repeatedRanges(
            for: segments[1],
            among: segments,
            keyframes: [0, 55]
        )
        XCTAssertEqual(ranges.count, 1)
        XCTAssertEqual(ranges[0].start, 55, accuracy: 1e-9)
        XCTAssertEqual(ranges[0].end, 58, accuracy: 1e-9)
    }

    func testSegmentStartingOnAKeyframeOrAtTheStartRepeatsNothing() {
        let segments = [plainSegment(0, 60), plainSegment(60, 120)]
        let keyframes = [0.0, 30.0, 60.0]
        XCTAssertTrue(CoverageLedger.repeatedRanges(for: segments[0], among: segments, keyframes: keyframes).isEmpty)
        XCTAssertTrue(CoverageLedger.repeatedRanges(for: segments[1], among: segments, keyframes: keyframes).isEmpty)
        XCTAssertTrue(CoverageLedger.repeatedRanges(for: segments[1], among: segments, keyframes: []).isEmpty)
    }

    func testLeadInReachingBackOverTwoSegmentsRepeatsBoth() {
        let segments = [plainSegment(0, 40), plainSegment(40, 50), plainSegment(50, 100)]
        let ranges = CoverageLedger.repeatedRanges(
            for: segments[2],
            among: segments,
            keyframes: [0, 35]
        )
        XCTAssertEqual(ranges.count, 2)
        XCTAssertEqual(ranges[0].start, 35, accuracy: 1e-9)
        XCTAssertEqual(ranges[0].end, 40, accuracy: 1e-9)
        XCTAssertEqual(ranges[1].start, 40, accuracy: 1e-9)
        XCTAssertEqual(ranges[1].end, 50, accuracy: 1e-9)
    }

    func testDeclaredRepeatIsNotCountedAsASecondClaim() {
        let segments = [plainSegment(0, 60), plainSegment(60, 120)]
        let repeated = [TimeRange(start: 58, end: 60)]
        let result = CoverageLedger.build(duration: 120, segments: segments, gaps: [], repeats: repeated)

        assertTiles(result)
        let repeats = result.entries.filter { $0.kind == .repeatedFootage }
        XCTAssertEqual(repeats.count, 1)
        XCTAssertEqual(repeats[0].range, TimeRange(start: 58, end: 60))
    }

    func testOverlapBetweenSegmentsIsStillReportedWhateverIsDeclared() {
        let segments = [plainSegment(0, 62), plainSegment(60, 120)]
        let repeated = [TimeRange(start: 58, end: 60)]
        let result = CoverageLedger.build(duration: 120, segments: segments, gaps: [], repeats: repeated)
        XCTAssertFalse(result.check().doublyCovered.isEmpty)
    }
}
