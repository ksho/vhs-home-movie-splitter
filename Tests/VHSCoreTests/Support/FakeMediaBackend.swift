import Foundation
@testable import VHSCore

/// A scripted stand-in for the real media backend, so pipeline behaviour can
/// be tested without decoding any video.
///
/// The tape is described as a list of stretches; coarse and dense samples are
/// both read off that script, so a gap edge sits at a known instant that the
/// coarse grid may straddle.
struct FakeMediaBackend: MediaBackend {

    struct Stretch {
        var start: Double
        var end: Double
        var kind: FrameClass

        init(_ start: Double, _ end: Double, _ kind: FrameClass) {
            self.start = start
            self.end = end
            self.kind = kind
        }
    }

    var name: String { "fake" }

    var duration: Double
    /// Anything not covered by a stretch is picture.
    var stretches: [Stretch]
    /// Spacing of the dense frames.
    var denseStep: Double
    /// When set, dense windows come back entirely blank, whatever the script says.
    var denseAlwaysBlank: Bool

    init(
        duration: Double,
        stretches: [Stretch] = [],
        denseStep: Double = 0.1,
        denseAlwaysBlank: Bool = false
    ) {
        self.duration = duration
        self.stretches = stretches
        self.denseStep = denseStep
        self.denseAlwaysBlank = denseAlwaysBlank
    }

    func kind(at time: Double) -> FrameClass {
        let slack = 1e-9
        for stretch in stretches {
            if time >= stretch.start - slack && time < stretch.end - slack {
                return stretch.kind
            }
        }
        return .content
    }

    static func sample(at time: Double, kind: FrameClass) -> FrameSample {
        switch kind {
        case .content:
            return FrameSample(time: time, meanLuma: 0.40, stdDevLuma: 0.15, temporalDelta: 0.05)
        case .black:
            return FrameSample(time: time, meanLuma: 0.03, stdDevLuma: 0.01, temporalDelta: 0.005)
        case .noise:
            return FrameSample(time: time, meanLuma: 0.50, stdDevLuma: 0.35, temporalDelta: 0.40)
        }
    }

    var info: MediaInfo {
        MediaInfo(
            duration: duration,
            videoCodec: "avc1",
            width: 640,
            height: 480,
            nominalFrameRate: 30,
            hasAudio: false,
            passthroughFileExtension: "mp4"
        )
    }

    func canOpen(_ url: URL) async -> Bool { true }

    func probe(_ url: URL) async throws -> MediaInfo { info }

    func sampleFrames(
        url: URL,
        info: MediaInfo,
        settings: SamplingSettings,
        progress: @Sendable @escaping (Double) -> Void
    ) async throws -> [FrameSample] {
        let interval = 1.0 / settings.samplesPerSecond
        var samples: [FrameSample] = []
        var index = 0
        while Double(index) * interval < duration - 1e-9 {
            let time = Double(index) * interval
            samples.append(FakeMediaBackend.sample(at: time, kind: kind(at: time)))
            index += 1
        }
        return samples
    }

    func denseSamples(
        url: URL,
        start: Double,
        end: Double,
        settings: SamplingSettings
    ) async throws -> [FrameSample] {
        var samples: [FrameSample] = []
        var index = 0
        while start + Double(index) * denseStep <= end + 1e-9 {
            let time = start + Double(index) * denseStep
            let frameKind: FrameClass = denseAlwaysBlank ? .black : kind(at: time)
            samples.append(FakeMediaBackend.sample(at: time, kind: frameKind))
            index += 1
        }
        return samples
    }

    func ocrFrames(
        url: URL,
        at times: [Double],
        bottomStripFraction: Double
    ) async throws -> [OCRFrame] { [] }

    func exportSegment(url: URL, start: Double, end: Double, to output: URL) async throws {
        FileManager.default.createFile(atPath: output.path, contents: Data("segment".utf8))
    }
}
