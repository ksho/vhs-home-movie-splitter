import CoreGraphics
import CoreImage
import Foundation
import Vision

/// Recognises camcorder timestamps using Vision.
///
/// The easy case is white text on black between recordings. The hard case is
/// the same text over bright daylight footage, where the stamp is thin, low
/// contrast, and sitting on interlaced analog noise — so frames are
/// upscaled and hard-contrasted before recognition rather than handed to
/// Vision as they come.
/// `@unchecked` because `CIContext` is documented as safe to use from multiple
/// threads but is not itself marked `Sendable`.
public struct BurnInReader: @unchecked Sendable {

    private let context: CIContext
    private let numericOrder: NumericDateOrder

    /// Vision reads small text far better when it is not actually small.
    private let targetStripHeight: CGFloat = 160

    public init(numericOrder: NumericDateOrder = .monthDayYear) {
        // Software renderer: these are tiny images and the GPU round trip
        // costs more than the work.
        self.context = CIContext(options: [.useSoftwareRenderer: false])
        self.numericOrder = numericOrder
    }

    /// How many frames are recognised at once. Vision runs its own work in
    /// parallel and caps it internally, so more than a few gains nothing.
    static let maximumConcurrentReads = 4

    /// Where recognition runs. Vision blocks the thread that calls it while
    /// it waits on its own internal queues. On Swift's shared thread pool,
    /// which has one thread per core, enough blocked readers leave nothing
    /// for that internal work to run on, and the whole run hangs with no CPU
    /// in use. A dispatch queue can add threads, so it never runs dry.
    private static let recognitionQueue = DispatchQueue(
        label: "VHSCore.BurnInReader.recognition",
        qos: .userInitiated,
        attributes: .concurrent
    )

    /// Reads every frame, discarding the ones with no legible stamp.
    public func read(frames: [OCRFrame]) async -> [StampObservation] {
        await withTaskGroup(of: StampObservation?.self) { group in
            var waiting = frames[...]
            for _ in 0..<Self.maximumConcurrentReads {
                guard let frame = waiting.popFirst() else { break }
                group.addTask { await self.read(frame: frame) }
            }
            var observations: [StampObservation] = []
            for await result in group {
                if let result { observations.append(result) }
                if let frame = waiting.popFirst() {
                    group.addTask { await self.read(frame: frame) }
                }
            }
            return observations.sorted { $0.time < $1.time }
        }
    }

    public func read(frame: OCRFrame) async -> StampObservation? {
        await withCheckedContinuation { continuation in
            Self.recognitionQueue.async {
                continuation.resume(returning: self.readBlocking(frame: frame))
            }
        }
    }

    /// Blocks the calling thread for as long as Vision takes. Never call it
    /// from Swift's shared thread pool.
    private func readBlocking(frame: OCRFrame) -> StampObservation? {
        let prepared = preprocess(frame.image) ?? frame.image
        let lines = recogniseText(in: prepared)
        guard !lines.isEmpty else { return nil }
        guard let stamp = BurnInDateParser.parse(lines: lines, numericOrder: numericOrder) else {
            return nil
        }
        return StampObservation(time: frame.time, stamp: stamp)
    }

    // MARK: - Preprocessing

    func preprocess(_ image: CGImage) -> CGImage? {
        var ciImage = CIImage(cgImage: image)

        if image.height > 0, CGFloat(image.height) < targetStripHeight {
            let scale = targetStripHeight / CGFloat(image.height)
            guard let lanczos = CIFilter(name: "CILanczosScaleTransform") else { return nil }
            lanczos.setValue(ciImage, forKey: kCIInputImageKey)
            lanczos.setValue(scale, forKey: kCIInputScaleKey)
            lanczos.setValue(1.0, forKey: kCIInputAspectRatioKey)
            guard let scaled = lanczos.outputImage else { return nil }
            ciImage = scaled
        }

        // Desaturate and push contrast hard. The stamp is always the brightest
        // thing in its immediate neighbourhood, so crushing midtones separates
        // it from the picture behind it.
        guard let controls = CIFilter(name: "CIColorControls") else { return nil }
        controls.setValue(ciImage, forKey: kCIInputImageKey)
        controls.setValue(0.0, forKey: kCIInputSaturationKey)
        controls.setValue(1.8, forKey: kCIInputContrastKey)
        controls.setValue(-0.05, forKey: kCIInputBrightnessKey)
        guard let adjusted = controls.outputImage else { return nil }

        return context.createCGImage(adjusted, from: adjusted.extent)
    }

    // MARK: - Recognition

    func recogniseText(in image: CGImage) -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        // Language correction actively hurts here: it "fixes" `APR` into
        // English words and rewrites digit strings. The date parser wants the
        // raw characters, misreads and all.
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["en-US"]
        request.minimumTextHeight = 0.05

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return []
        }

        guard let results = request.results else { return [] }
        return results.compactMap { $0.topCandidates(1).first?.string }
    }
}

// MARK: - Frame selection

public enum OCRSampling {

    /// Which instants inside a segment are worth recognising.
    ///
    /// Weighted towards the opening seconds because many camcorders only
    /// display the stamp for a short spell after recording starts — but not
    /// exclusively, since plenty of tapes show it continuously and some show
    /// it only intermittently.
    public static func times(
        for segment: Segment,
        frameCount: Int = 16
    ) -> [Double] {
        let duration = segment.duration
        guard duration > 0, frameCount > 0 else { return [] }

        var times: [Double] = []

        // Two thirds of the budget in the first fifteen seconds.
        let openingBudget = max(1, (frameCount * 2) / 3)
        let openingSpan = min(15.0, duration)
        for index in 0..<openingBudget {
            let fraction = Double(index) / Double(max(1, openingBudget))
            times.append(segment.start + fraction * openingSpan)
        }

        // The rest spread across everything after that, to catch tapes that
        // stamp continuously or start stamping partway in.
        let remaining = frameCount - openingBudget
        if remaining > 0, duration > openingSpan {
            let tailSpan = duration - openingSpan
            for index in 0..<remaining {
                let fraction = Double(index + 1) / Double(remaining + 1)
                times.append(segment.start + openingSpan + fraction * tailSpan)
            }
        }

        return times
            .map { min($0, segment.end - 0.05) }
            .filter { $0 >= segment.start }
            .sorted()
    }

    /// Sparse sweep across the whole tape, used to spot clock jumps rather
    /// than to name anything. Independent of segmentation on purpose — it has
    /// to be able to find boundaries the picture never showed.
    public static func sweepTimes(duration: Double, intervalSeconds: Double = 30) -> [Double] {
        guard duration > 0, intervalSeconds > 0 else { return [] }
        var times: [Double] = []
        var time = 1.0
        while time < duration {
            times.append(time)
            time += intervalSeconds
        }
        return times
    }
}
