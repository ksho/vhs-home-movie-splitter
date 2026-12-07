import AVFoundation
import CoreGraphics
import Foundation

/// Reads video through AVFoundation and VideoToolbox only.
///
/// No third-party media code, deliberately: FFmpeg is GPL/LGPL, and both are
/// treated as incompatible with the Mac App Store. Apple's decoders also carry
/// Apple's codec licensing, which keeps H.264 patent exposure off this
/// project entirely.
public struct AVFoundationBackend: MediaBackend {

    public let name = "AVFoundation"

    public init() {}

    // MARK: - Probing

    public func canOpen(_ url: URL) async -> Bool {
        let asset = AVURLAsset(url: url)
        guard let readable = try? await asset.load(.isReadable), readable else { return false }
        let tracks = try? await asset.loadTracks(withMediaType: .video)
        return !(tracks?.isEmpty ?? true)
    }

    public func probe(_ url: URL) async throws -> MediaInfo {
        let asset = AVURLAsset(url: url)

        let tracks: [AVAssetTrack]
        do {
            tracks = try await asset.loadTracks(withMediaType: .video)
        } catch {
            throw VHSError.unreadableAsset(url, error.localizedDescription)
        }
        guard let track = tracks.first else { throw VHSError.noVideoTrack(url) }

        let duration = try await asset.load(.duration)
        let size = try await track.load(.naturalSize)
        let frameRate = try await track.load(.nominalFrameRate)
        let formats = try await track.load(.formatDescriptions)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)

        let codec = formats.first.map { fourCCString(CMFormatDescriptionGetMediaSubType($0)) } ?? "????"

        return MediaInfo(
            duration: duration.seconds,
            videoCodec: codec,
            width: Int(abs(size.width)),
            height: Int(abs(size.height)),
            nominalFrameRate: Double(frameRate),
            hasAudio: !audioTracks.isEmpty,
            passthroughFileExtension: Self.passthroughExtension(for: codec),
            creationDate: try? await Self.creationDate(of: asset, url: url)
        )
    }

    /// A container that can legally hold this codec without transcoding.
    ///
    /// `.mp4` only accepts a short list; `.mov` accepts essentially anything
    /// AVFoundation can read, so it is the fallback rather than a failure.
    static func passthroughExtension(for codec: String) -> String {
        switch codec.lowercased() {
        case "avc1", "h264", "hvc1", "hev1", "mp4v", "mp4a":
            return "mp4"
        default:
            return "mov"
        }
    }

    private static func creationDate(of asset: AVURLAsset, url: URL) async throws -> Date? {
        if let item = try? await asset.load(.creationDate),
           let date = try? await item.load(.dateValue) {
            return date
        }
        // Falls back to the file itself. This is the date of the transfer, not
        // of the recording, which is why anything derived from it gets marked.
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
        return values?.creationDate ?? values?.contentModificationDate
    }

    // MARK: - Analysis pass

    public func sampleFrames(
        url: URL,
        info: MediaInfo,
        settings: SamplingSettings,
        progress: @Sendable @escaping (Double) -> Void
    ) async throws -> [FrameSample] {
        let interval = 1.0 / max(0.1, settings.samplesPerSecond)
        let totalSamples = max(1, Int(info.duration / interval))
        let chunkCount = settings.resolvedChunkCount(duration: info.duration)
        let perChunk = max(1, Int((Double(totalSamples) / Double(chunkCount)).rounded(.up)))

        let counter = ProgressCounter(total: totalSamples, report: progress)

        var chunks: [(range: Range<Int>, needsLeadIn: Bool)] = []
        var start = 0
        while start < totalSamples {
            let end = min(start + perChunk, totalSamples)
            chunks.append((start..<end, start > 0))
            start = end
        }

        // Each chunk gets its own reader and runs independently. This is where
        // the wall-clock win lives — the rest of the pipeline is cheap by
        // comparison.
        let collected = try await withThrowingTaskGroup(of: [FrameSample].self) { group in
            for chunk in chunks {
                group.addTask {
                    // A chunk cannot compute the first sample's temporal delta
                    // without the frame before it, so every chunk but the first
                    // decodes one extra frame and discards it afterwards.
                    let firstIndex = chunk.needsLeadIn ? chunk.range.lowerBound - 1 : chunk.range.lowerBound
                    let times = (firstIndex..<chunk.range.upperBound).map { Double($0) * interval }

                    let samples = try await Self.sampleChunk(
                        url: url,
                        times: times,
                        settings: settings,
                        onSample: { await counter.increment() }
                    )
                    return chunk.needsLeadIn ? Array(samples.dropFirst()) : samples
                }
            }

            var all: [FrameSample] = []
            for try await chunkSamples in group {
                all.append(contentsOf: chunkSamples)
            }
            return all
        }

        var sorted = collected.sorted { $0.time < $1.time }
        Self.backfillFirstDelta(&sorted)
        return sorted
    }

    /// The first frame has nothing before it to differ from, so its delta is
    /// zero — which would make snow at the very start read as picture. It
    /// borrows its neighbour's instead.
    static func backfillFirstDelta(_ samples: inout [FrameSample]) {
        guard samples.count > 1 else { return }
        samples[0].temporalDelta = samples[1].temporalDelta
    }

    // MARK: - Dense pass

    public func denseSamples(
        url: URL,
        start: Double,
        end: Double,
        settings: SamplingSettings
    ) async throws -> [FrameSample] {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw VHSError.noVideoTrack(url)
        }
        let duration = try await asset.load(.duration).seconds
        let from = max(0, start)
        let to = min(duration, end)
        guard to > from else { return [] }

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String:
                    kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            ]
        )
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw VHSError.unreadableAsset(url, "Cannot decode the video track frame by frame.")
        }
        reader.add(output)
        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: from, preferredTimescale: 600),
            end: CMTime(seconds: to, preferredTimescale: 600)
        )
        guard reader.startReading() else {
            throw VHSError.unreadableAsset(url, reader.error?.localizedDescription ?? "Reader failed to start.")
        }

        var frames: [(time: Double, luma: [UInt8])] = []
        while let buffer = output.copyNextSampleBuffer() {
            guard let pixels = CMSampleBufferGetImageBuffer(buffer),
                  let luma = lumaBytes(
                      from: pixels,
                      width: settings.analysisWidth,
                      height: settings.analysisHeight
                  )
            else { continue }
            frames.append((CMSampleBufferGetPresentationTimeStamp(buffer).seconds, luma))
        }
        frames.sort { $0.time < $1.time }

        var samples: [FrameSample] = []
        samples.reserveCapacity(frames.count)
        for (index, frame) in frames.enumerated() {
            let stats = lumaStatistics(frame.luma)
            let delta = index > 0 ? meanAbsoluteDifference(frames[index - 1].luma, frame.luma) : 0
            samples.append(
                FrameSample(time: frame.time, meanLuma: stats.mean, stdDevLuma: stats.stdDev, temporalDelta: delta)
            )
        }
        Self.backfillFirstDelta(&samples)
        return samples
    }

    private static func sampleChunk(
        url: URL,
        times: [Double],
        settings: SamplingSettings,
        onSample: @Sendable @escaping () async -> Void
    ) async throws -> [FrameSample] {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = false
        generator.maximumSize = CGSize(
            width: settings.analysisWidth * 2,
            height: settings.analysisHeight * 2
        )
        // Half a sample interval of slack lets the generator return the
        // nearest keyframe instead of decoding forward to an exact frame.
        // On typical VHS captures that keeps this pass close to I-frame-only,
        // which is where the speed comes from — and since export snaps to
        // keyframes anyway, nothing downstream can use finer precision.
        let tolerance = CMTime(seconds: 0.5 / max(0.1, settings.samplesPerSecond), preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance

        var samples: [FrameSample] = []
        samples.reserveCapacity(times.count)
        var previous: [UInt8]?

        for time in times {
            let cmTime = CMTime(seconds: time, preferredTimescale: 600)
            guard let generated = try? await generator.image(at: cmTime) else {
                // Unreadable spots happen on damaged captures. Skipping keeps
                // the pass going; the gap in samples is harmless.
                await onSample()
                continue
            }
            guard let luma = grayscaleBytes(
                from: generated.image,
                width: settings.analysisWidth,
                height: settings.analysisHeight
            ) else {
                await onSample()
                continue
            }

            let stats = lumaStatistics(luma)
            let delta = previous.map { meanAbsoluteDifference($0, luma) } ?? 0
            samples.append(
                FrameSample(
                    time: time,
                    meanLuma: stats.mean,
                    stdDevLuma: stats.stdDev,
                    temporalDelta: delta
                )
            )
            previous = luma
            await onSample()
        }

        return samples
    }

    // MARK: - OCR frames

    public func ocrFrames(
        url: URL,
        at times: [Double],
        bottomStripFraction: Double
    ) async throws -> [OCRFrame] {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        // Full resolution: the stamp is small, thin, and already marginal.
        // Any downscaling here costs recognitions.
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero

        var frames: [OCRFrame] = []
        for time in times {
            let cmTime = CMTime(seconds: time, preferredTimescale: 600)
            guard let generated = try? await generator.image(at: cmTime) else { continue }
            let image = generated.image
            let cropped = cropBottomStrip(image, fraction: bottomStripFraction) ?? image
            frames.append(OCRFrame(time: time, image: cropped))
        }
        return frames
    }

    /// Keeps the bottom band at full width.
    ///
    /// Camcorders put the stamp bottom-left or bottom-right depending on make,
    /// and the samples in hand sit hard against the left edge — so a strip is
    /// safer than guessing a corner box, and costs almost nothing.
    func cropBottomStrip(_ image: CGImage, fraction: Double) -> CGImage? {
        let clamped = min(max(fraction, 0.05), 1.0)
        let height = Int(Double(image.height) * clamped)
        guard height > 8 else { return nil }
        // CGImage cropping uses a top-left origin.
        let rect = CGRect(
            x: 0,
            y: image.height - height,
            width: image.width,
            height: height
        )
        return image.cropping(to: rect)
    }

    // MARK: - Export

    public func exportSegment(
        url: URL,
        start: Double,
        end: Double,
        to output: URL
    ) async throws {
        let asset = AVURLAsset(url: url)
        guard let session = AVAssetExportSession(
            asset: asset,
            presetName: AVAssetExportPresetPassthrough
        ) else {
            throw VHSError.exportFailed("Could not create a passthrough export session.")
        }

        let fileType: AVFileType = output.pathExtension.lowercased() == "mp4" ? .mp4 : .mov

        // Never overwrite. The caller picks a free name; if one is taken
        // anyway, failing is better than destroying someone's file.
        if FileManager.default.fileExists(atPath: output.path) {
            throw VHSError.exportFailed("\(output.lastPathComponent) already exists.")
        }

        session.outputURL = output
        session.outputFileType = fileType
        // Passthrough snaps these to the nearest sync samples, which is the
        // finest granularity available without re-encoding — and the reason
        // the analysis pass does not bother sampling more finely than this.
        session.timeRange = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 600),
            end: CMTime(seconds: end, preferredTimescale: 600)
        )

        await withCheckedContinuation { continuation in
            session.exportAsynchronously {
                continuation.resume()
            }
        }

        switch session.status {
        case .completed:
            return
        case .cancelled:
            throw VHSError.exportFailed("Export was cancelled.")
        default:
            throw VHSError.exportFailed(
                session.error?.localizedDescription ?? "Unknown export failure."
            )
        }
    }
}

// MARK: - Pixel maths

/// Redraws a frame as 8-bit grey at the analysis size. Scaling and colour
/// conversion both happen inside Core Graphics, so this stays cheap.
func grayscaleBytes(from image: CGImage, width: Int, height: Int) -> [UInt8]? {
    let count = width * height
    guard count > 0 else { return nil }

    let buffer = UnsafeMutableRawPointer.allocate(byteCount: count, alignment: 8)
    defer { buffer.deallocate() }
    _ = buffer.initializeMemory(as: UInt8.self, repeating: 0, count: count)

    guard let context = CGContext(
        data: buffer,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width,
        space: CGColorSpaceCreateDeviceGray(),
        bitmapInfo: CGImageAlphaInfo.none.rawValue
    ) else { return nil }

    context.interpolationQuality = .low
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

    let typed = buffer.bindMemory(to: UInt8.self, capacity: count)
    return Array(UnsafeBufferPointer(start: typed, count: count))
}

/// Reduces a decoded frame's luma plane to the analysis size, averaging a
/// 3x3 grid of points per cell so the result behaves like the scaled-down
/// frames the coarse pass works from.
func lumaBytes(from pixelBuffer: CVPixelBuffer, width: Int, height: Int) -> [UInt8]? {
    CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

    guard let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return nil }
    let sourceWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
    let sourceHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
    let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
    guard sourceWidth > 0, sourceHeight > 0, width > 0, height > 0 else { return nil }

    let pixels = base.assumingMemoryBound(to: UInt8.self)
    var result = [UInt8](repeating: 0, count: width * height)
    for y in 0..<height {
        for x in 0..<width {
            var total = 0
            for subY in 0..<3 {
                let sourceY = min(sourceHeight - 1, ((y * 3 + subY) * sourceHeight) / (height * 3))
                for subX in 0..<3 {
                    let sourceX = min(sourceWidth - 1, ((x * 3 + subX) * sourceWidth) / (width * 3))
                    total += Int(pixels[sourceY * rowBytes + sourceX])
                }
            }
            result[y * width + x] = UInt8(total / 9)
        }
    }
    return result
}

func lumaStatistics(_ bytes: [UInt8]) -> (mean: Double, stdDev: Double) {
    guard !bytes.isEmpty else { return (0, 0) }
    var sum = 0.0
    var sumOfSquares = 0.0
    for byte in bytes {
        let value = Double(byte) / 255.0
        sum += value
        sumOfSquares += value * value
    }
    let count = Double(bytes.count)
    let mean = sum / count
    let variance = max(0, sumOfSquares / count - mean * mean)
    return (mean, variance.squareRoot())
}

func meanAbsoluteDifference(_ lhs: [UInt8], _ rhs: [UInt8]) -> Double {
    guard lhs.count == rhs.count, !lhs.isEmpty else { return 0 }
    var total = 0
    for index in lhs.indices {
        total += abs(Int(lhs[index]) - Int(rhs[index]))
    }
    return Double(total) / (Double(lhs.count) * 255.0)
}

func fourCCString(_ code: FourCharCode) -> String {
    let bytes = [
        UInt8((code >> 24) & 0xFF),
        UInt8((code >> 16) & 0xFF),
        UInt8((code >> 8) & 0xFF),
        UInt8(code & 0xFF),
    ]
    return String(bytes: bytes, encoding: .macOSRoman) ?? "????"
}

/// Progress across concurrent chunks.
actor ProgressCounter {
    private let total: Int
    private let report: @Sendable (Double) -> Void
    private var done = 0

    init(total: Int, report: @escaping @Sendable (Double) -> Void) {
        self.total = max(1, total)
        self.report = report
    }

    func increment() {
        done += 1
        report(min(1.0, Double(done) / Double(total)))
    }
}

// MARK: - Keyframes

extension AVFoundationBackend {
    /// Presentation times, in seconds and ascending, of the video track's
    /// sync samples (keyframes), read from the compressed stream without
    /// decoding.
    public func keyframeTimes(_ url: URL) async throws -> [Double] {
        return try await CutExperiment().keyframeTimes(of: url)
    }
}
