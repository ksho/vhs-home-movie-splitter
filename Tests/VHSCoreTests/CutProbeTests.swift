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

        let clip = try await SyntheticTape.write([.init(.picture, seconds: 12, tone: true)], options: options)
        addTeardownBlock { SyntheticTape.remove(clip) }

        let experiment = CutExperiment()
        let cuts = try await experiment.defaultCuts(source: clip.url, startAfter: 2, length: 4)
        XCTAssertFalse(cuts.isEmpty)

        emit(CutExperiment.headerLine)
        let results = try await experiment.run(
            source: clip.url,
            label: label,
            cuts: cuts,
            containers: containers,
            log: { self.emit($0) }
        )
        XCTAssertEqual(results.count, cuts.count * containers.count * CutMethod.allCases.count)

        // Whatever a method does, a file it reports as written must reopen
        // and hold video.
        for result in results where result.succeeded {
            XCTAssertTrue(result.measured, "\(result.method.rawValue) wrote a file that could not be measured: \(result.line)")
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
