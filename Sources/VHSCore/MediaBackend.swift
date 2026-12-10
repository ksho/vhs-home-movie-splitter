import CoreGraphics
import Foundation

public struct SamplingSettings: Codable, Equatable, Sendable {
    /// Frames analysed per second of footage. Two is plenty to find a gap of
    /// a second and a half, and cheap enough that the whole pass stays close
    /// to keyframe-only decoding.
    public var samplesPerSecond: Double
    /// Frames are reduced to this before any statistics are taken. Gap
    /// detection needs brightness and texture, not detail.
    public var analysisWidth: Int
    public var analysisHeight: Int
    /// Concurrent readers. Zero means "decide from the hardware".
    public var chunkCount: Int

    public static let `default` = SamplingSettings(
        samplesPerSecond: 2.0,
        analysisWidth: 64,
        analysisHeight: 48,
        chunkCount: 0
    )

    public init(samplesPerSecond: Double, analysisWidth: Int, analysisHeight: Int, chunkCount: Int) {
        self.samplesPerSecond = samplesPerSecond
        self.analysisWidth = analysisWidth
        self.analysisHeight = analysisHeight
        self.chunkCount = chunkCount
    }

    /// Concurrency, resolved against the machine actually running this.
    ///
    /// Capped well below the core count on purpose: these workers all queue
    /// against the same hardware decoder, so past a handful more threads buy
    /// contention rather than throughput.
    public func resolvedChunkCount(duration: Double) -> Int {
        if chunkCount > 0 { return chunkCount }
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let byHardware = max(1, min(8, cores - 2))
        // No point splitting a short tape into eight pieces.
        let byLength = max(1, Int(duration / 120.0))
        return min(byHardware, byLength)
    }
}

public struct OCRFrame: @unchecked Sendable {
    public var time: Double
    public var image: CGImage

    public init(time: Double, image: CGImage) {
        self.time = time
        self.image = image
    }
}

/// The seam between everything above and whatever actually reads video.
///
/// It exists because container support is the one thing that might change:
/// today this is AVFoundation only, which is what the Mac App Store allows.
/// If DV-in-AVI or MPEG-2 program streams need supporting later, they arrive
/// as another conformer here — demuxers feeding VideoToolbox — without
/// detection, OCR, naming, or UI knowing anything happened.
public protocol MediaBackend: Sendable {
    /// Human-readable, for diagnostics.
    var name: String { get }

    /// Whether this backend can read the file at all. Cheap; no decoding.
    func canOpen(_ url: URL) async -> Bool

    func probe(_ url: URL) async throws -> MediaInfo

    /// The expensive pass. Walks the whole tape producing one `FrameSample`
    /// per sampled instant.
    func sampleFrames(
        url: URL,
        info: MediaInfo,
        settings: SamplingSettings,
        progress: @Sendable @escaping (Double) -> Void
    ) async throws -> [FrameSample]

    /// Every frame between `start` and `end`, for pinning a gap's edge to the
    /// exact frame once the coarse pass has found roughly where it is.
    func denseSamples(
        url: URL,
        start: Double,
        end: Double,
        settings: SamplingSettings
    ) async throws -> [FrameSample]

    /// Full-resolution frames cropped to the region where a camcorder stamps
    /// its timestamp, ready for text recognition.
    func ocrFrames(
        url: URL,
        at times: [Double],
        bottomStripFraction: Double
    ) async throws -> [OCRFrame]

    /// Presentation times, in seconds and ascending, of the video's
    /// keyframes, read from the stored stream without decoding it.
    func keyframeTimes(url: URL) async throws -> [Double]

    /// Throws `VHSError.unsupportedForPassthrough` when the source cannot be
    /// copied into a file with this extension without re-encoding. Called once,
    /// before any segment is written.
    func prepareExport(url: URL, info: MediaInfo, fileExtension: String) async throws

    /// Copies a time range into its own file without re-encoding.
    ///
    /// Cancelling the calling task stops the copy and leaves no file at
    /// `output`.
    func exportSegment(
        url: URL,
        start: Double,
        end: Double,
        to output: URL
    ) async throws

    /// Reopens an exported file and checks it: video present and readable,
    /// audio present when the source has it, and a start and length that fit
    /// the cut. `storedStart` is where the file's stored footage begins, at or
    /// before `start`; the stretch between them is hidden by the file, not
    /// removed from it.
    func verifyExport(
        of output: URL,
        source: MediaInfo,
        start: Double,
        end: Double,
        storedStart: Double
    ) async -> ExportCheck
}
