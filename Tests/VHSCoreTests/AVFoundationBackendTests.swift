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
