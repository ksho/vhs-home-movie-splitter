import AVFoundation
import CoreGraphics
import CoreText
import CoreVideo
import Foundation
import Vision
import XCTest

/// What the machine running the tests can actually do.
///
/// Hosted build machines are virtual, and nothing guarantees they can encode
/// video or run text recognition. Tests that need either ask here first and
/// skip with the reason, so a skip is always visible in the log and never
/// mistaken for a pass.
enum RunnerCapability {

    // MARK: - Video encoding

    /// Tries to write a 16-frame H.264 clip. Returns nil on success, or a
    /// description of what went wrong.
    static func videoEncodingFailure() async -> String? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vhs-probe-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }

        let width = 320
        let height = 240

        do {
            let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
            let settings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
            ]
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            input.expectsMediaDataInRealTime = false

            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: input,
                sourcePixelBufferAttributes: attributes
            )

            guard writer.canAdd(input) else { return "the writer refused an H.264 video input" }
            writer.add(input)
            guard writer.startWriting() else { return describe(writer.error, fallback: "startWriting failed") }
            writer.startSession(atSourceTime: .zero)

            for frame in 0..<16 {
                var waits = 0
                while !input.isReadyForMoreMediaData {
                    try await Task.sleep(nanoseconds: 5_000_000)
                    waits += 1
                    if waits > 2_000 { return "the encoder never became ready for frame \(frame)" }
                }
                guard let pool = adaptor.pixelBufferPool else { return "no pixel buffer pool" }
                var created: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &created)
                guard let buffer = created else { return "could not create a pixel buffer" }
                fill(buffer, value: UInt8(40 + frame * 10))
                let time = CMTime(value: CMTimeValue(frame), timescale: 30)
                guard adaptor.append(buffer, withPresentationTime: time) else {
                    return describe(writer.error, fallback: "appending frame \(frame) failed")
                }
            }

            input.markAsFinished()
            await writer.finishWriting()
            guard writer.status == .completed else {
                return describe(writer.error, fallback: "the writer finished with status \(writer.status.rawValue)")
            }

            let duration = try await AVURLAsset(url: url).load(.duration)
            guard duration.seconds > 0.3 else { return "the written clip is \(duration.seconds) seconds long" }
            return nil
        } catch {
            return String(describing: error)
        }
    }

    /// Skips the calling test when this machine cannot encode video.
    static func requireVideoEncoding() async throws {
        if let failure = await videoEncodingFailure() {
            throw XCTSkip("Video encoding is unavailable on this machine: \(failure)")
        }
    }

    // MARK: - Text recognition

    /// Tries to read a generated image of a camcorder-style date. Returns the
    /// recognised text, or a description of what went wrong.
    static func textRecognition() -> (text: String?, failure: String?) {
        guard let image = renderedText("APR. 5 1992") else {
            return (nil, "could not draw the test image")
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        do {
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        } catch {
            return (nil, String(describing: error))
        }
        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        let text = lines.joined(separator: " ")
        return text.isEmpty ? (nil, "recognition returned no text") : (text, nil)
    }

    /// Skips the calling test when this machine cannot recognise text.
    static func requireTextRecognition() throws {
        if let failure = textRecognition().failure {
            throw XCTSkip("Text recognition is unavailable on this machine: \(failure)")
        }
    }

    // MARK: - Helpers

    private static func describe(_ error: Error?, fallback: String) -> String {
        guard let error else { return fallback }
        return "\(fallback): \(error)"
    }

    private static func fill(_ buffer: CVPixelBuffer, value: UInt8) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let count = CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer)
        memset(base, Int32(value), count)
    }

    private static func renderedText(_ string: String) -> CGImage? {
        let width = 640
        let height = 160
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 64, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String):
                CGColor(red: 1, green: 1, blue: 1, alpha: 1),
        ]
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(string: string, attributes: attributes)
        )
        context.textPosition = CGPoint(x: 30, y: 50)
        CTLineDraw(line, context)
        return context.makeImage()
    }
}
