import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

/// Builds short clips that look, to the detector, like stretches of a tape.
///
/// A clip is written from a script of stretches (picture, black, snow, blue),
/// each with or without a tone on the audio track. Nothing is committed to the
/// repository: the footage is generated per test and deleted afterwards. The
/// script is also the ground truth, so a test compares what the backend found
/// against what was written, never against the backend's own output.
///
/// Encoding is H.264 through AVAssetWriter, which falls back to software when
/// no hardware encoder exists. Callers should ask
/// `RunnerCapability.requireVideoEncoding()` first.
struct SyntheticTape {

    enum Kind: Equatable {
        /// Moving bars at mid brightness: busy enough to be neither black nor
        /// flat, and calm enough not to be mistaken for snow.
        case picture
        /// Video black, about 16 of 255.
        case black
        /// Independent random luma for every pixel of every frame.
        case snow
        /// Solid saturated blue.
        case blue
        /// Flat, bright and colourless: a white wall.
        case white
    }

    struct Stretch: Equatable {
        var kind: Kind
        var duration: Double
        var tone: Bool

        init(_ kind: Kind, seconds duration: Double, tone: Bool = false) {
            self.kind = kind
            self.duration = duration
            self.tone = tone
        }
    }

    enum Container {
        case mp4
        case mov

        var fileType: AVFileType {
            switch self {
            case .mp4: return .mp4
            case .mov: return .mov
            }
        }

        var fileExtension: String {
            switch self {
            case .mp4: return "mp4"
            case .mov: return "mov"
            }
        }
    }

    struct Options {
        var width = 320
        var height = 240
        var framesPerSecond = 30
        /// Distance between forced keyframes, in seconds.
        var keyframeInterval = 1.0
        /// Off by default so frames are stored in presentation order.
        var allowFrameReordering = false
        var includeAudio = true
        /// Uncompressed 16-bit audio instead of AAC. QuickTime movies only.
        var pcmAudio = false
        /// Writes each picture frame's number across its top edge as sixteen
        /// light or dark cells, so a decoded frame can be identified from its
        /// pixels alone, whatever happened to its timestamps.
        var stampFrameNumbers = false
        /// Side, in pixels, of the square cells snow is made of. At 1 snow is
        /// independent per pixel, whose spread is gone once the frame is
        /// reduced for analysis. Above 1 every cell is black or white, fresh
        /// every frame, and the spread survives the reduction.
        var snowCellSize = 1
        var container = Container.mp4

        init() {}
    }

    /// Where a stretch really starts and ends in the written clip.
    struct Truth: Equatable {
        var kind: Kind
        var start: Double
        var end: Double
        var tone: Bool
    }

    struct Output {
        var url: URL
        var duration: Double
        var stretches: [Truth]
    }

    enum Failure: Error, CustomStringConvertible {
        case writer(String)

        var description: String {
            switch self {
            case .writer(let detail): return "SyntheticTape: \(detail)"
            }
        }
    }

    static let audioSampleRate = 44_100
    /// 440 Hz at about -12 dBFS.
    private static let toneFrequency = 440.0
    private static let toneAmplitude = 0.251

    // MARK: - Writing

    static func write(_ script: [Stretch], options: Options = Options()) async throws -> Output {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vhs-synthetic-\(UUID().uuidString).\(options.container.fileExtension)")

        // Ground truth, and the kind of every frame.
        var truth: [Truth] = []
        var frameKinds: [Kind] = []
        var cursor = 0.0
        for stretch in script {
            let end = cursor + stretch.duration
            truth.append(Truth(kind: stretch.kind, start: cursor, end: end, tone: stretch.tone))
            let firstFrame = Int((cursor * Double(options.framesPerSecond)).rounded())
            let lastFrame = Int((end * Double(options.framesPerSecond)).rounded())
            frameKinds.append(contentsOf: Array(repeating: stretch.kind, count: max(0, lastFrame - firstFrame)))
            cursor = end
        }
        let totalDuration = cursor
        let totalFrames = frameKinds.count
        let totalAudioSamples = Int((totalDuration * Double(audioSampleRate)).rounded())
        let fps = Double(options.framesPerSecond)

        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: url, fileType: options.container.fileType)
        } catch {
            throw Failure.writer("could not create the writer: \(error)")
        }

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: options.width,
            AVVideoHeightKey: options.height,
            AVVideoCompressionPropertiesKey: [
                AVVideoMaxKeyFrameIntervalKey: max(1, Int((options.keyframeInterval * fps).rounded())),
                AVVideoAllowFrameReorderingKey: options.allowFrameReordering,
            ] as [String: Any],
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: options.width,
                kCVPixelBufferHeightKey as String: options.height,
            ]
        )
        guard writer.canAdd(videoInput) else { throw Failure.writer("the writer refused the video input") }
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput?
        var audioFormat: CMAudioFormatDescription?
        if options.includeAudio {
            var description = AudioStreamBasicDescription(
                mSampleRate: Double(audioSampleRate),
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 2,
                mFramesPerPacket: 1,
                mBytesPerFrame: 2,
                mChannelsPerFrame: 1,
                mBitsPerChannel: 16,
                mReserved: 0
            )
            var format: CMAudioFormatDescription?
            let status = CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &description,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &format
            )
            guard status == noErr, let format else {
                throw Failure.writer("could not describe the audio format (\(status))")
            }
            audioFormat = format

            var audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: audioSampleRate,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 64_000,
            ]
            if options.pcmAudio {
                audioSettings = [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: audioSampleRate,
                    AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false,
                ]
            }
            let input = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: audioSettings,
                sourceFormatHint: format
            )
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else { throw Failure.writer("the writer refused the AAC audio input") }
            writer.add(input)
            audioInput = input
        }

        guard writer.startWriting() else {
            throw Failure.writer("startWriting failed: \(String(describing: writer.error))")
        }
        writer.startSession(atSourceTime: .zero)

        var rng = SeededGenerator(seed: 0x5EED_CAFE_1992)
        let audioChunk = 4_410
        var frame = 0
        var audioPosition = 0

        // The stream that is further behind goes next when it can take data.
        // When it cannot, the other one is fed instead: the writer holds one
        // input back until the other catches up, so insisting on strict
        // turns stalls both. Each input is closed as soon as it is complete,
        // which releases the writer from waiting on it.
        var stalls = 0
        while true {
            let videoLeft = frame < totalFrames
            let audioLeft = audioInput != nil && audioPosition < totalAudioSamples
            if !videoLeft && !audioLeft { break }

            let videoTime = Double(frame) / fps
            let audioTime = Double(audioPosition) / Double(audioSampleRate)
            let videoReady = videoLeft && videoInput.isReadyForMoreMediaData
            let audioReady = audioLeft && (audioInput?.isReadyForMoreMediaData ?? false)

            let writeVideo: Bool
            if videoReady && audioReady {
                writeVideo = videoTime <= audioTime
            } else if videoReady {
                writeVideo = true
            } else if audioReady {
                writeVideo = false
            } else {
                if writer.status == .failed {
                    throw Failure.writer("the writer failed: \(String(describing: writer.error))")
                }
                try await Task.sleep(nanoseconds: 2_000_000)
                stalls += 1
                if stalls > 15_000 {
                    throw Failure.writer(
                        "no input became ready for more data (frame \(frame) of \(totalFrames), "
                            + "audio sample \(audioPosition) of \(totalAudioSamples))"
                    )
                }
                continue
            }
            stalls = 0

            if writeVideo {
                guard let pool = adaptor.pixelBufferPool else { throw Failure.writer("no pixel buffer pool") }
                var created: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &created)
                guard let buffer = created else { throw Failure.writer("could not create a pixel buffer") }
                fill(
                    buffer,
                    kind: frameKinds[frame],
                    frame: frame,
                    stamp: options.stampFrameNumbers,
                    snowCell: options.snowCellSize,
                    generator: &rng
                )
                let time = CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(options.framesPerSecond))
                guard adaptor.append(buffer, withPresentationTime: time) else {
                    throw Failure.writer("appending frame \(frame) failed: \(String(describing: writer.error))")
                }
                frame += 1
                if frame == totalFrames { videoInput.markAsFinished() }
            } else if let audioInput, let audioFormat {
                let count = min(audioChunk, totalAudioSamples - audioPosition)
                let buffer = try audioBuffer(
                    format: audioFormat,
                    firstSample: audioPosition,
                    count: count,
                    truth: truth
                )
                guard audioInput.append(buffer) else {
                    throw Failure.writer("appending audio failed: \(String(describing: writer.error))")
                }
                audioPosition += count
                if audioPosition == totalAudioSamples { audioInput.markAsFinished() }
            }
        }

        if totalFrames == 0 { videoInput.markAsFinished() }
        if totalAudioSamples == 0 { audioInput?.markAsFinished() }
        writer.endSession(atSourceTime: CMTime(seconds: totalDuration, preferredTimescale: 600))
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw Failure.writer("the writer finished with status \(writer.status.rawValue): \(String(describing: writer.error))")
        }

        return Output(url: url, duration: totalDuration, stretches: truth)
    }

    // MARK: - Frame numbers

    private static let stampCells = 16
    private static let stampHeight = 24

    /// Reads back the number stamped on a decoded BGRA frame. Returns nil for
    /// a buffer in another pixel format or one too small to hold the stamp.
    static func frameNumber(in buffer: CVPixelBuffer) -> Int? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard width >= stampCells * 4, height >= stampHeight else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let pixels = base.assumingMemoryBound(to: UInt8.self)

        var number = 0
        let y = stampHeight / 2
        for cell in 0..<stampCells {
            let x = (cell * 2 + 1) * width / (stampCells * 2)
            // Green, the middle byte of a BGRA pixel.
            let green = Int(pixels[y * rowBytes + x * 4 + 1])
            if green > 130 { number |= 1 << cell }
        }
        return number
    }

    static func remove(_ output: Output) {
        try? FileManager.default.removeItem(at: output.url)
    }

    // MARK: - Audio

    private static func audioBuffer(
        format: CMAudioFormatDescription,
        firstSample: Int,
        count: Int,
        truth: [Truth]
    ) throws -> CMSampleBuffer {
        var samples = [Int16](repeating: 0, count: count)
        let rate = Double(audioSampleRate)
        for index in 0..<count {
            let position = firstSample + index
            let time = Double(position) / rate
            guard truth.contains(where: { $0.tone && time >= $0.start && time < $0.end }) else { continue }
            let value = sin(2.0 * Double.pi * toneFrequency * Double(position) / rate) * toneAmplitude
            samples[index] = Int16(value * 32_767.0)
        }

        let byteCount = count * MemoryLayout<Int16>.size
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block
        )
        guard status == kCMBlockBufferNoErr, let block else {
            throw Failure.writer("could not allocate an audio block (\(status))")
        }
        status = samples.withUnsafeBytes { bytes in
            CMBlockBufferReplaceDataBytes(
                with: bytes.baseAddress!,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: byteCount
            )
        }
        guard status == kCMBlockBufferNoErr else {
            throw Failure.writer("could not fill an audio block (\(status))")
        }

        var sampleBuffer: CMSampleBuffer?
        status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: format,
            sampleCount: count,
            presentationTimeStamp: CMTime(value: CMTimeValue(firstSample), timescale: CMTimeScale(audioSampleRate)),
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else {
            throw Failure.writer("could not create an audio sample buffer (\(status))")
        }
        return sampleBuffer
    }

    // MARK: - Pixels

    private static func fill(
        _ buffer: CVPixelBuffer,
        kind: Kind,
        frame: Int,
        stamp: Bool,
        snowCell: Int,
        generator: inout SeededGenerator
    ) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let pixels = base.assumingMemoryBound(to: UInt8.self)

        // Block snow draws one value per cell up front, so the pixel loop
        // below consumes the generator only for per-pixel snow.
        let cell = max(1, snowCell)
        let cellsAcross = (width + cell - 1) / cell
        let cellsDown = (height + cell - 1) / cell
        var cellValues: [UInt8] = []
        if kind == .snow && cell > 1 {
            for _ in 0..<(cellsAcross * cellsDown) {
                cellValues.append(generator.next() >> 63 == 0 ? 0 : 255)
            }
        }

        for y in 0..<height {
            let row = pixels + y * rowBytes
            for x in 0..<width {
                // BGRA order.
                let blue: UInt8
                let green: UInt8
                let red: UInt8
                switch kind {
                case .picture:
                    // Bars 20 pixels wide drifting 4 pixels a frame, over a
                    // gentle vertical ramp. Luma stays between 90 and 190.
                    let value: UInt8
                    if stamp && y < stampHeight {
                        let cell = min(stampCells - 1, x * stampCells / width)
                        value = (frame >> cell) & 1 == 1 ? 220 : 40
                    } else {
                        let bar = ((x + frame * 4) / 20) % 2 == 0 ? 90 : 160
                        value = UInt8(bar + y * 30 / height)
                    }
                    blue = value
                    green = value
                    red = value
                case .black:
                    blue = 16
                    green = 16
                    red = 16
                case .snow:
                    let value: UInt8
                    if cell > 1 {
                        value = cellValues[(y / cell) * cellsAcross + x / cell]
                    } else {
                        value = UInt8(truncatingIfNeeded: generator.next() >> 56)
                    }
                    blue = value
                    green = value
                    red = value
                case .blue:
                    blue = 255
                    green = 0
                    red = 0
                case .white:
                    blue = 235
                    green = 235
                    red = 235
                }
                let offset = x * 4
                row[offset] = blue
                row[offset + 1] = green
                row[offset + 2] = red
                row[offset + 3] = 255
            }
        }
    }
}

/// SplitMix64: small, fast and fully determined by its seed, so a snow clip
/// is identical on every run.
struct SeededGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
