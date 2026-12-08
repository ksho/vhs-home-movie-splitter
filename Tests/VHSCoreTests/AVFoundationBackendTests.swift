import AVFoundation
import CoreMedia
import XCTest
@testable import VHSCore

/// Runs the real backend against clips generated on the spot. Each test skips,
/// with the reason in the log, when the machine cannot encode video.
final class AVFoundationBackendTests: XCTestCase {

    private let backend = AVFoundationBackend()
    private let frame = 1.0 / 30.0

    private func makeClip(
        _ script: [SyntheticTape.Stretch],
        options: SyntheticTape.Options = SyntheticTape.Options()
    ) async throws -> SyntheticTape.Output {
        let clip = try await SyntheticTape.write(script, options: options)
        addTeardownBlock { SyntheticTape.remove(clip) }
        return clip
    }

    // MARK: - Probing

    func testProbeReportsDurationCodecAndAudio() async throws {
        try await RunnerCapability.requireVideoEncoding()

        let clip = try await makeClip([
            .init(.picture, seconds: 3, tone: true),
            .init(.black, seconds: 2),
        ])
        let info = try await backend.probe(clip.url)

        XCTAssertEqual(info.duration, clip.duration, accuracy: 0.1)
        XCTAssertEqual(info.videoCodec, "avc1")
        XCTAssertTrue(info.hasAudio)
        XCTAssertEqual(info.width, 320)
        XCTAssertEqual(info.height, 240)
    }

    func testClipWrittenWithoutAudioProbesAsHavingNoAudio() async throws {
        try await RunnerCapability.requireVideoEncoding()

        var options = SyntheticTape.Options()
        options.includeAudio = false
        let clip = try await makeClip([.init(.picture, seconds: 3)], options: options)
        let info = try await backend.probe(clip.url)

        XCTAssertFalse(info.hasAudio)
    }

    // MARK: - Coarse sampling

    func testCoarseSamplesMatchThePictureBlackPictureScript() async throws {
        try await RunnerCapability.requireVideoEncoding()

        let clip = try await makeClip([
            .init(.picture, seconds: 4, tone: true),
            .init(.black, seconds: 4),
            .init(.picture, seconds: 4, tone: true),
        ])
        let info = try await backend.probe(clip.url)
        let samples = try await backend.sampleFrames(
            url: clip.url,
            info: info,
            settings: .default,
            progress: { _ in }
        )
        XCTAssertGreaterThan(samples.count, 20)

        var checked = 0
        for sample in samples {
            guard let stretch = clip.stretches.first(where: { sample.time >= $0.start && sample.time < $0.end })
            else { continue }
            // Near an edge the sampler may land on either side of it.
            if sample.time - stretch.start < 0.5 || stretch.end - sample.time < 0.5 { continue }

            let expected: FrameClass = stretch.kind == .black ? .black : .content
            XCTAssertEqual(
                GapDetector.classify(sample, settings: .default),
                expected,
                "at \(sample.time)s: \(sample)"
            )
            checked += 1
        }
        XCTAssertGreaterThan(checked, 12)
    }

    func testCoarseSamplingReachesTheEndOfAClipThatIsNotAWholeNumberOfIntervals() async throws {
        try await RunnerCapability.requireVideoEncoding()

        // 5.3 s at two samples a second: the grid ends at 5.0 s.
        let clip = try await makeClip([
            .init(.picture, seconds: 3.3, tone: true),
            .init(.black, seconds: 2.0),
        ])
        let info = try await backend.probe(clip.url)
        let settings = SamplingSettings.default
        let interval = 1.0 / settings.samplesPerSecond
        let samples = try await backend.sampleFrames(
            url: clip.url,
            info: info,
            settings: settings,
            progress: { _ in }
        )

        let last = try XCTUnwrap(samples.last)
        XCTAssertLessThan(last.time, info.duration)
        XCTAssertLessThan(info.duration - last.time, interval)
        XCTAssertTrue(GapDetector.findHoles(in: samples, duration: info.duration).isEmpty)
    }

    // MARK: - Dense sampling

    func testDenseSamplesFindBothEdgesOfTheBlackStretchWithinOneFrame() async throws {
        try await RunnerCapability.requireVideoEncoding()

        let clip = try await makeClip([
            .init(.picture, seconds: 4),
            .init(.black, seconds: 4),
            .init(.picture, seconds: 4),
        ])
        guard let black = clip.stretches.first(where: { $0.kind == .black }) else {
            return XCTFail("the script has no black stretch")
        }
        let settings = DetectionSettings.default

        // The window must end inside the gap to find where it starts, and
        // begin inside it to find where it ends.
        let leading = try await backend.denseSamples(
            url: clip.url,
            start: black.start - 1.0,
            end: black.start + 0.5,
            settings: .default
        )
        let start = try XCTUnwrap(GapRefiner.refinedStart(dense: leading, settings: settings))
        XCTAssertEqual(start, black.start, accuracy: frame + 0.001)

        let trailing = try await backend.denseSamples(
            url: clip.url,
            start: black.end - 0.5,
            end: black.end + 1.0,
            settings: .default
        )
        let end = try XCTUnwrap(GapRefiner.refinedEnd(dense: trailing, settings: settings))
        XCTAssertEqual(end, black.end, accuracy: frame + 0.001)
    }

    // MARK: - Blue, white and snow through both passes

    private func expectedClass(of kind: SyntheticTape.Kind) -> FrameClass {
        switch kind {
        case .picture, .white: return .content
        case .black: return .black
        case .snow: return .noise
        case .blue: return .flatColor
        }
    }

    /// Every instant at least `margin` inside a stretch must be classified as
    /// that stretch was written, by the coarse pass and by the dense pass
    /// alike.
    private func assertBothPassesAgree(
        _ script: [SyntheticTape.Stretch],
        options: SyntheticTape.Options = SyntheticTape.Options(),
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let clip = try await makeClip(script, options: options)
        let info = try await backend.probe(clip.url)
        let coarse = try await backend.sampleFrames(
            url: clip.url,
            info: info,
            settings: .default,
            progress: { _ in }
        )
        let margin = 0.6

        for stretch in clip.stretches {
            let expected = expectedClass(of: stretch.kind)
            let inside = coarse.filter { $0.time >= stretch.start + margin && $0.time <= stretch.end - margin }
            XCTAssertGreaterThan(inside.count, 1, "coarse samples in \(stretch)", file: file, line: line)
            for sample in inside {
                XCTAssertEqual(
                    GapDetector.classify(sample, settings: .default),
                    expected,
                    "coarse, \(stretch.kind) at \(sample.time)s: \(sample)",
                    file: file,
                    line: line
                )
            }

            let dense = try await backend.denseSamples(
                url: clip.url,
                start: stretch.start + margin,
                end: stretch.end - margin,
                settings: .default
            )
            XCTAssertGreaterThan(dense.count, 10, "dense samples in \(stretch)", file: file, line: line)
            for sample in dense {
                XCTAssertEqual(
                    GapDetector.classify(sample, settings: .default),
                    expected,
                    "dense, \(stretch.kind) at \(sample.time)s: \(sample)",
                    file: file,
                    line: line
                )
            }
        }
    }

    func testBlueAndWhiteStretchesClassifyTheSameThroughBothPasses() async throws {
        try await RunnerCapability.requireVideoEncoding()

        try await assertBothPassesAgree([
            .init(.picture, seconds: 2.5),
            .init(.blue, seconds: 2.5),
            .init(.picture, seconds: 2.5),
            .init(.white, seconds: 2.5),
        ])
    }

    func testSnowAndBlackStretchesClassifyTheSameThroughBothPasses() async throws {
        try await RunnerCapability.requireVideoEncoding()

        var options = SyntheticTape.Options()
        // Per-pixel snow is averaged away by the reduction; cells that are a
        // whole number of analysis pixels wide are not.
        options.snowCellSize = 20
        try await assertBothPassesAgree([
            .init(.picture, seconds: 2.5),
            .init(.snow, seconds: 2.5),
            .init(.picture, seconds: 2.5),
            .init(.black, seconds: 2.5),
        ], options: options)
    }

    // MARK: - Audio level

    private func coarseSamples(of clip: SyntheticTape.Output) async throws -> [FrameSample] {
        let info = try await backend.probe(clip.url)
        return try await backend.sampleFrames(
            url: clip.url,
            info: info,
            settings: .default,
            progress: { _ in }
        )
    }

    func testAudioLevelSeparatesToneFromSilence() async throws {
        try await RunnerCapability.requireVideoEncoding()

        let clip = try await makeClip([
            .init(.picture, seconds: 4, tone: true),
            .init(.black, seconds: 4),
            .init(.picture, seconds: 4, tone: true),
        ])
        let samples = try await coarseSamples(of: clip)

        var tone = 0
        var silence = 0
        for sample in samples {
            guard let stretch = clip.stretches.first(where: { sample.time >= $0.start && sample.time < $0.end })
            else { continue }
            if sample.time - stretch.start < 0.75 || stretch.end - sample.time < 0.75 { continue }
            let level = try XCTUnwrap(sample.audioLevel, "no audio level at \(sample.time)s")
            if stretch.tone {
                // A 440 Hz tone at about -12 dBFS has an RMS near 0.18.
                XCTAssertGreaterThan(level, 0.1, "at \(sample.time)s")
                tone += 1
            } else {
                XCTAssertLessThan(level, DetectionSettings.default.silenceLevelThreshold, "at \(sample.time)s")
                silence += 1
            }
        }
        XCTAssertGreaterThan(tone, 4)
        XCTAssertGreaterThan(silence, 3)
    }

    func testClipWithoutAnAudioTrackHasNoAudioLevels() async throws {
        try await RunnerCapability.requireVideoEncoding()

        var options = SyntheticTape.Options()
        options.includeAudio = false
        let clip = try await makeClip([.init(.picture, seconds: 3)], options: options)
        let samples = try await coarseSamples(of: clip)

        XCTAssertFalse(samples.isEmpty)
        XCTAssertTrue(samples.allSatisfy { $0.audioLevel == nil })
    }

    // MARK: - The automatic-cut rule on generated footage

    /// The one gap the script's blank stretch makes, as the real backend and
    /// the detector see it.
    private func gapFound(
        _ script: [SyntheticTape.Stretch],
        options: SyntheticTape.Options = SyntheticTape.Options()
    ) async throws -> Gap {
        let clip = try await makeClip(script, options: options)
        let samples = try await coarseSamples(of: clip)
        let gaps = GapDetector.findGaps(in: samples, settings: .default, duration: clip.duration)
        XCTAssertEqual(gaps.count, 1, "\(gaps)")
        return try XCTUnwrap(gaps.first)
    }

    func testThreeSecondsOfBlueIsAnAutomaticCut() async throws {
        try await RunnerCapability.requireVideoEncoding()

        let gap = try await gapFound([
            .init(.picture, seconds: 4, tone: true),
            .init(.blue, seconds: 3),
            .init(.picture, seconds: 4, tone: true),
        ])
        XCTAssertEqual(gap.kind, .flatColor)
        XCTAssertTrue(GapDetector.isAutomaticCut(gap, settings: .default))
    }

    func testBrightFlatWallIsNotABlankStretch() async throws {
        try await RunnerCapability.requireVideoEncoding()

        let clip = try await makeClip([
            .init(.picture, seconds: 4, tone: true),
            .init(.white, seconds: 3, tone: true),
            .init(.picture, seconds: 4, tone: true),
        ])
        let samples = try await coarseSamples(of: clip)
        let gaps = GapDetector.findGaps(in: samples, settings: .default, duration: clip.duration)
        XCTAssertTrue(gaps.isEmpty, "\(gaps)")
    }

    func testThreeSecondsOfBlackWithToneIsOnlyASuggestion() async throws {
        try await RunnerCapability.requireVideoEncoding()

        let gap = try await gapFound([
            .init(.picture, seconds: 4, tone: true),
            .init(.black, seconds: 3, tone: true),
            .init(.picture, seconds: 4, tone: true),
        ])
        XCTAssertEqual(gap.kind, .black)
        XCTAssertEqual(gap.audio, .sound)
        XCTAssertFalse(GapDetector.isAutomaticCut(gap, settings: .default))
    }

    func testThreeSecondsOfBlackWithSilenceIsAnAutomaticCut() async throws {
        try await RunnerCapability.requireVideoEncoding()

        let gap = try await gapFound([
            .init(.picture, seconds: 4, tone: true),
            .init(.black, seconds: 3),
            .init(.picture, seconds: 4, tone: true),
        ])
        XCTAssertEqual(gap.kind, .black)
        XCTAssertEqual(gap.audio, .silent)
        XCTAssertTrue(GapDetector.isAutomaticCut(gap, settings: .default))
    }

    func testThreeSecondsOfSnowWithLoudAudioIsAnAutomaticCut() async throws {
        try await RunnerCapability.requireVideoEncoding()

        var options = SyntheticTape.Options()
        options.snowCellSize = 20
        let gap = try await gapFound([
            .init(.picture, seconds: 4, tone: true),
            .init(.snow, seconds: 3, tone: true),
            .init(.picture, seconds: 4, tone: true),
        ], options: options)
        XCTAssertEqual(gap.kind, .noise)
        XCTAssertEqual(gap.audio, .sound)
        XCTAssertTrue(GapDetector.isAutomaticCut(gap, settings: .default))
    }

    func testThreeSecondsOfBlackOnAClipWithNoAudioTrackIsOnlyASuggestion() async throws {
        try await RunnerCapability.requireVideoEncoding()

        var options = SyntheticTape.Options()
        options.includeAudio = false
        let gap = try await gapFound([
            .init(.picture, seconds: 4),
            .init(.black, seconds: 3),
            .init(.picture, seconds: 4),
        ], options: options)
        XCTAssertEqual(gap.kind, .black)
        XCTAssertEqual(gap.audio, .unknown)
        XCTAssertFalse(GapDetector.isAutomaticCut(gap, settings: .default))
    }

    // MARK: - Keyframes

    func testFourSecondKeyframeIntervalPutsSyncSamplesAtZeroFourAndEight() async throws {
        try await RunnerCapability.requireVideoEncoding()

        var options = SyntheticTape.Options()
        options.keyframeInterval = 4
        options.includeAudio = false
        let clip = try await makeClip([.init(.picture, seconds: 12)], options: options)

        let keyframes = try await syncSampleTimes(of: clip.url)

        for expected in [0.0, 4.0, 8.0] {
            XCTAssertTrue(
                keyframes.contains { abs($0 - expected) < 0.05 },
                "no sync sample near \(expected)s in \(keyframes)"
            )
        }
    }

    /// Presentation times of every sample the container marks as a sync
    /// sample, read straight from the track without decoding.
    private func syncSampleTimes(of url: URL) async throws -> [Double] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        XCTAssertTrue(reader.canAdd(output))
        reader.add(output)
        XCTAssertTrue(reader.startReading(), "\(String(describing: reader.error))")

        var times: [Double] = []
        while let buffer = output.copyNextSampleBuffer() {
            let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false)
                as? [[CFString: Any]]
            let notSync = (attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
            if !notSync {
                times.append(CMSampleBufferGetPresentationTimeStamp(buffer).seconds)
            }
        }
        return times.sorted()
    }
}
