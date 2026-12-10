import AudioToolbox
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
        var audioCodec: String?
        if let audioTrack = audioTracks.first {
            let audioFormats = try await audioTrack.load(.formatDescriptions)
            if let first = audioFormats.first {
                audioCodec = fourCCString(CMFormatDescriptionGetMediaSubType(first))
            }
        }

        return MediaInfo(
            duration: duration.seconds,
            videoCodec: codec,
            width: Int(abs(size.width)),
            height: Int(abs(size.height)),
            nominalFrameRate: Double(frameRate),
            hasAudio: !audioTracks.isEmpty,
            passthroughFileExtension: Self.passthroughExtension(for: codec, audioCodec: audioCodec),
            creationDate: try? await Self.creationDate(of: asset, url: url),
            audioCodec: audioCodec
        )
    }

    /// A container that can legally hold this video and this audio without
    /// transcoding.
    ///
    /// `.mp4` only accepts short lists of each; `.mov` accepts essentially
    /// anything AVFoundation can read, so it is the fallback rather than a
    /// failure. A source with no audio is judged on its video alone.
    static func passthroughExtension(for codec: String, audioCodec: String? = nil) -> String {
        switch codec.lowercased() {
        case "avc1", "h264", "hvc1", "hev1", "mp4v", "mp4a":
            break
        default:
            return "mov"
        }
        guard let audioCodec else { return "mp4" }
        let audio = audioCodec.trimmingCharacters(in: .whitespaces).lowercased()
        switch audio {
        case "aac", "mp4a", ".mp3", "ac-3", "ec-3", "alac":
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
        // Samples sit at index * interval, from 0 up to the last one that is
        // still a decodable frame: a time within one frame of the end may fall
        // past the final frame, so none is requested there.
        let frameLength = info.nominalFrameRate > 1 ? 1.0 / info.nominalFrameRate : 1.0 / 25.0
        let lastRequestable = max(0, info.duration - frameLength)
        let totalSamples = max(1, Int(lastRequestable / interval) + 1)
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

        // The audio is a separate track and does not depend on the picture, so
        // its pass runs beside the video chunks.
        async let audioWindowLevels: [Double?] = info.hasAudio
            ? Self.audioLevels(url: url, interval: interval, windowCount: totalSamples)
            : []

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

        // Read on its own reader, beside the picture. Without a reading, a
        // sample's level stays nil.
        if info.hasAudio, !sorted.isEmpty {
            let levels = await audioWindowLevels
            for index in sorted.indices {
                let window = Int((sorted[index].time / interval).rounded())
                if window >= 0, window < levels.count {
                    sorted[index].audioLevel = levels[window]
                }
            }
        }
        return sorted
    }

    // MARK: - Audio

    /// Sample rate the audio is decoded at. Speech and room noise are all
    /// this needs, and a low rate keeps the pass cheap.
    private static let audioAnalysisRate = 8000.0

    /// The loudness of each sampling window: the root-mean-square of the
    /// decoded audio, normalised 0...1. Window `i` is centred on the time of
    /// sample `i`, `i * interval`. A window with no audio in it, or every
    /// window if the audio cannot be read, is nil.
    static func audioLevels(url: URL, interval: Double, windowCount: Int) async -> [Double?] {
        let unknown = [Double?](repeating: nil, count: windowCount)
        guard windowCount > 0, interval > 0 else { return unknown }

        let asset = AVURLAsset(url: url)
        let loaded = try? await asset.loadTracks(withMediaType: .audio)
        guard let track = loaded?.first else { return unknown }

        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: audioAnalysisRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        guard let reader = try? AVAssetReader(asset: asset) else { return unknown }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        guard reader.canAdd(output) else { return unknown }
        reader.add(output)
        guard reader.startReading() else { return unknown }

        var sums = [Double](repeating: 0, count: windowCount)
        var counts = [Int](repeating: 0, count: windowCount)
        let floatSize = MemoryLayout<Float>.size

        while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let floatCount = CMBlockBufferGetDataLength(block) / floatSize
            guard floatCount > 0 else { continue }

            var values = [Float](repeating: 0, count: floatCount)
            let status = values.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> OSStatus in
                guard let address = raw.baseAddress else { return -1 }
                return CMBlockBufferCopyDataBytes(
                    block,
                    atOffset: 0,
                    dataLength: floatCount * floatSize,
                    destination: address
                )
            }
            guard status == kCMBlockBufferNoErr else { continue }

            let start = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
            for index in 0..<floatCount {
                let time = start + Double(index) / audioAnalysisRate
                let window = Int((time / interval).rounded())
                guard window >= 0, window < windowCount else { continue }
                let value = Double(values[index])
                sums[window] += value * value
                counts[window] += 1
            }
        }

        // A reader that failed part-way gives readings that stop short;
        // silence must never be inferred from them.
        guard reader.status != .failed else { return unknown }

        var levels = [Double?](repeating: nil, count: windowCount)
        for window in 0..<windowCount where counts[window] > 0 {
            levels[window] = (sums[window] / Double(counts[window])).squareRoot()
        }
        return levels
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
                    kCVPixelFormatType_32BGRA,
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

        // Each frame goes through the same reduction and statistics as the
        // coarse pass, so a class means the same thing from either.
        var frames: [(time: Double, statistics: FrameStatistics)] = []
        while let buffer = output.copyNextSampleBuffer() {
            guard let pixels = CMSampleBufferGetImageBuffer(buffer),
                  let reduced = reducedPixels(
                      from: pixels,
                      width: settings.analysisWidth,
                      height: settings.analysisHeight
                  )
            else { continue }
            frames.append((CMSampleBufferGetPresentationTimeStamp(buffer).seconds, frameStatistics(of: reduced)))
        }
        frames.sort { $0.time < $1.time }

        var samples: [FrameSample] = []
        samples.reserveCapacity(frames.count)
        var previous: [UInt8]?
        for frame in frames {
            samples.append(makeSample(time: frame.time, statistics: frame.statistics, previousLuma: previous))
            previous = frame.statistics.luma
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
        // which is where the speed comes from. Gap edges found here are only
        // approximate; the dense pass sharpens each one to the frame later.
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
            guard let reduced = reducedPixels(
                from: generated.image,
                width: settings.analysisWidth,
                height: settings.analysisHeight
            ) else {
                await onSample()
                continue
            }

            let statistics = frameStatistics(of: reduced)
            samples.append(makeSample(time: time, statistics: statistics, previousLuma: previous))
            previous = statistics.luma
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

    public func prepareExport(url: URL, info: MediaInfo, fileExtension: String) async throws {
        let wanted = Self.fileType(forExtension: fileExtension)
        var summary = info.videoCodec
        if let audioCodec = info.audioCodec {
            summary += " video with \(audioCodec) audio"
        }

        let asset = AVURLAsset(url: url)
        guard let session = AVAssetExportSession(
            asset: asset,
            presetName: AVAssetExportPresetPassthrough
        ) else {
            throw VHSError.unsupportedForPassthrough(summary)
        }
        // An empty answer means the session could not say, not that nothing
        // fits; only a list that leaves the container out is a refusal.
        let supported = session.supportedFileTypes
        if !supported.isEmpty && !supported.contains(wanted) {
            throw VHSError.unsupportedForPassthrough(summary)
        }
    }

    static func fileType(forExtension fileExtension: String) -> AVFileType {
        return fileExtension.lowercased() == "mp4" ? .mp4 : .mov
    }

    public func keyframeTimes(url: URL) async throws -> [Double] {
        return try await CutExperiment().keyframeTimes(of: url)
    }

    public func exportSegment(
        url: URL,
        start: Double,
        end: Double,
        to output: URL
    ) async throws {
        try Task.checkCancellation()

        let asset = AVURLAsset(url: url)
        guard let session = AVAssetExportSession(
            asset: asset,
            presetName: AVAssetExportPresetPassthrough
        ) else {
            throw VHSError.exportFailed("Could not create a passthrough export session.")
        }

        // Never overwrite. The caller picks a free name; if one is taken
        // anyway, failing is better than destroying someone's file.
        if FileManager.default.fileExists(atPath: output.path) {
            throw VHSError.exportFailed("\(output.lastPathComponent) already exists.")
        }

        session.outputURL = output
        session.outputFileType = Self.fileType(forExtension: output.pathExtension)
        // The range is the cut as wanted. A start between keyframes makes the
        // session store the footage from the keyframe before it and hide the
        // lead-in with an edit list, so a player shows exactly the range and
        // nothing is dropped (see docs/export-accuracy.md). The fine time
        // scale matches what was measured there.
        session.timeRange = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 6000),
            end: CMTime(seconds: end, preferredTimescale: 6000)
        )

        let box = ExportSessionBox(session)
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                box.session.exportAsynchronously {
                    continuation.resume()
                }
            }
        } onCancel: {
            box.session.cancelExport()
        }

        if session.status == .completed && !Task.isCancelled {
            return
        }
        try? FileManager.default.removeItem(at: output)
        if Task.isCancelled || session.status == .cancelled {
            throw CancellationError()
        }
        throw VHSError.exportFailed(
            session.error?.localizedDescription ?? "Unknown export failure."
        )
    }

    public func verifyExport(
        of output: URL,
        source: MediaInfo,
        start: Double,
        end: Double,
        storedStart: Double
    ) async -> ExportCheck {
        let asset = AVURLAsset(url: output)
        var hasVideo = false
        var videoReadable = false
        var hasAudio = false
        var duration = 0.0
        var videoStart = 0.0

        do {
            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            let audioTracks = try await asset.loadTracks(withMediaType: .audio)
            hasVideo = !videoTracks.isEmpty
            hasAudio = !audioTracks.isEmpty
            duration = try await asset.load(.duration).seconds
            if let track = videoTracks.first {
                videoReadable = Self.firstSampleIsReadable(asset: asset, track: track)
                let edits = try await track.load(.segments)
                if let first = edits.first {
                    let mapping = first.timeMapping
                    if first.isEmpty {
                        videoStart = mapping.target.start.seconds + mapping.target.duration.seconds
                    } else {
                        videoStart = mapping.target.start.seconds
                    }
                }
            }
        } catch {
            return ExportCheck(
                passed: false,
                detail: "the file could not be reopened: \(error.localizedDescription)"
            )
        }

        var frameDuration = 1.0 / 25.0
        if source.nominalFrameRate > 1 {
            frameDuration = 1.0 / source.nominalFrameRate
        }
        return ExportCheck.evaluate(
            hasVideo: hasVideo,
            videoReadable: videoReadable,
            hasAudio: hasAudio,
            sourceHasAudio: source.hasAudio,
            duration: duration,
            videoStart: videoStart,
            shownDuration: end - start,
            storedDuration: end - storedStart,
            frameDuration: frameDuration
        )
    }

    // A blocking read, so it lives in a synchronous function.
    private static func firstSampleIsReadable(asset: AVAsset, track: AVAssetTrack) -> Bool {
        guard let reader = try? AVAssetReader(asset: asset) else { return false }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        guard reader.canAdd(output) else { return false }
        reader.add(output)
        guard reader.startReading() else { return false }
        let found = output.copyNextSampleBuffer() != nil
        reader.cancelReading()
        return found
    }
}

/// Lets the cancellation handler, which may run on any thread, reach the
/// session it must stop.
private final class ExportSessionBox: @unchecked Sendable {
    let session: AVAssetExportSession

    init(_ session: AVAssetExportSession) {
        self.session = session
    }
}

// MARK: - Pixel maths

/// What the detector knows about one frame, before it becomes a sample.
struct FrameStatistics {
    var meanLuma: Double
    var stdDevLuma: Double
    var blueChroma: Double
    /// The reduced frame's luma, kept so the next frame can be compared to it.
    var luma: [UInt8]
}

private func makeRGBXContext(width: Int, height: Int) -> CGContext? {
    guard width > 0, height > 0 else { return nil }
    return CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )
}

/// Redraws a frame in colour at the analysis size, four bytes a pixel (red,
/// green, blue, unused). Every frame the detector looks at, from either pass,
/// is reduced here and nowhere else.
///
/// A frame much larger than the target is first brought to twice its size
/// with smoothing, so reducing a full-size frame averages the picture the
/// way the coarse pass's already-scaled frames do, instead of skipping pixels.
func reducedPixels(from image: CGImage, width: Int, height: Int) -> [UInt8]? {
    var source = image
    let middleWidth = width * 2
    let middleHeight = height * 2
    if image.width > middleWidth || image.height > middleHeight,
       let middle = makeRGBXContext(width: middleWidth, height: middleHeight) {
        middle.interpolationQuality = .high
        middle.draw(image, in: CGRect(x: 0, y: 0, width: middleWidth, height: middleHeight))
        if let smaller = middle.makeImage() {
            source = smaller
        }
    }

    guard let context = makeRGBXContext(width: width, height: height) else { return nil }
    context.interpolationQuality = .high
    context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
    guard let data = context.data else { return nil }

    let count = width * height * 4
    let typed = data.bindMemory(to: UInt8.self, capacity: count)
    return Array(UnsafeBufferPointer(start: typed, count: count))
}

/// The same reduction for a decoded frame in 32-bit BGRA.
func reducedPixels(from pixelBuffer: CVPixelBuffer, width: Int, height: Int) -> [UInt8]? {
    CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

    guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA,
          let base = CVPixelBufferGetBaseAddress(pixelBuffer)
    else { return nil }
    let sourceWidth = CVPixelBufferGetWidth(pixelBuffer)
    let sourceHeight = CVPixelBufferGetHeight(pixelBuffer)
    guard sourceWidth > 0, sourceHeight > 0 else { return nil }

    // Made and used while the buffer is locked: the image may share its memory.
    let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    guard let context = CGContext(
        data: base,
        width: sourceWidth,
        height: sourceHeight,
        bitsPerComponent: 8,
        bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: bitmapInfo
    ), let image = context.makeImage() else { return nil }
    return reducedPixels(from: image, width: width, height: height)
}

/// Brightness, texture and blueness of a reduced frame, from the colour
/// picture, plus its grey version for comparing against the next frame.
func frameStatistics(of pixels: [UInt8]) -> FrameStatistics {
    let count = pixels.count / 4
    guard count > 0 else {
        return FrameStatistics(meanLuma: 0, stdDevLuma: 0, blueChroma: 0, luma: [])
    }

    var luma = [UInt8](repeating: 0, count: count)
    var blueMinusLuma = 0.0
    for index in 0..<count {
        let red = Double(pixels[index * 4])
        let green = Double(pixels[index * 4 + 1])
        let blue = Double(pixels[index * 4 + 2])
        let grey = 0.299 * red + 0.587 * green + 0.114 * blue
        luma[index] = UInt8(min(255.0, max(0.0, grey.rounded())))
        blueMinusLuma += blue - grey
    }

    let spread = lumaStatistics(luma)
    return FrameStatistics(
        meanLuma: spread.mean,
        stdDevLuma: spread.stdDev,
        blueChroma: blueMinusLuma / (Double(count) * 255.0),
        luma: luma
    )
}

/// The one definition of a sample's numbers, shared by both passes. The
/// change from the previous frame is the mean absolute luma difference; the
/// first frame of a window has nothing before it and reads zero.
func makeSample(time: Double, statistics: FrameStatistics, previousLuma: [UInt8]?) -> FrameSample {
    var delta = 0.0
    if let previousLuma {
        delta = meanAbsoluteDifference(previousLuma, statistics.luma)
    }
    return FrameSample(
        time: time,
        meanLuma: statistics.meanLuma,
        stdDevLuma: statistics.stdDevLuma,
        temporalDelta: delta,
        blueChroma: statistics.blueChroma
    )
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
        return try await keyframeTimes(url: url)
    }
}
