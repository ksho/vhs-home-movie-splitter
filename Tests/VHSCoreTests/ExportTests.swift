import AVFoundation
import CoreMedia
import Foundation
import XCTest
@testable import VHSCore

/// How segments are written out: where each file starts, what is checked
/// before it gets its real name, and what is never touched. The scripted
/// backend covers the bookkeeping; the real backend, on short generated
/// clips, covers what the files really hold.
final class ExportTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vhs-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Helpers

    private func segment(_ start: Double, _ end: Double, enabled: Bool = true) -> Segment {
        Segment(start: start, end: end, startReason: .userCut, endReason: .userCut, isEnabled: enabled)
    }

    /// A stand-in source file: the scripted backend never reads it, but its
    /// size and place are what the free-space check looks at.
    private func fakeSource() throws -> URL {
        let url = directory.appendingPathComponent("tape.mp4")
        try Data("source".utf8).write(to: url)
        return url
    }

    private func fakeAnalysis(
        backend: FakeMediaBackend,
        segments: [Segment],
        gaps: [Gap] = []
    ) async throws -> TapeAnalysis {
        let source = try fakeSource()
        let info = try await backend.probe(source)
        return TapeAnalysis(sourceURL: source, info: info, samples: [], segments: segments, gaps: gaps)
    }

    private func scriptedPipeline(_ backend: FakeMediaBackend) -> SplitterPipeline {
        SplitterPipeline(
            backend: backend,
            cache: AnalysisCache(directory: directory.appendingPathComponent("cache"))
        )
    }

    private func names(in folder: URL) -> [String] {
        let found = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return found.sorted()
    }

    private func parseCSV(_ text: String) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var quoted = false
        let characters = Array(text)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if quoted {
                if character == "\"" {
                    if index + 1 < characters.count && characters[index + 1] == "\"" {
                        field.append("\"")
                        index += 1
                    } else {
                        quoted = false
                    }
                } else {
                    field.append(character)
                }
            } else if character == "\"" {
                quoted = true
            } else if character == "," {
                row.append(field)
                field = ""
            } else if character == "\n" {
                row.append(field)
                field = ""
                rows.append(row)
                row = []
            } else {
                field.append(character)
            }
            index += 1
        }
        return rows
    }

    /// The manifest's rows as dictionaries keyed by column name.
    private func manifestRows(at url: URL) throws -> [[String: String]] {
        let text = try String(contentsOf: url, encoding: .utf8)
        let table = parseCSV(text)
        guard let header = table.first else { return [] }
        var result: [[String: String]] = []
        for values in table.dropFirst() {
            var row: [String: String] = [:]
            for (column, name) in header.enumerated() where column < values.count {
                row[name] = values[column]
            }
            result.append(row)
        }
        return result
    }

    // MARK: - Container choice

    func testMP4IsChosenOnlyWhenItCanHoldBothVideoAndAudio() {
        XCTAssertEqual(AVFoundationBackend.passthroughExtension(for: "avc1", audioCodec: "aac "), "mp4")
        XCTAssertEqual(AVFoundationBackend.passthroughExtension(for: "avc1", audioCodec: nil), "mp4")
        XCTAssertEqual(AVFoundationBackend.passthroughExtension(for: "hvc1", audioCodec: "ac-3"), "mp4")
        XCTAssertEqual(AVFoundationBackend.passthroughExtension(for: "avc1", audioCodec: "lpcm"), "mov")
        XCTAssertEqual(AVFoundationBackend.passthroughExtension(for: "avc1", audioCodec: "sowt"), "mov")
        XCTAssertEqual(AVFoundationBackend.passthroughExtension(for: "apch", audioCodec: "aac "), "mov")
        XCTAssertEqual(AVFoundationBackend.passthroughExtension(for: "avc1"), "mp4")
    }

    func testSourceThatCannotBeCopiedIsRefusedBeforeAnythingIsWritten() async throws {
        var backend = FakeMediaBackend(duration: 120)
        backend.refusesPassthrough = true
        let analysis = try await fakeAnalysis(backend: backend, segments: [segment(0, 60), segment(60, 120)])
        let output = directory.appendingPathComponent("out", isDirectory: true)

        do {
            _ = try await scriptedPipeline(backend).export(analysis: analysis, to: output)
            XCTFail("the export should have been refused")
        } catch let error as VHSError {
            guard case .unsupportedForPassthrough = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    // MARK: - Judging a written file

    func testFileWithoutAudioFromASourceWithAudioFailsTheCheck() {
        let check = ExportCheck.evaluate(
            hasVideo: true,
            videoReadable: true,
            hasAudio: false,
            sourceHasAudio: true,
            duration: 10,
            videoStart: 0,
            shownDuration: 10,
            storedDuration: 12,
            frameDuration: 1.0 / 30.0
        )
        XCTAssertFalse(check.passed)
        XCTAssertTrue(check.detail.contains("audio"), check.detail)
    }

    func testCheckAcceptsTheShownLengthOrTheStoredLengthButNothingElse() {
        func check(_ duration: Double) -> ExportCheck {
            ExportCheck.evaluate(
                hasVideo: true,
                videoReadable: true,
                hasAudio: true,
                sourceHasAudio: true,
                duration: duration,
                videoStart: 0,
                shownDuration: 10,
                storedDuration: 12,
                frameDuration: 1.0 / 30.0
            )
        }
        XCTAssertTrue(check(10.0).passed)
        XCTAssertTrue(check(10.03).passed)
        XCTAssertTrue(check(12.0).passed)
        XCTAssertFalse(check(11.0).passed)
        XCTAssertFalse(check(6.0).passed)
    }

    func testCheckRejectsMissingOrUnreadableVideoAndALateStart() {
        let missing = ExportCheck.evaluate(
            hasVideo: false, videoReadable: false, hasAudio: true, sourceHasAudio: true,
            duration: 10, videoStart: 0, shownDuration: 10, storedDuration: 10, frameDuration: 0.04
        )
        XCTAssertFalse(missing.passed)

        let unreadable = ExportCheck.evaluate(
            hasVideo: true, videoReadable: false, hasAudio: true, sourceHasAudio: true,
            duration: 10, videoStart: 0, shownDuration: 10, storedDuration: 10, frameDuration: 0.04
        )
        XCTAssertFalse(unreadable.passed)

        let late = ExportCheck.evaluate(
            hasVideo: true, videoReadable: true, hasAudio: true, sourceHasAudio: true,
            duration: 10, videoStart: 1.5, shownDuration: 10, storedDuration: 10, frameDuration: 0.04
        )
        XCTAssertFalse(late.passed)
    }

    func testSegmentWhoseCopyThrowsLeavesNoFileAndTheOtherIsStillWritten() async throws {
        var backend = FakeMediaBackend(duration: 120)
        backend.failingSegmentStart = 60
        let analysis = try await fakeAnalysis(backend: backend, segments: [segment(0, 60), segment(60, 120)])
        let output = directory.appendingPathComponent("out", isDirectory: true)

        let results = try await scriptedPipeline(backend).export(analysis: analysis, to: output)
        XCTAssertEqual(results.count, 2)

        let good = results[0]
        let bad = results[1]
        XCTAssertTrue(good.succeeded)
        XCTAssertTrue(FileManager.default.fileExists(atPath: good.outputURL.path))

        XCTAssertFalse(bad.succeeded)
        XCTAssertNotNil(bad.errorDescription)
        XCTAssertFalse(FileManager.default.fileExists(atPath: bad.outputURL.path))

        let found = names(in: output)
        XCTAssertTrue(found.allSatisfy { !$0.hasPrefix(".partial-") }, "\(found)")
        XCTAssertEqual(found.count, 2, "\(found)")

        let rows = try manifestRows(at: output.appendingPathComponent("tape-manifest.csv"))
        let failedRows = rows.filter { $0["ledger_category"] == "export_failed" }
        XCTAssertEqual(failedRows.count, 1)
        let failedRow = try XCTUnwrap(failedRows.first)
        XCTAssertTrue((failedRow["status"] ?? "").hasPrefix("failed"), "\(failedRow)")
        XCTAssertEqual(failedRow["start_seconds"], "60.000")
        XCTAssertEqual(rows.filter { $0["ledger_category"] == "exported" }.count, 1)
    }

    func testFailedCheckIsReportedInTheManifestAndTheFileIsKept() async throws {
        var backend = FakeMediaBackend(duration: 120)
        backend.verification = ExportCheck.evaluate(
            hasVideo: true,
            videoReadable: true,
            hasAudio: false,
            sourceHasAudio: true,
            duration: 60,
            videoStart: 0,
            shownDuration: 60,
            storedDuration: 60,
            frameDuration: 1.0 / 30.0
        )
        let analysis = try await fakeAnalysis(backend: backend, segments: [segment(0, 60), segment(60, 120)])
        let output = directory.appendingPathComponent("out", isDirectory: true)

        let results = try await scriptedPipeline(backend).export(analysis: analysis, to: output)
        XCTAssertEqual(results.count, 2)
        for result in results {
            let markedName = result.outputURL.lastPathComponent
            XCTAssertFalse(result.succeeded)
            XCTAssertEqual(result.verification?.passed, false)
            XCTAssertTrue(markedName.hasPrefix("UNVERIFIED - "), markedName)
            XCTAssertTrue(FileManager.default.fileExists(atPath: result.outputURL.path))
            XCTAssertTrue((result.errorDescription ?? "").contains("audio"), result.errorDescription ?? "")

            // Nothing is left under the name it would have had.
            let realName = String(markedName.dropFirst("UNVERIFIED - ".count))
            let realPath = output.appendingPathComponent(realName).path
            XCTAssertFalse(FileManager.default.fileExists(atPath: realPath), realName)
        }

        let found = names(in: output)
        XCTAssertTrue(found.allSatisfy { !$0.hasPrefix(".partial-") }, "\(found)")

        let rows = try manifestRows(at: output.appendingPathComponent("tape-manifest.csv"))
        XCTAssertEqual(rows.filter { $0["ledger_category"] == "exported" }.count, 0)
        let failedRows = rows.filter { $0["ledger_category"] == "export_failed" }
        XCTAssertEqual(failedRows.count, 2)
        for row in failedRows {
            XCTAssertTrue((row["output"] ?? "").hasPrefix("UNVERIFIED - "), "\(row)")
            XCTAssertTrue((row["status"] ?? "").hasPrefix("failed"), "\(row)")
            XCTAssertTrue((row["verification"] ?? "").hasPrefix("failed"), "\(row)")
            XCTAssertTrue((row["verification"] ?? "").contains("audio"), "\(row)")
        }
    }

    func testMarkedNameIsNeverTakenFromAFileAlreadyThere() async throws {
        var backend = FakeMediaBackend(duration: 60)
        backend.verification = ExportCheck(passed: false, detail: "scripted")
        let analysis = try await fakeAnalysis(backend: backend, segments: [segment(0, 60)])
        let output = directory.appendingPathComponent("out", isDirectory: true)
        let pipeline = scriptedPipeline(backend)

        let first = try await pipeline.export(analysis: analysis, to: output)
        let second = try await pipeline.export(analysis: analysis, to: output)

        let firstName = first[0].outputURL.lastPathComponent
        let secondName = second[0].outputURL.lastPathComponent
        XCTAssertNotEqual(firstName, secondName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first[0].outputURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second[0].outputURL.path))
    }

    // MARK: - Nothing damaged

    func testExportingTwiceLeavesTheFirstRunsFilesUntouched() async throws {
        let backend = FakeMediaBackend(duration: 120)
        let analysis = try await fakeAnalysis(backend: backend, segments: [segment(0, 60), segment(60, 120)])
        let output = directory.appendingPathComponent("out", isDirectory: true)
        let pipeline = scriptedPipeline(backend)

        let first = try await pipeline.export(analysis: analysis, to: output)
        XCTAssertEqual(first.count, 2)
        var before: [String: Data] = [:]
        for result in first {
            before[result.outputURL.lastPathComponent] = try Data(contentsOf: result.outputURL)
        }
        let manifestBefore = try Data(contentsOf: output.appendingPathComponent("tape-manifest.csv"))

        let second = try await pipeline.export(analysis: analysis, to: output)
        XCTAssertEqual(second.count, 2)

        let firstNames = Set(first.map { $0.outputURL.lastPathComponent })
        let secondNames = Set(second.map { $0.outputURL.lastPathComponent })
        XCTAssertTrue(firstNames.isDisjoint(with: secondNames), "\(firstNames) \(secondNames)")
        for (name, data) in before {
            XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent(name)), data)
        }
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("tape-manifest.csv")), manifestBefore)
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.appendingPathComponent("tape-manifest (2).csv").path))

        // Four files, two manifests, and no temporary file left over.
        let found = names(in: output)
        XCTAssertEqual(found.count, 6, "\(found)")
        XCTAssertTrue(found.allSatisfy { !$0.hasPrefix(".") }, "\(found)")
    }

    func testCancelledExportLeavesNoFileForTheCancelledSegment() async throws {
        var backend = FakeMediaBackend(duration: 120)
        backend.holdsExportOpen = true
        let analysis = try await fakeAnalysis(backend: backend, segments: [segment(0, 60), segment(60, 120)])
        let output = directory.appendingPathComponent("out", isDirectory: true)
        let pipeline = scriptedPipeline(backend)

        let task = Task {
            try await pipeline.export(analysis: analysis, to: output)
        }

        // Wait until both copies are under way, each with its partial file.
        var waits = 0
        while names(in: output).count < 2 && waits < 500 {
            try await Task.sleep(nanoseconds: 20_000_000)
            waits += 1
        }
        XCTAssertEqual(names(in: output).count, 2, "the copies never started")

        task.cancel()
        let outcome = await task.result
        switch outcome {
        case .success:
            XCTFail("a cancelled export should not report success")
        case .failure(let error):
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(names(in: output), [])
    }

    func testDestinationWithLessFreeSpaceThanTheSourceStopsBeforeWriting() async throws {
        let backend = FakeMediaBackend(duration: 120)
        let analysis = try await fakeAnalysis(backend: backend, segments: [segment(0, 60), segment(60, 120)])
        let output = directory.appendingPathComponent("out", isDirectory: true)

        do {
            _ = try await scriptedPipeline(backend).export(
                analysis: analysis,
                to: output,
                availableSpace: { _ in 1 }
            )
            XCTFail("the export should have stopped")
        } catch let error as VHSError {
            guard case .insufficientSpace(let needed, let available) = error else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertEqual(needed, 6)
            XCTAssertEqual(available, 1)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    func testDestinationWithRoomForTheSourceExports() async throws {
        let backend = FakeMediaBackend(duration: 120)
        let analysis = try await fakeAnalysis(backend: backend, segments: [segment(0, 60), segment(60, 120)])
        let output = directory.appendingPathComponent("out", isDirectory: true)

        let results = try await scriptedPipeline(backend).export(
            analysis: analysis,
            to: output,
            availableSpace: { _ in 6 }
        )
        XCTAssertEqual(results.count, 2)
    }

    // MARK: - The manifest

    func testManifestHasARowForEveryLedgerEntry() async throws {
        var backend = FakeMediaBackend(duration: 120)
        backend.keyframes = [0, 35, 70, 100]
        let firstGap = Gap(start: 40, end: 44, kind: .black, audio: .silent)
        let secondGap = Gap(start: 80, end: 84, kind: .black, audio: .silent)
        var segments = GapDetector.partition(
            gaps: [firstGap, secondGap],
            duration: 120,
            settings: .default
        )
        XCTAssertEqual(segments.count, 3)
        segments[1].isEnabled = false
        segments[2].isShort = true
        let analysis = try await fakeAnalysis(backend: backend, segments: segments, gaps: [firstGap, secondGap])
        let output = directory.appendingPathComponent("out", isDirectory: true)

        let results = try await scriptedPipeline(backend).export(analysis: analysis, to: output)
        XCTAssertEqual(results.count, 2)

        // The last segment starts at 83.5; the keyframe before it, at 70,
        // lies in the excluded segment before the blank, so that footage is
        // stored again and declared.
        var repeats: [TimeRange] = []
        for result in results { repeats.append(contentsOf: result.repeated) }
        XCTAssertEqual(repeats.count, 1)
        XCTAssertEqual(repeats[0].start, 70, accuracy: 1e-9)

        let ledger = analysis.ledger(repeats: repeats)
        XCTAssertTrue(ledger.check().isClean, "\(ledger.check())")

        let rows = try manifestRows(at: output.appendingPathComponent("tape-manifest.csv"))
        XCTAssertEqual(rows.count, ledger.entries.count)

        func count(_ category: String) -> Int {
            rows.filter { $0["ledger_category"] == category }.count
        }
        var exportedEntries = 0
        var excludedEntries = 0
        var blankEntries = 0
        var repeatEntries = 0
        for entry in ledger.entries {
            switch entry.kind {
            case .exported: exportedEntries += 1
            case .excludedByUser: excludedEntries += 1
            case .discardedBlank: blankEntries += 1
            case .repeatedFootage: repeatEntries += 1
            }
        }
        XCTAssertEqual(count("exported"), exportedEntries)
        XCTAssertEqual(count("excluded by user"), excludedEntries)
        XCTAssertEqual(count("discarded blank"), blankEntries)
        XCTAssertEqual(count("repeat"), repeatEntries)

        let shortRows = rows.filter { $0["short"] == "yes" }
        XCTAssertEqual(shortRows.count, 1)
        let lastRow = try XCTUnwrap(rows.first { $0["start_seconds"] == "83.500" && $0["ledger_category"] == "exported" })
        XCTAssertEqual(lastRow["repeat_seconds"], "10.500")
        XCTAssertEqual(lastRow["verification"], "ok")
    }

    // MARK: - Real files

    private func makeClip(
        _ script: [SyntheticTape.Stretch],
        options: SyntheticTape.Options
    ) async throws -> SyntheticTape.Output {
        let clip = try await SyntheticTape.write(script, options: options)
        addTeardownBlock { SyntheticTape.remove(clip) }
        return clip
    }

    /// The numbers stamped on the frames a player would show, in the order
    /// it shows them.
    private func shownFrameNumbers(in url: URL) async throws -> [Int] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard let track = tracks.first else { return [] }
        return try Self.decode(asset: asset, track: track)
    }

    // Blocking reads stay in a synchronous function.
    private static func decode(asset: AVAsset, track: AVAssetTrack) throws -> [Int] {
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        reader.add(output)
        guard reader.startReading() else { return [] }

        var frames: [(time: Double, number: Int)] = []
        while let buffer = output.copyNextSampleBuffer() {
            guard let image = CMSampleBufferGetImageBuffer(buffer),
                  let number = SyntheticTape.frameNumber(in: image)
            else { continue }
            let time = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
            frames.append((time, number))
        }
        frames.sort { $0.time < $1.time }
        return frames.map { $0.number }
    }

    /// How many video samples a file stores, including any its edit list
    /// keeps from being shown.
    private func storedVideoSamples(in url: URL) async throws -> Int {
        let table = try await SampleTable.read(url: url, mediaType: .video)
        return table?.records.count ?? 0
    }

    private func realPipeline() -> SplitterPipeline {
        SplitterPipeline(backend: AVFoundationBackend())
    }

    /// A tape of picture, a blank stretch from 4 s to 7 s, then picture
    /// again, cut at the blank. Keyframes fall every second.
    private func exportAcrossABlank() async throws -> (
        analysis: TapeAnalysis,
        results: [ExportResult],
        output: URL
    ) {
        try await RunnerCapability.requireVideoEncoding()

        var options = SyntheticTape.Options()
        options.stampFrameNumbers = true
        let clip = try await makeClip([
            .init(.picture, seconds: 4, tone: true),
            .init(.black, seconds: 3),
            .init(.picture, seconds: 5, tone: true),
        ], options: options)

        let info = try await AVFoundationBackend().probe(clip.url)
        let gap = Gap(start: 4, end: 7, kind: .black, audio: .silent)
        let segments = GapDetector.partition(gaps: [gap], duration: info.duration, settings: .default)
        XCTAssertEqual(segments.count, 2)
        let analysis = TapeAnalysis(
            sourceURL: clip.url,
            info: info,
            samples: [],
            segments: segments,
            gaps: [gap]
        )
        let output = directory.appendingPathComponent("out", isDirectory: true)
        let results = try await realPipeline().export(analysis: analysis, to: output)
        return (analysis, results, output)
    }

    func testCutWithNoGapStoresTheLeadInFromTheKeyframeAndDeclaresIt() async throws {
        try await RunnerCapability.requireVideoEncoding()

        // Keyframes at 0, 4 and 8 seconds; the cut at 6 has no blank to land
        // in, so the later file must begin on the keyframe at 4.
        var options = SyntheticTape.Options()
        options.keyframeInterval = 4.0
        options.stampFrameNumbers = true
        let clip = try await makeClip([.init(.picture, seconds: 12, tone: true)], options: options)

        let info = try await AVFoundationBackend().probe(clip.url)
        let segments = [segment(0, 6), segment(6, info.duration)]
        let analysis = TapeAnalysis(sourceURL: clip.url, info: info, samples: [], segments: segments)
        let output = directory.appendingPathComponent("out", isDirectory: true)

        let results = try await realPipeline().export(analysis: analysis, to: output)
        XCTAssertEqual(results.count, 2)
        for result in results {
            XCTAssertTrue(result.succeeded, result.errorDescription ?? "")
            XCTAssertEqual(result.verification?.passed, true, result.verification?.detail ?? "no check")
        }

        // The earlier file ends at the cut and repeats nothing; the later
        // one stores two seconds of the earlier recording, and says so.
        XCTAssertTrue(results[0].repeated.isEmpty)
        XCTAssertEqual(results[1].repeated.count, 1)
        XCTAssertEqual(results[1].repeated[0].start, 4, accuracy: 0.05)
        XCTAssertEqual(results[1].repeated[0].end, 6, accuracy: 0.05)
        XCTAssertEqual(results[1].repeatedSeconds, 2, accuracy: 0.05)

        let ledger = analysis.ledger(repeats: results.flatMap { $0.repeated })
        XCTAssertTrue(ledger.check().isClean, "\(ledger.check())")
        XCTAssertEqual(ledger.entries.filter { $0.kind == .repeatedFootage }.count, 1)

        // What a player shows: the exact ranges, nothing missing, at most a
        // frame extra at an edge.
        let lastFrame = Int((clip.duration * 30).rounded()) - 1
        let firstShown = try await shownFrameNumbers(in: results[0].outputURL)
        let secondShown = try await shownFrameNumbers(in: results[1].outputURL)
        let firstPresent = Set(firstShown)
        let secondPresent = Set(secondShown)
        for wanted in 0...179 {
            XCTAssertTrue(firstPresent.contains(wanted), "the first file lacks frame \(wanted)")
        }
        for wanted in 180...lastFrame {
            XCTAssertTrue(secondPresent.contains(wanted), "the second file lacks frame \(wanted)")
        }
        XCTAssertLessThanOrEqual(firstShown.max() ?? 0, 180)
        XCTAssertGreaterThanOrEqual(secondShown.min() ?? 0, 179)

        // And what the file stores: the second keeps the two seconds before
        // the cut, sixty frames, out of sight.
        let stored = try await storedVideoSamples(in: results[1].outputURL)
        let hidden = stored - secondShown.count
        XCTAssertGreaterThanOrEqual(hidden, 56)
        XCTAssertLessThanOrEqual(hidden, 64)
    }

    func testCutAcrossABlankWithAKeyframeInsideItDeclaresNoRepeat() async throws {
        let (analysis, results, _) = try await exportAcrossABlank()

        XCTAssertEqual(results.count, 2)
        for result in results {
            XCTAssertTrue(result.succeeded, result.errorDescription ?? "")
            XCTAssertTrue(result.repeated.isEmpty, "\(result.repeated)")
        }
        let ledger = analysis.ledger(repeats: results.flatMap { $0.repeated })
        XCTAssertTrue(ledger.entries.filter { $0.kind == .repeatedFootage }.isEmpty)
        XCTAssertTrue(ledger.check().isClean, "\(ledger.check())")
    }

    func testEveryNonBlankSourceFrameIsPresentInSomeOutput() async throws {
        let (_, results, _) = try await exportAcrossABlank()
        XCTAssertEqual(results.count, 2)

        var present = Set<Int>()
        for result in results {
            XCTAssertTrue(result.succeeded, result.errorDescription ?? "")
            let shown = try await shownFrameNumbers(in: result.outputURL)
            present.formUnion(shown)
        }

        // Picture runs 0-4 s and 7-12 s at 30 frames a second; the stretch
        // between is blank and is not asked to be anywhere.
        var missing: [Int] = []
        for frame in 0..<120 where !present.contains(frame) { missing.append(frame) }
        for frame in 210..<360 where !present.contains(frame) { missing.append(frame) }
        XCTAssertTrue(missing.isEmpty, "frames in no output: \(missing)")
    }

    func testRealManifestHasAVerifiedRowForEachFile() async throws {
        let (analysis, results, output) = try await exportAcrossABlank()

        let stem = analysis.sourceURL.deletingPathExtension().lastPathComponent
        let rows = try manifestRows(at: output.appendingPathComponent("\(stem)-manifest.csv"))
        let ledger = analysis.ledger(repeats: results.flatMap { $0.repeated })
        XCTAssertEqual(rows.count, ledger.entries.count)

        let exported = rows.filter { $0["ledger_category"] == "exported" }
        XCTAssertEqual(exported.count, 2)
        for row in exported {
            XCTAssertEqual(row["verification"], "ok", "\(row)")
            XCTAssertEqual(row["status"], "ok", "\(row)")
        }
        XCTAssertEqual(rows.filter { $0["ledger_category"] == "discarded blank" }.count, 1)
    }

    func testRealFileWithNoAudioFailsTheCheckAgainstASourceWithAudio() async throws {
        try await RunnerCapability.requireVideoEncoding()

        var options = SyntheticTape.Options()
        options.includeAudio = false
        let clip = try await makeClip([.init(.picture, seconds: 3)], options: options)

        let backend = AVFoundationBackend()
        var source = try await backend.probe(clip.url)
        XCTAssertFalse(source.hasAudio)

        let honest = await backend.verifyExport(
            of: clip.url, source: source, start: 0, end: clip.duration, storedStart: 0
        )
        XCTAssertTrue(honest.passed, honest.detail)

        source.hasAudio = true
        let check = await backend.verifyExport(
            of: clip.url, source: source, start: 0, end: clip.duration, storedStart: 0
        )
        XCTAssertFalse(check.passed)
        XCTAssertTrue(check.detail.contains("audio"), check.detail)
    }

    func testRealFileMuchShorterThanTheCutFailsTheCheck() async throws {
        try await RunnerCapability.requireVideoEncoding()

        let clip = try await makeClip([.init(.picture, seconds: 3, tone: true)], options: SyntheticTape.Options())
        let backend = AVFoundationBackend()
        let source = try await backend.probe(clip.url)

        let check = await backend.verifyExport(
            of: clip.url, source: source, start: 0, end: 30, storedStart: 0
        )
        XCTAssertFalse(check.passed)
        XCTAssertTrue(check.detail.contains("expected"), check.detail)
    }

    func testProbeChoosesTheContainerFromBothVideoAndAudio() async throws {
        try await RunnerCapability.requireVideoEncoding()

        let backend = AVFoundationBackend()

        let aac = try await makeClip([.init(.picture, seconds: 2, tone: true)], options: SyntheticTape.Options())
        let aacInfo = try await backend.probe(aac.url)
        XCTAssertEqual(aacInfo.passthroughFileExtension, "mp4")
        XCTAssertNotNil(aacInfo.audioCodec)
        try await backend.prepareExport(url: aac.url, info: aacInfo, fileExtension: aacInfo.passthroughFileExtension)

        var pcmOptions = SyntheticTape.Options()
        pcmOptions.container = .mov
        pcmOptions.pcmAudio = true
        let pcm = try await makeClip([.init(.picture, seconds: 2, tone: true)], options: pcmOptions)
        let pcmInfo = try await backend.probe(pcm.url)
        XCTAssertEqual(pcmInfo.passthroughFileExtension, "mov")
        try await backend.prepareExport(url: pcm.url, info: pcmInfo, fileExtension: pcmInfo.passthroughFileExtension)
    }
}
