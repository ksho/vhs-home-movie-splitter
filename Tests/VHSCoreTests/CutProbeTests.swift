import AVFoundation
import Foundation
import XCTest
@testable import VHSCore

/// Runs every lossless cutting method over generated clips and prints what
/// each one did. The numbers are the product: read the lines starting with
/// `CUTPROBE|` in the test log. Only what must hold for every method is
/// asserted; the rest is recorded, not judged.
final class CutProbeTests: XCTestCase {

    private func emit(_ line: String) {
        print(line)
        fflush(stdout)
    }

    private func probe(
        label: String,
        options: SyntheticTape.Options,
        containers: [CutContainer]
    ) async throws {
        try await RunnerCapability.requireVideoEncoding()

        var options = options
        options.stampFrameNumbers = true
        let clip = try await SyntheticTape.write([.init(.picture, seconds: 12, tone: true)], options: options)
        addTeardownBlock { SyntheticTape.remove(clip) }

        let outputs = FileManager.default.temporaryDirectory
            .appendingPathComponent("vhs-cutprobe-test-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: outputs) }

        let experiment = CutExperiment()
        let cuts = try await experiment.defaultCuts(source: clip.url, startAfter: 2, length: 4)
        XCTAssertFalse(cuts.isEmpty)

        emit(CutExperiment.headerLine)
        let results = try await experiment.run(
            source: clip.url,
            label: label,
            cuts: cuts,
            containers: containers,
            outputDirectory: outputs,
            log: { self.emit($0) }
        )
        XCTAssertEqual(results.count, cuts.count * containers.count * CutMethod.allCases.count)

        // Whatever a method does, a file it reports as written must reopen
        // and hold video.
        for result in results where result.succeeded {
            XCTAssertTrue(result.measured, "\(result.method.rawValue) wrote a file that could not be measured: \(result.line)")
        }

        // What each file really shows, read from the pictures themselves.
        let fps = Double(options.framesPerSecond)
        for result in results where result.succeeded {
            guard let cut = cuts.first(where: { $0.label == result.cut }) else { continue }
            let name = "\(label)-\(result.cut)-\(result.method.rawValue).\(result.container.rawValue)"
            let shown = try await shownFrames(in: outputs.appendingPathComponent(name))
            let firstWanted = Int((cut.start * fps).rounded())
            let lastWanted = Int((cut.end * fps).rounded()) - 1

            var numbers: [Int] = []
            for frame in shown {
                numbers.append(frame.number)
            }
            let present = Set(numbers)
            var missing = 0
            for wanted in firstWanted...lastWanted where !present.contains(wanted) {
                missing += 1
            }
            var before = 0
            var after = 0
            var outOfOrder = 0
            var previous = -1
            for number in numbers {
                if number < firstWanted { before += 1 }
                if number > lastWanted { after += 1 }
                if number != previous + 1 && previous >= 0 { outOfOrder += 1 }
                previous = number
            }
            let firstTime = shown.first?.time ?? -1
            let lastTime = shown.last?.time ?? -1

            var line = "CUTPROBE|shown|\(label)|\(result.cut)|\(result.method.rawValue)|\(result.container.rawValue)"
            line += "|wanted=\(firstWanted)...\(lastWanted)"
            line += "|shown=\(numbers.first ?? -1)...\(numbers.last ?? -1)"
            line += "|count=\(numbers.count)"
            line += "|extra_before=\(before)|missing=\(missing)|extra_after=\(after)"
            line += "|breaks_in_sequence=\(outOfOrder)"
            line += "|first_time=\(CutExperiment.seconds(firstTime))|last_time=\(CutExperiment.seconds(lastTime))"
            emit(line)

            // Extra frames at the edges are tolerable; a missing one is not.
            if result.method == .exportSession {
                XCTAssertEqual(missing, 0, "\(name) does not show \(missing) of the frames asked for")
            }
        }

        // Writing into the source's own container must work for some method.
        let sourceContainer = clip.url.pathExtension == "mp4" ? CutContainer.mp4 : CutContainer.mov
        for cut in cuts {
            let sameContainer = results.filter { $0.cut == cut.label && $0.container == sourceContainer }
            XCTAssertTrue(
                sameContainer.contains { $0.succeeded },
                "No method could cut \(cut.label) into \(sourceContainer.rawValue)"
            )
        }
    }

    private struct ShownFrame {
        var time: Double
        var number: Int
    }

    /// Decodes a file the way a player would and identifies every frame by
    /// the number drawn on it.
    private func shownFrames(in url: URL) async throws -> [ShownFrame] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard let track = tracks.first else { return [] }
        let frames = try Self.decode(asset: asset, track: track)
        return frames.sorted { $0.time < $1.time }
    }

    // Blocking reads stay in a synchronous function.
    private static func decode(asset: AVAsset, track: AVAssetTrack) throws -> [ShownFrame] {
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        reader.add(output)
        guard reader.startReading() else { return [] }

        var frames: [ShownFrame] = []
        while let buffer = output.copyNextSampleBuffer() {
            guard let image = CMSampleBufferGetImageBuffer(buffer),
                  let number = SyntheticTape.frameNumber(in: image)
            else { continue }
            let time = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
            frames.append(ShownFrame(time: time, number: number))
        }
        return frames
    }

    func testOneSecondKeyframesMP4() async throws {
        try await probe(label: "kf1s-mp4", options: SyntheticTape.Options(), containers: [.mp4])
    }

    func testFourSecondKeyframesMP4() async throws {
        var options = SyntheticTape.Options()
        options.keyframeInterval = 4.0
        try await probe(label: "kf4s-mp4", options: options, containers: [.mp4])
    }

    func testFrameReorderingMP4() async throws {
        var options = SyntheticTape.Options()
        options.allowFrameReordering = true
        try await probe(label: "bframes-mp4", options: options, containers: [.mp4])
    }

    func testFrameReorderingFourSecondKeyframesMOV() async throws {
        var options = SyntheticTape.Options()
        options.allowFrameReordering = true
        options.keyframeInterval = 4.0
        options.container = .mov
        try await probe(label: "bframes-kf4s-mov", options: options, containers: [.mov])
    }

    /// A QuickTime source with uncompressed audio, cut into both containers.
    /// MP4 may well refuse it; the result line records which.
    func testPCMAudioMOVIntoMOVAndMP4() async throws {
        var options = SyntheticTape.Options()
        options.container = .mov
        options.pcmAudio = true
        try await probe(label: "pcm-mov", options: options, containers: [.mov, .mp4])
    }

    func testKeyframeEnumerationMatchesTheForcedInterval() async throws {
        try await RunnerCapability.requireVideoEncoding()

        let clip = try await SyntheticTape.write([.init(.picture, seconds: 12)])
        addTeardownBlock { SyntheticTape.remove(clip) }

        let keyframes = try await AVFoundationBackend().keyframeTimes(clip.url)
        XCTAssertGreaterThanOrEqual(keyframes.count, 2)
        XCTAssertEqual(keyframes.first ?? -1, 0, accuracy: 0.05)
        for (earlier, later) in zip(keyframes, keyframes.dropFirst()) {
            XCTAssertLessThanOrEqual(later - earlier, 1.1)
        }
    }
}
