import XCTest
@testable import VHSCore

final class EvaluationTests: XCTestCase {

    private let fps = 30.0

    // MARK: - Helpers

    private func truth() -> TruthFile {
        TruthFile(
            duration: 120,
            gaps: [TruthGap(start: 60, end: 64, kind: .black)],
            boundaries: [90],
            notBoundaries: [TruthNonBoundary(start: 30, end: 35, note: "dark scene")]
        )
    }

    /// Frames in order: a run of each class, `fps` frames to the second.
    private func measurement(
        _ name: String,
        leadingBlank: Int = 0,
        picture: Int,
        trailingBlank: Int = 0
    ) -> ExportMeasurement {
        var samples: [FrameSample] = []
        var index = 0
        for _ in 0..<leadingBlank {
            samples.append(FakeMediaBackend.sample(at: Double(index) / fps, kind: .black))
            index += 1
        }
        for _ in 0..<picture {
            samples.append(FakeMediaBackend.sample(at: Double(index) / fps, kind: .content))
            index += 1
        }
        for _ in 0..<trailingBlank {
            samples.append(FakeMediaBackend.sample(at: Double(index) / fps, kind: .black))
            index += 1
        }
        return ExportMeasurement.measure(
            name: name,
            samples: samples,
            frameRate: fps,
            settings: .default
        )
    }

    /// 120s tape, 4s blank: 116s of picture is 3480 frames, split in two files.
    private func exactExports() -> [ExportMeasurement] {
        let first = measurement("a.mp4", leadingBlank: 10, picture: 1740, trailingBlank: 5)
        let second = measurement("b.mp4", picture: 1740)
        return [first, second]
    }

    private func evaluate(
        automatic: [Double],
        suggested: [Double] = [],
        exports: [ExportMeasurement]? = nil
    ) -> EvaluationReport {
        Evaluation.evaluate(
            truth: truth(),
            automaticCuts: automatic,
            suggestedCuts: suggested,
            exports: exports
        )
    }

    // MARK: - Boundaries

    func testRunMatchingTruthPassesWithEveryMeasureZero() {
        let report = evaluate(automatic: [62, 90.3], exports: exactExports())

        XCTAssertEqual(report.missedCount, 0)
        XCTAssertEqual(report.falseCuts.count, 0)
        XCTAssertEqual(report.export?.lostFrames, 0)
        XCTAssertEqual(report.export?.blankOverTolerance.count, 0)
        XCTAssertEqual(report.foundByAutomaticCount, 2)
        XCTAssertEqual(report.foundBySuggestionCount, 0)
        XCTAssertTrue(report.passes)
    }

    func testGapWithNoCutNearItIsMissed() {
        let report = evaluate(automatic: [90])
        XCTAssertEqual(report.missedCount, 1)
        XCTAssertFalse(report.passes)
    }

    func testGapMatchedOnlyBySuggestionIsFoundAndListedSeparately() {
        let report = evaluate(automatic: [90], suggested: [62])

        XCTAssertEqual(report.missedCount, 0)
        XCTAssertEqual(report.foundByAutomaticCount, 1)
        XCTAssertEqual(report.foundBySuggestionCount, 1)
        let suggestedOnly = report.boundaries.filter { $0.finding == .foundBySuggestion }
        XCTAssertEqual(suggestedOnly.count, 1)
        XCTAssertTrue(suggestedOnly[0].label.contains("gap"))
        XCTAssertTrue(report.passes)
    }

    func testAutomaticCutInsideMarkedDarkSceneIsFalse() {
        let report = evaluate(automatic: [62, 90, 32])

        XCTAssertEqual(report.falseCuts.count, 1)
        XCTAssertEqual(report.falseCuts[0].time, 32, accuracy: 1e-9)
        XCTAssertTrue(report.falseCuts[0].reason.contains("dark scene"))
        XCTAssertFalse(report.passes)
    }

    func testAutomaticCutMatchingNothingIsFalse() {
        let report = evaluate(automatic: [62, 90, 10])
        XCTAssertEqual(report.falseCuts.count, 1)
        XCTAssertFalse(report.passes)
    }

    func testInstantBoundaryNeedsACutWithinOneSecond() {
        let near = evaluate(automatic: [62, 90.9])
        XCTAssertEqual(near.missedCount, 0)

        let far = evaluate(automatic: [62], suggested: [91.2])
        XCTAssertEqual(far.missedCount, 1)
    }

    // MARK: - Export

    func testExportMissingTenFramesReportsTenLostFrames() {
        let first = measurement("a.mp4", leadingBlank: 10, picture: 1740, trailingBlank: 5)
        let second = measurement("b.mp4", picture: 1730)
        let report = evaluate(automatic: [62, 90], exports: [first, second])

        XCTAssertEqual(report.export?.lostFrames, 10)
        XCTAssertFalse(report.passes)
    }

    func testLeadingBlankOfEightTenthsOfASecondFailsTheEndTolerance() {
        let first = measurement("a.mp4", leadingBlank: 24, picture: 1740)
        let second = measurement("b.mp4", picture: 1740)
        let report = evaluate(automatic: [62, 90], exports: [first, second])

        XCTAssertEqual(report.export?.lostFrames, 0)
        XCTAssertEqual(report.export?.blankOverTolerance.count, 1)
        XCTAssertEqual(report.export?.worstBlank ?? 0, 0.8, accuracy: 1e-9)
        XCTAssertFalse(report.passes)
    }

    func testHalfASecondOfBlankIsWithinTolerance() {
        let first = measurement("a.mp4", leadingBlank: 15, picture: 1740, trailingBlank: 15)
        let second = measurement("b.mp4", picture: 1740)
        let report = evaluate(automatic: [62, 90], exports: [first, second])
        XCTAssertTrue(report.passes)
    }

    func testDarkStretchInsideAFileIsStillPicture() {
        var samples: [FrameSample] = []
        for index in 0..<100 {
            let kind: FrameClass = (40..<60).contains(index) ? .black : .content
            samples.append(FakeMediaBackend.sample(at: Double(index) / fps, kind: kind))
        }
        let result = ExportMeasurement.measure(name: "x.mp4", samples: samples, frameRate: fps, settings: .default)
        XCTAssertEqual(result.pictureFrames, 100)
        XCTAssertEqual(result.leadingBlankFrames, 0)
        XCTAssertEqual(result.trailingBlankFrames, 0)
    }

    func testFileWithNoPictureIsAllLeadingBlank() {
        let result = measurement("x.mp4", leadingBlank: 40, picture: 0)
        XCTAssertEqual(result.pictureFrames, 0)
        XCTAssertEqual(result.leadingBlankFrames, 40)
    }

    func testWithoutExportsOnlyBoundariesAreScored() {
        let report = evaluate(automatic: [62, 90])
        XCTAssertNil(report.export)
        XCTAssertTrue(report.passes)
    }

    // MARK: - Truth file

    func testExampleFromTheGuideParses() throws {
        let json = """
        {
          "source": "Tape 08.mp4",
          "duration": 3600,
          "gaps": [
            { "start": 0, "end": 6.5, "kind": "black" },
            { "start": 612.4, "end": 616.9, "kind": "snow" },
            { "start": 1500.0, "end": 1503.2, "kind": "blue" }
          ],
          "boundaries": [2210.5],
          "notBoundaries": [
            { "start": 1810.0, "end": 1816.0, "note": "birthday candles" }
          ]
        }
        """
        let parsed = try TruthFile.parse(Data(json.utf8))
        XCTAssertEqual(parsed.source, "Tape 08.mp4")
        XCTAssertEqual(parsed.gaps.count, 3)
        XCTAssertEqual(parsed.gaps[2].kind, .blue)
        XCTAssertEqual(parsed.boundaries, [2210.5])
        XCTAssertEqual(parsed.notBoundaries[0].note, "birthday candles")
    }

    private func assertRejected(_ json: String, naming field: String, file: StaticString = #filePath, line: UInt = #line) {
        do {
            _ = try TruthFile.parse(Data(json.utf8))
            XCTFail("Expected the truth file to be rejected", file: file, line: line)
        } catch let error as TruthFileError {
            let text = error.localizedDescription
            XCTAssertTrue(text.contains(field), "\"\(text)\" does not name \(field)", file: file, line: line)
        } catch {
            XCTFail("Unexpected error \(error)", file: file, line: line)
        }
    }

    func testMalformedTruthFilesNameTheOffendingField() {
        assertRejected("{ not json", naming: "not valid JSON")
        assertRejected("[1, 2]", naming: "top level")
        assertRejected("{}", naming: "duration")
        assertRejected("{\"duration\": \"long\"}", naming: "duration")
        assertRejected(
            "{\"duration\": 100, \"gaps\": [{\"start\": 1, \"end\": 2, \"kind\": \"black\"}, {\"start\": 5, \"kind\": \"snow\"}]}",
            naming: "gaps[1].end"
        )
        assertRejected(
            "{\"duration\": 100, \"gaps\": [{\"start\": 1, \"end\": 2, \"kind\": \"red\"}]}",
            naming: "gaps[0].kind"
        )
        assertRejected(
            "{\"duration\": 100, \"gaps\": [{\"start\": 5, \"end\": 2, \"kind\": \"black\"}]}",
            naming: "gaps[0].end"
        )
        assertRejected("{\"duration\": 100, \"boundaries\": [10, 200]}", naming: "boundaries[1]")
        assertRejected("{\"duration\": 100, \"gap\": []}", naming: "gap")
        assertRejected(
            "{\"duration\": 100, \"notBoundaries\": [{\"start\": 1}]}",
            naming: "notBoundaries[0].end"
        )
    }

    func testOverlappingGapsAreRejected() {
        assertRejected(
            "{\"duration\": 100, \"gaps\": [{\"start\": 1, \"end\": 5, \"kind\": \"black\"}, {\"start\": 4, \"end\": 8, \"kind\": \"black\"}]}",
            naming: "gaps[1].start"
        )
    }

    // MARK: - Through the pipeline

    func testScriptedTapeAndItsTruthPass() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vhs-eval-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("tape.mp4")
        try Data("source".utf8).write(to: url)

        let stretches = [FakeMediaBackend.Stretch(60, 64, .black)]
        let backend = FakeMediaBackend(duration: 120, stretches: stretches, hasAudio: true)
        let pipeline = SplitterPipeline(
            backend: backend,
            cache: AnalysisCache(directory: directory.appendingPathComponent("cache"))
        )
        var settings = PipelineSettings.default
        settings.useCache = false
        let analysis = try await pipeline.analyse(url: url, settings: settings)

        let scripted = TruthFile(
            duration: 120,
            gaps: [TruthGap(start: 60, end: 64, kind: .black)]
        )
        let cuts = Evaluation.cuts(of: analysis, settings: settings.detection)
        let report = Evaluation.evaluate(
            truth: scripted,
            automaticCuts: cuts.automatic,
            suggestedCuts: cuts.suggested
        )

        XCTAssertEqual(report.foundByAutomaticCount, 1)
        XCTAssertTrue(report.passes)
    }
}
