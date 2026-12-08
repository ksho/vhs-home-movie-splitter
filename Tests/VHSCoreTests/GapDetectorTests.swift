import XCTest
@testable import VHSCore

final class GapDetectorTests: XCTestCase {

    // MARK: - Synthetic tape building

    /// Values chosen to sit clearly either side of the default thresholds, so
    /// these tests exercise the segmentation logic rather than the constants.
    private enum Look {
        static let content = (mean: 0.40, stdDev: 0.15, delta: 0.05)
        static let black = (mean: 0.03, stdDev: 0.01, delta: 0.005)
        static let snow = (mean: 0.50, stdDev: 0.35, delta: 0.40)
        /// A solid blue screen is dark in luma, which is why it must not be
        /// mistaken for black.
        static let blueScreen = (mean: 0.11, stdDev: 0.01, delta: 0.005)
        /// A white wall: flat and still like black, but bright and colourless.
        static let whiteWall = (mean: 0.92, stdDev: 0.01, delta: 0.005)
    }

    /// Audio levels as the backend would report them: well under and well
    /// over the silence threshold.
    private enum Audio {
        static let silent = 0.0
        static let loud = 0.2
    }

    private struct Run {
        var look: (mean: Double, stdDev: Double, delta: Double)
        var seconds: Double
        var blueChroma: Double = 0
        /// Nil is no reading at all, as for a file without an audio track.
        var audio: Double?
    }

    private func tape(_ runs: [Run], sampleRate: Double = 2.0) -> (samples: [FrameSample], duration: Double) {
        let interval = 1.0 / sampleRate
        var samples: [FrameSample] = []
        var time = 0.0
        for run in runs {
            let count = Int((run.seconds / interval).rounded())
            for _ in 0..<count {
                samples.append(
                    FrameSample(
                        time: time,
                        meanLuma: run.look.mean,
                        stdDevLuma: run.look.stdDev,
                        temporalDelta: run.look.delta,
                        blueChroma: run.blueChroma,
                        audioLevel: run.audio
                    )
                )
                time += interval
            }
        }
        return (samples, time)
    }

    /// Detects gaps and holes, partitions, and asserts the ledger accounts for
    /// every second exactly once.
    private func assertLedgerTiles(
        samples: [FrameSample],
        duration: Double,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let settings = DetectionSettings.default
        let gaps = GapDetector.findGaps(in: samples, settings: settings, duration: duration)
        let holes = GapDetector.findHoles(in: samples, duration: duration, settings: settings)
        let segments = GapDetector.partition(gaps: gaps, duration: duration, settings: settings)
        let ledger = CoverageLedger.build(duration: duration, segments: segments, gaps: gaps, holes: holes)
        let report = ledger.check()
        XCTAssertTrue(report.uncovered.isEmpty, "uncovered: \(report.uncovered)", file: file, line: line)
        XCTAssertTrue(report.doublyCovered.isEmpty, "doubly covered: \(report.doublyCovered)", file: file, line: line)
    }

    // MARK: - Classification

    func testClassification() {
        let settings = DetectionSettings.default
        XCTAssertEqual(
            GapDetector.classify(
                FrameSample(time: 0, meanLuma: 0.03, stdDevLuma: 0.01, temporalDelta: 0.005),
                settings: settings
            ),
            .black
        )
        XCTAssertEqual(
            GapDetector.classify(
                FrameSample(time: 0, meanLuma: 0.5, stdDevLuma: 0.35, temporalDelta: 0.40),
                settings: settings
            ),
            .noise
        )
        XCTAssertEqual(
            GapDetector.classify(
                FrameSample(time: 0, meanLuma: 0.4, stdDevLuma: 0.15, temporalDelta: 0.05),
                settings: settings
            ),
            .content
        )
    }

    func testDarkButDetailedSceneIsNotABlackGap() {
        // A night shot is dark without being flat. Treating it as a gap would
        // cut a recording in half.
        let sample = FrameSample(time: 0, meanLuma: 0.08, stdDevLuma: 0.12, temporalDelta: 0.04)
        XCTAssertEqual(GapDetector.classify(sample, settings: .default), .content)
    }

    func testBusyPictureIsNotSnow() {
        // High spatial detail alone is a textured picture, not analog snow.
        // Snow has to be changing completely frame to frame as well.
        let sample = FrameSample(time: 0, meanLuma: 0.45, stdDevLuma: 0.30, temporalDelta: 0.03)
        XCTAssertEqual(GapDetector.classify(sample, settings: .default), .content)
    }

    func testFastMotionIsNotSnow() {
        let sample = FrameSample(time: 0, meanLuma: 0.45, stdDevLuma: 0.12, temporalDelta: 0.35)
        XCTAssertEqual(GapDetector.classify(sample, settings: .default), .content)
    }

    // MARK: - Gaps

    func testFindsBlackGap() {
        let (samples, _) = tape([
            Run(look: Look.content, seconds: 60),
            Run(look: Look.black, seconds: 3),
            Run(look: Look.content, seconds: 60),
        ])
        let gaps = GapDetector.findGaps(in: samples, settings: .default)
        XCTAssertEqual(gaps.count, 1)
        XCTAssertEqual(gaps.first?.kind, .black)
        XCTAssertEqual(gaps.first?.start ?? 0, 60.0, accuracy: 0.6)
        XCTAssertEqual(gaps.first?.duration ?? 0, 3.0, accuracy: 0.6)
    }

    func testFindsSnowGap() {
        let (samples, _) = tape([
            Run(look: Look.content, seconds: 40),
            Run(look: Look.snow, seconds: 5),
            Run(look: Look.content, seconds: 40),
        ])
        let gaps = GapDetector.findGaps(in: samples, settings: .default)
        XCTAssertEqual(gaps.count, 1)
        XCTAssertEqual(gaps.first?.kind, .noise)
    }

    func testBriefDipIsNotAGap() {
        // A one-second fade or dropout is not a recording boundary.
        let (samples, _) = tape([
            Run(look: Look.content, seconds: 60),
            Run(look: Look.black, seconds: 1),
            Run(look: Look.content, seconds: 60),
        ])
        XCTAssertTrue(GapDetector.findGaps(in: samples, settings: .default).isEmpty)
    }

    func testEmptyAndSingleSampleInputs() {
        XCTAssertTrue(GapDetector.findGaps(in: [], settings: .default).isEmpty)
        let single = [FrameSample(time: 0, meanLuma: 0.0, stdDevLuma: 0.0, temporalDelta: 0.0)]
        XCTAssertTrue(GapDetector.findGaps(in: single, settings: .default).isEmpty)
    }

    // MARK: - Segments

    func testSplitsIntoTwoSegments() {
        let (samples, duration) = tape([
            Run(look: Look.content, seconds: 60),
            Run(look: Look.black, seconds: 3, audio: Audio.silent),
            Run(look: Look.content, seconds: 60),
        ])
        let segments = GapDetector.segments(from: samples, duration: duration, settings: .default)

        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments[0].startReason, .startOfTape)
        XCTAssertEqual(segments[0].endReason, .blackGap)
        XCTAssertEqual(segments[1].startReason, .blackGap)
        XCTAssertEqual(segments[1].endReason, .endOfTape)
        XCTAssertEqual(segments[0].duration, 60, accuracy: 1.0)
        XCTAssertEqual(segments[1].duration, 60, accuracy: 1.0)
        assertLedgerTiles(samples: samples, duration: duration)
    }

    func testGapContentIsExcludedFromBothSegments() {
        let (samples, duration) = tape([
            Run(look: Look.content, seconds: 60),
            Run(look: Look.black, seconds: 4, audio: Audio.silent),
            Run(look: Look.content, seconds: 60),
        ])
        let segments = GapDetector.segments(from: samples, duration: duration, settings: .default)
        XCTAssertEqual(segments.count, 2)
        // Each segment reaches into the gap by at most the boundary margin.
        let margin = DetectionSettings.default.boundaryMargin
        XCTAssertLessThanOrEqual(segments[0].end, 60.0 + margin)
        XCTAssertGreaterThanOrEqual(segments[1].start, 64.0 - margin)
    }

    func testShortStretchBetweenGapsIsKeptAndFlaggedShort() {
        // A 12-second clip between two snow gaps is still footage.
        let (samples, duration) = tape([
            Run(look: Look.content, seconds: 60),
            Run(look: Look.snow, seconds: 3),
            Run(look: Look.content, seconds: 12),
            Run(look: Look.snow, seconds: 3),
            Run(look: Look.content, seconds: 60),
        ])
        let segments = GapDetector.segments(from: samples, duration: duration, settings: .default)
        XCTAssertEqual(segments.count, 3)
        XCTAssertTrue(segments[1].isShort)
        XCTAssertTrue(segments[1].isEnabled)
        XCTAssertEqual(segments[1].duration, 13, accuracy: 1.0)
        XCTAssertFalse(segments[0].isShort)
        XCTAssertFalse(segments[2].isShort)
        assertLedgerTiles(samples: samples, duration: duration)
    }

    func testLessThanASecondOfPictureBetweenGapsIsNotDropped() {
        let first = Gap(start: 10, end: 20, kind: .black)
        let second = Gap(start: 20.8, end: 30, kind: .black)
        let segments = GapDetector.partition(
            gaps: [first, second],
            duration: 60,
            settings: .default
        )
        XCTAssertEqual(segments.count, 3)
        XCTAssertTrue(segments[1].isShort)
        XCTAssertEqual(segments[1].start, 19.5, accuracy: 0.001)
        XCTAssertEqual(segments[1].end, 21.3, accuracy: 0.001)
    }

    func testLeadingAndTrailingBlankMakeNoSegments() {
        let gaps = [
            Gap(start: 0, end: 5, kind: .black),
            Gap(start: 65, end: 70, kind: .noise),
        ]
        let segments = GapDetector.partition(gaps: gaps, duration: 70, settings: .default)
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments[0].start, 4.5, accuracy: 0.001)
        XCTAssertEqual(segments[0].end, 65.5, accuracy: 0.001)
        XCTAssertEqual(segments[0].startReason, .blackGap)
        XCTAssertEqual(segments[0].endReason, .noiseGap)
    }

    func testBlankReachingTheEndOfTheFileExtendsPastTheLastSample() {
        // The last sample sits half a second before the end of the file.
        let (samples, duration) = tape([
            Run(look: Look.content, seconds: 60),
            Run(look: Look.black, seconds: 5),
        ])
        let gaps = GapDetector.findGaps(in: samples, settings: .default, duration: duration)
        XCTAssertEqual(gaps.count, 1)
        XCTAssertEqual(gaps[0].end, duration, accuracy: 0.001)
    }

    func testGapsDoNotSpanAHoleInTheSamples() {
        // Black on both sides of 20 unobserved seconds is not 23 seconds of
        // blank: nothing is known about the middle.
        var samples: [FrameSample] = []
        for index in 0..<3 {
            samples.append(
                FrameSample(time: Double(index) * 0.5, meanLuma: 0.03, stdDevLuma: 0.01, temporalDelta: 0.005)
            )
        }
        for index in 0..<3 {
            samples.append(
                FrameSample(time: 21.5 + Double(index) * 0.5, meanLuma: 0.03, stdDevLuma: 0.01, temporalDelta: 0.005)
            )
        }
        let gaps = GapDetector.findGaps(in: samples, settings: .default)
        XCTAssertTrue(gaps.isEmpty)
        let holes = GapDetector.findHoles(in: samples, duration: 23, settings: .default)
        XCTAssertEqual(holes.count, 1)
        XCTAssertEqual(holes[0].start, 1.0, accuracy: 0.001)
        XCTAssertEqual(holes[0].end, 21.5, accuracy: 0.001)
    }

    func testTapeWithNoGapsIsOneSegment() {
        let (samples, duration) = tape([Run(look: Look.content, seconds: 300)])
        let segments = GapDetector.segments(from: samples, duration: duration, settings: .default)
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments[0].startReason, .startOfTape)
        XCTAssertEqual(segments[0].endReason, .endOfTape)
    }

    func testMultipleGapsProduceMultipleSegments() {
        let (samples, duration) = tape([
            Run(look: Look.content, seconds: 45),
            Run(look: Look.black, seconds: 3, audio: Audio.silent),
            Run(look: Look.content, seconds: 45),
            Run(look: Look.snow, seconds: 4),
            Run(look: Look.content, seconds: 45),
        ])
        let segments = GapDetector.segments(from: samples, duration: duration, settings: .default)
        XCTAssertEqual(segments.count, 3)
        XCTAssertEqual(segments[1].endReason, .noiseGap)
        XCTAssertEqual(segments[2].startReason, .noiseGap)
        assertLedgerTiles(samples: samples, duration: duration)
    }

    func testLeadingAndTrailingBlackAreTrimmed() {
        let (samples, duration) = tape([
            Run(look: Look.black, seconds: 5, audio: Audio.silent),
            Run(look: Look.content, seconds: 60),
            Run(look: Look.black, seconds: 5, audio: Audio.silent),
        ])
        let segments = GapDetector.segments(from: samples, duration: duration, settings: .default)
        XCTAssertEqual(segments.count, 1)
        XCTAssertGreaterThanOrEqual(segments[0].start, 4.0)
        XCTAssertLessThanOrEqual(segments[0].end, 66.0)
        assertLedgerTiles(samples: samples, duration: duration)
    }

    // MARK: - Clock-driven boundaries

    func testClockJumpSplitsContinuousFootage() {
        // Two recordings made back to back. The picture runs straight through,
        // so only the burned-in clock reveals the boundary.
        let (samples, duration) = tape([Run(look: Look.content, seconds: 200)])

        let withoutClock = GapDetector.segments(from: samples, duration: duration, settings: .default)
        XCTAssertEqual(withoutClock.count, 1)

        let withClock = GapDetector.segments(
            from: samples,
            duration: duration,
            clockBoundaries: [100],
            settings: .default
        )
        XCTAssertEqual(withClock.count, 2)
        XCTAssertEqual(withClock[0].endReason, .clockJump)
        XCTAssertEqual(withClock[1].startReason, .clockJump)
    }

    func testClockJumpInsideAnExistingGapIsNotDoubleCounted() {
        // The clock changing across a black gap is the same event the gap
        // already describes, not a second boundary.
        let (samples, duration) = tape([
            Run(look: Look.content, seconds: 60),
            Run(look: Look.black, seconds: 4, audio: Audio.silent),
            Run(look: Look.content, seconds: 60),
        ])
        let segments = GapDetector.segments(
            from: samples,
            duration: duration,
            clockBoundaries: [62],
            settings: .default
        )
        XCTAssertEqual(segments.count, 2)
    }

    func testClockBoundariesOutsideTheTapeAreIgnored() {
        let (samples, duration) = tape([Run(look: Look.content, seconds: 100)])
        let segments = GapDetector.segments(
            from: samples,
            duration: duration,
            clockBoundaries: [-5, 0, duration + 10],
            settings: .default
        )
        XCTAssertEqual(segments.count, 1)
    }

    // MARK: - Blue screen

    func testSolidBlueIsFlatColourNotBlack() {
        let sample = FrameSample(
            time: 0,
            meanLuma: Look.blueScreen.mean,
            stdDevLuma: Look.blueScreen.stdDev,
            temporalDelta: Look.blueScreen.delta,
            blueChroma: 0.8
        )
        XCTAssertEqual(GapDetector.classify(sample, settings: .default), .flatColor)
    }

    func testBrightFlatWallIsNotBlank() {
        let sample = FrameSample(
            time: 0,
            meanLuma: Look.whiteWall.mean,
            stdDevLuma: Look.whiteWall.stdDev,
            temporalDelta: Look.whiteWall.delta,
            blueChroma: 0
        )
        XCTAssertEqual(GapDetector.classify(sample, settings: .default), .content)
    }

    func testBluishPictureIsNotABlueScreen() {
        // Strong blue chroma with detail, or with motion, is a sky or a pool.
        let detailed = FrameSample(time: 0, meanLuma: 0.4, stdDevLuma: 0.15, temporalDelta: 0.02, blueChroma: 0.8)
        let moving = FrameSample(time: 0, meanLuma: 0.4, stdDevLuma: 0.01, temporalDelta: 0.15, blueChroma: 0.8)
        XCTAssertEqual(GapDetector.classify(detailed, settings: .default), .content)
        XCTAssertEqual(GapDetector.classify(moving, settings: .default), .content)
    }

    func testBlueStretchIsAFlatColourGapAndAnAutomaticCut() throws {
        let (samples, duration) = tape([
            Run(look: Look.content, seconds: 40),
            Run(look: Look.blueScreen, seconds: 3, blueChroma: 0.8),
            Run(look: Look.content, seconds: 40),
        ])
        let gaps = GapDetector.findGaps(in: samples, settings: .default, duration: duration)
        XCTAssertEqual(gaps.count, 1)
        XCTAssertEqual(gaps.first?.kind, .flatColor)
        XCTAssertEqual(gaps.first?.reason, .blueGap)
        // The audio is not consulted for blue.
        XCTAssertEqual(gaps.first?.audio, .unknown)
        let gap = try XCTUnwrap(gaps.first)
        XCTAssertTrue(GapDetector.isAutomaticCut(gap, settings: .default))
        XCTAssertEqual(GapDetector.segments(from: samples, duration: duration).count, 2)
    }

    func testOneBlueFrameInADarkStretchLeavesItBlack() {
        var samples = tape([
            Run(look: Look.content, seconds: 20),
            Run(look: Look.black, seconds: 3, audio: Audio.silent),
            Run(look: Look.content, seconds: 20),
        ]).samples
        let middle = samples.firstIndex { $0.time >= 21.5 } ?? 0
        samples[middle].blueChroma = 0.8
        samples[middle].meanLuma = Look.blueScreen.mean
        let gaps = GapDetector.findGaps(in: samples, settings: .default)
        XCTAssertEqual(gaps.count, 1)
        XCTAssertEqual(gaps.first?.kind, .black)
    }

    // MARK: - Audio and the automatic-cut rule

    private func onlyGap(_ runs: [Run]) throws -> Gap {
        let (samples, duration) = tape(runs)
        let gaps = GapDetector.findGaps(in: samples, settings: .default, duration: duration)
        XCTAssertEqual(gaps.count, 1)
        return try XCTUnwrap(gaps.first)
    }

    func testBlackWithSilentAudioIsAnAutomaticCut() throws {
        let gap = try onlyGap([
            Run(look: Look.content, seconds: 40, audio: Audio.loud),
            Run(look: Look.black, seconds: 3, audio: Audio.silent),
            Run(look: Look.content, seconds: 40, audio: Audio.loud),
        ])
        XCTAssertEqual(gap.kind, .black)
        XCTAssertEqual(gap.audio, .silent)
        XCTAssertTrue(GapDetector.isAutomaticCut(gap, settings: .default))
    }

    func testBlackWithSoundIsOnlyASuggestion() throws {
        let runs = [
            Run(look: Look.content, seconds: 40, audio: Audio.loud),
            Run(look: Look.black, seconds: 3, audio: Audio.loud),
            Run(look: Look.content, seconds: 40, audio: Audio.loud),
        ]
        let gap = try onlyGap(runs)
        XCTAssertEqual(gap.audio, .sound)
        XCTAssertFalse(GapDetector.isAutomaticCut(gap, settings: .default))

        // No file boundary is made from it.
        let (samples, duration) = tape(runs)
        XCTAssertEqual(GapDetector.segments(from: samples, duration: duration).count, 1)
    }

    func testBlackWithNoAudioReadingIsOnlyASuggestion() throws {
        let gap = try onlyGap([
            Run(look: Look.content, seconds: 40),
            Run(look: Look.black, seconds: 3),
            Run(look: Look.content, seconds: 40),
        ])
        XCTAssertEqual(gap.audio, .unknown)
        XCTAssertFalse(GapDetector.isAutomaticCut(gap, settings: .default))
    }

    func testSnowIsAnAutomaticCutWhateverTheAudio() throws {
        let gap = try onlyGap([
            Run(look: Look.content, seconds: 40, audio: Audio.loud),
            Run(look: Look.snow, seconds: 3, audio: Audio.loud),
            Run(look: Look.content, seconds: 40, audio: Audio.loud),
        ])
        XCTAssertEqual(gap.kind, .noise)
        XCTAssertEqual(gap.audio, .sound)
        XCTAssertTrue(GapDetector.isAutomaticCut(gap, settings: .default))
    }

    func testSnowShorterThanTheAutomaticDurationIsOnlyASuggestion() {
        let gap = Gap(start: 10, end: 11, kind: .noise)
        XCTAssertFalse(GapDetector.isAutomaticCut(gap, settings: .default))
    }

    func testOneMissingAudioReadingMakesTheVerdictUnknown() throws {
        var samples = tape([
            Run(look: Look.content, seconds: 20),
            Run(look: Look.black, seconds: 4, audio: Audio.silent),
            Run(look: Look.content, seconds: 20),
        ]).samples
        let inside = samples.firstIndex { $0.time >= 22.0 } ?? 0
        samples[inside].audioLevel = nil
        let gaps = GapDetector.findGaps(in: samples, settings: .default)
        XCTAssertEqual(gaps.first?.audio, .unknown)
    }

    func testOneLoudReadingInsideTheBlackMakesItSound() throws {
        var samples = tape([
            Run(look: Look.content, seconds: 20),
            Run(look: Look.black, seconds: 4, audio: Audio.silent),
            Run(look: Look.content, seconds: 20),
        ]).samples
        let inside = samples.firstIndex { $0.time >= 22.0 } ?? 0
        samples[inside].audioLevel = Audio.loud
        let gaps = GapDetector.findGaps(in: samples, settings: .default)
        XCTAssertEqual(gaps.first?.audio, .sound)
    }

    func testSoundSpillingIntoTheEdgesOfABlackRunDoesNotSpoilSilence() throws {
        // The first and last readings of a run are windows that reach across
        // the edge into the recording beside it.
        var samples = tape([
            Run(look: Look.content, seconds: 20),
            Run(look: Look.black, seconds: 4, audio: Audio.silent),
            Run(look: Look.content, seconds: 20),
        ]).samples
        let first = samples.firstIndex { $0.time >= 20.0 } ?? 0
        let last = samples.lastIndex { $0.time < 24.0 } ?? 0
        samples[first].audioLevel = Audio.loud
        samples[last].audioLevel = Audio.loud
        let gaps = GapDetector.findGaps(in: samples, settings: .default)
        XCTAssertEqual(gaps.first?.audio, .silent)
    }

    // MARK: - The first picture after a blank is not snow

    /// Twenty seconds of picture, four black samples, then the first bright
    /// frame after them (contrasty and very different from black, so it
    /// classes as noise on its own), then more picture. Every sample carries
    /// the same audio reading.
    private func blankThenBrightFrame(audio: Double?) -> (samples: [FrameSample], brightTime: Double) {
        var samples = tape([Run(look: Look.content, seconds: 20, audio: audio)]).samples
        for index in 0..<4 {
            samples.append(
                FrameSample(
                    time: 20.0 + Double(index) * 0.5,
                    meanLuma: Look.black.mean,
                    stdDevLuma: Look.black.stdDev,
                    temporalDelta: Look.black.delta,
                    audioLevel: audio
                )
            )
        }
        let brightTime = 22.0
        samples.append(
            FrameSample(
                time: brightTime,
                meanLuma: 0.4,
                stdDevLuma: 0.25,
                temporalDelta: 0.3,
                audioLevel: audio
            )
        )
        for index in 1...20 {
            samples.append(
                FrameSample(
                    time: brightTime + Double(index) * 0.5,
                    meanLuma: Look.content.mean,
                    stdDevLuma: Look.content.stdDev,
                    temporalDelta: Look.content.delta,
                    audioLevel: audio
                )
            )
        }
        return (samples, brightTime)
    }

    func testFirstBrightFrameAfterBlackIsNotPartOfTheGap() throws {
        let (samples, brightTime) = blankThenBrightFrame(audio: Audio.silent)
        XCTAssertEqual(GapDetector.classify(samples[44], settings: .default), .noise)

        let gaps = GapDetector.findGaps(in: samples, settings: .default)
        XCTAssertEqual(gaps.count, 1)
        let gap = try XCTUnwrap(gaps.first)
        XCTAssertEqual(gap.kind, .black)
        XCTAssertEqual(gap.start, 20.0, accuracy: 0.001)
        XCTAssertLessThanOrEqual(gap.end, brightTime + 0.001)
    }

    func testFirstBrightFrameAfterBlackWithSoundIsNotAnAutomaticCut() throws {
        let (samples, brightTime) = blankThenBrightFrame(audio: Audio.loud)

        let gaps = GapDetector.findGaps(in: samples, settings: .default)
        XCTAssertEqual(gaps.count, 1)
        let gap = try XCTUnwrap(gaps.first)
        XCTAssertEqual(gap.kind, .black)
        XCTAssertEqual(gap.audio, .sound)
        XCTAssertLessThanOrEqual(gap.end, brightTime + 0.001)
        XCTAssertFalse(GapDetector.isAutomaticCut(gap, settings: .default))
    }

    func testSnowRunAfterBlackIsStillANoiseGap() throws {
        let gap = try onlyGap([
            Run(look: Look.content, seconds: 20, audio: Audio.loud),
            Run(look: Look.black, seconds: 1, audio: Audio.silent),
            Run(look: Look.snow, seconds: 3, audio: Audio.loud),
            Run(look: Look.content, seconds: 20, audio: Audio.loud),
        ])
        XCTAssertEqual(gap.kind, .noise)
        XCTAssertTrue(GapDetector.isAutomaticCut(gap, settings: .default))
    }

    // MARK: - The unseen head of the tape

    func testBlankAtALateFirstSampleDoesNotClaimTheUnseenHead() throws {
        // The first decoded sample is at 10 s: nothing is known about 0...10.
        var samples = tape([
            Run(look: Look.snow, seconds: 3),
            Run(look: Look.content, seconds: 20),
        ]).samples
        for index in samples.indices {
            samples[index].time += 10.0
        }
        let duration = 33.0

        let gaps = GapDetector.findGaps(in: samples, settings: .default, duration: duration)
        XCTAssertEqual(gaps.count, 1)
        let gap = try XCTUnwrap(gaps.first)
        XCTAssertEqual(gap.start, 10.0, accuracy: 0.001)

        let segments = GapDetector.partition(gaps: gaps, duration: duration, settings: .default)
        let first = try XCTUnwrap(segments.first)
        XCTAssertEqual(first.start, 0.0, accuracy: 0.001)
        XCTAssertGreaterThan(first.end, 10.0)
    }

    func testAGapSurvivesARoundTrip() throws {
        let round = try JSONDecoder().decode(Gap.self, from: JSONEncoder().encode(
            Gap(start: 1, end: 5, kind: .flatColor, audio: .silent)
        ))
        XCTAssertEqual(round, Gap(start: 1, end: 5, kind: .flatColor, audio: .silent))
    }

    func testSamplesWrittenBeforeChromaAndAudioAreRefused() {
        let old = Data(#"{"time":0,"meanLuma":0.4,"stdDevLuma":0.1,"temporalDelta":0.05}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(FrameSample.self, from: old))
    }

    // MARK: - Settings

    func testLoweringMinimumGapFindsMoreBoundaries() {
        let (samples, duration) = tape([
            Run(look: Look.content, seconds: 60),
            Run(look: Look.black, seconds: 1, audio: Audio.silent),
            Run(look: Look.content, seconds: 60),
        ])

        var settings = DetectionSettings.default
        XCTAssertEqual(GapDetector.segments(from: samples, duration: duration, settings: settings).count, 1)

        settings.minGapDuration = 0.75
        XCTAssertEqual(GapDetector.segments(from: samples, duration: duration, settings: settings).count, 2)
    }

    func testChunkCountIsBoundedByTapeLength() {
        // No point splitting a two-minute tape across eight readers.
        let settings = SamplingSettings.default
        XCTAssertEqual(settings.resolvedChunkCount(duration: 60), 1)
        XCTAssertGreaterThanOrEqual(settings.resolvedChunkCount(duration: 7200), 1)
        XCTAssertLessThanOrEqual(settings.resolvedChunkCount(duration: 7200), 8)
    }
}
