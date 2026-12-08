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
        /// Whether there is sound during the stretch. Only read when the
        /// backend has an audio track.
        var loud: Bool

        init(_ start: Double, _ end: Double, _ kind: FrameClass, loud: Bool = false) {
            self.start = start
            self.end = end
            self.kind = kind
            self.loud = loud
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
    /// Whether the tape has an audio track. When it does, picture carries
    /// sound and a stretch carries sound only if marked `loud`.
    var hasAudio: Bool
    /// Keyframe times the source reports, ascending.
    var keyframes: [Double] = []
    /// When set, the source cannot be copied into any container.
    var refusesPassthrough = false
    /// What reopening an exported file is said to find.
    var verification = ExportCheck(passed: true)
    /// When set, an export writes some bytes and then waits, as a long copy
    /// would, until its task is cancelled. The partial file is left where it
    /// is: removing it is the pipeline's job.
    var holdsExportOpen = false
    /// When set, the export of the segment that starts at this time throws,
    /// after writing some bytes as a copy that broke part-way would.
    var failingSegmentStart: Double?
    /// How far ahead of its stated time a coarse sample really looks, as a
    /// frame found near a requested time may lie away from it. Dense samples
    /// are unaffected.
    var coarseLookOffset: Double = 0

    init(
        duration: Double,
        stretches: [Stretch] = [],
        denseStep: Double = 0.1,
        denseAlwaysBlank: Bool = false,
        hasAudio: Bool = false
    ) {
        self.duration = duration
        self.stretches = stretches
        self.denseStep = denseStep
        self.denseAlwaysBlank = denseAlwaysBlank
        self.hasAudio = hasAudio
    }

    private func stretch(at time: Double) -> Stretch? {
        let slack = 1e-9
        for stretch in stretches {
            if time >= stretch.start - slack && time < stretch.end - slack {
                return stretch
            }
        }
        return nil
    }

    func kind(at time: Double) -> FrameClass {
        return stretch(at: time)?.kind ?? .content
    }

    /// The level a reading at `time` would show: nil without an audio track,
    /// otherwise loud over picture and over any stretch marked loud.
    func audioLevel(at time: Double) -> Double? {
        guard hasAudio else { return nil }
        let loud = stretch(at: time)?.loud ?? true
        return loud ? 0.2 : 0.0
    }

    static func sample(at time: Double, kind: FrameClass, audioLevel: Double? = nil) -> FrameSample {
        switch kind {
        case .content:
            return FrameSample(
                time: time, meanLuma: 0.40, stdDevLuma: 0.15, temporalDelta: 0.05, audioLevel: audioLevel
            )
        case .black:
            return FrameSample(
                time: time, meanLuma: 0.03, stdDevLuma: 0.01, temporalDelta: 0.005, audioLevel: audioLevel
            )
        case .noise:
            return FrameSample(
                time: time, meanLuma: 0.50, stdDevLuma: 0.35, temporalDelta: 0.40, audioLevel: audioLevel
            )
        case .flatColor:
            return FrameSample(
                time: time,
                meanLuma: 0.11,
                stdDevLuma: 0.01,
                temporalDelta: 0.005,
                blueChroma: 0.8,
                audioLevel: audioLevel
            )
        }
    }

    var info: MediaInfo {
        MediaInfo(
            duration: duration,
            videoCodec: "avc1",
            width: 640,
            height: 480,
            nominalFrameRate: 30,
            hasAudio: hasAudio,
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
            let looked = time + coarseLookOffset
            samples.append(
                FakeMediaBackend.sample(at: time, kind: kind(at: looked), audioLevel: audioLevel(at: looked))
            )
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

    func keyframeTimes(url: URL) async throws -> [Double] { keyframes }

    func prepareExport(url: URL, info: MediaInfo, fileExtension: String) async throws {
        if refusesPassthrough {
            throw VHSError.unsupportedForPassthrough(info.videoCodec)
        }
    }

    func exportSegment(url: URL, start: Double, end: Double, to output: URL) async throws {
        FileManager.default.createFile(atPath: output.path, contents: Data("segment".utf8))
        if let failing = failingSegmentStart, abs(failing - start) < 1e-9 {
            throw VHSError.exportFailed("scripted failure")
        }
        if holdsExportOpen {
            try await Task.sleep(nanoseconds: 60_000_000_000)
        }
    }

    func verifyExport(
        of output: URL,
        source: MediaInfo,
        start: Double,
        end: Double,
        storedStart: Double
    ) async -> ExportCheck {
        verification
    }
}
