import XCTest
@testable import VHSCore

final class PipelineTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vhs-pipeline-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Helpers

    private func sourceURL() throws -> URL {
        let url = directory.appendingPathComponent("tape.mp4")
        try Data("source".utf8).write(to: url)
        return url
    }

    private func pipeline(_ backend: FakeMediaBackend) -> SplitterPipeline {
        SplitterPipeline(
            backend: backend,
            cache: AnalysisCache(directory: directory.appendingPathComponent("cache"))
        )
    }

    private func uncachedSettings() -> PipelineSettings {
        var settings = PipelineSettings.default
        settings.useCache = false
        return settings
    }

    private func analyse(
        _ backend: FakeMediaBackend,
        settings: PipelineSettings? = nil
    ) async throws -> TapeAnalysis {
        let url = try sourceURL()
        let resolved = settings ?? uncachedSettings()
        return try await pipeline(backend).analyse(url: url, settings: resolved)
    }

    /// A tape with no blank stretch at all, whose only witness to a second
    /// recording is the burned-in clock: the 5th until 20 seconds, the 6th
    /// from 70 seconds. The readings are fed in through the cache.
    private func analyseClockJumpTape(applying: Bool) async throws -> TapeAnalysis {
        let url = try sourceURL()
        let backend = FakeMediaBackend(duration: 100)
        let sampling = SamplingSettings.default
        let info = try await backend.probe(url)
        let samples = try await backend.sampleFrames(
            url: url,
            info: info,
            settings: sampling,
            progress: { _ in }
        )

        let fifth = BurnInStamp(year: 1992, month: 4, day: 5, hour: 10, minute: 0)
        let fifthLater = BurnInStamp(year: 1992, month: 4, day: 5, hour: 10, minute: 1)
        let sixth = BurnInStamp(year: 1992, month: 4, day: 6, hour: 9, minute: 0)
        let sixthLater = BurnInStamp(year: 1992, month: 4, day: 6, hour: 9, minute: 1)
        var observations: [AnalysisCache.CachedObservation] = []
        observations.append(AnalysisCache.CachedObservation(time: 10, stamp: fifth))
        observations.append(AnalysisCache.CachedObservation(time: 20, stamp: fifthLater))
        observations.append(AnalysisCache.CachedObservation(time: 70, stamp: sixth))
        observations.append(AnalysisCache.CachedObservation(time: 80, stamp: sixthLater))

        var settings = PipelineSettings.default
        let samplesEntry = AnalysisCache.SamplesEntry(
            samples: samples,
            info: info,
            samplingSettings: sampling
        )
        let readingSettings = AnalysisCache.ReadingSettings(
            numericOrder: settings.numericOrder,
            sweepInterval: settings.clockSweepInterval,
            bottomStripFraction: settings.bottomStripFraction
        )
        let readingsEntry = AnalysisCache.ReadingsEntry(
            observations: observations,
            readingSettings: readingSettings
        )
        let cache = AnalysisCache(directory: directory.appendingPathComponent("cache"))
        cache.storeSamples(samplesEntry, for: url, settings: sampling)
        cache.storeReadings(readingsEntry, for: url, sampling: sampling, reading: readingSettings)

        settings.useCache = true
        settings.applySuggestions = applying
        return try await SplitterPipeline(backend: backend, cache: cache).analyse(url: url, settings: settings)
    }

    // MARK: - Gaps

    func testFourSecondSilentBlackGapIsOneAutomaticCut() async throws {
        // Black is cut automatically only together with silent audio.
        let backend = FakeMediaBackend(
            duration: 120,
            stretches: [FakeMediaBackend.Stretch(60, 64, .black)],
            hasAudio: true
        )
        let analysis = try await analyse(backend)

        XCTAssertEqual(analysis.segments.count, 2)
        XCTAssertTrue(analysis.suggestedCuts.isEmpty)
        XCTAssertEqual(analysis.gaps.count, 1)
        XCTAssertEqual(analysis.segments[0].endReason, .blackGap)
        XCTAssertEqual(analysis.segments[1].startReason, .blackGap)
        XCTAssertTrue(analysis.ledger.check().isClean)
    }

    func testOneSecondGapIsOneSuggestedCut() async throws {
        // Silent audio, so the only thing against a cut is the length.
        let backend = FakeMediaBackend(
            duration: 120,
            stretches: [FakeMediaBackend.Stretch(60, 61, .black)],
            hasAudio: true
        )
        let analysis = try await analyse(backend)

        XCTAssertEqual(analysis.segments.count, 1)
        XCTAssertEqual(analysis.suggestedCuts.count, 1)
        let cut = try XCTUnwrap(analysis.suggestedCuts.first)
        XCTAssertEqual(cut.reason, .blackGap)
        XCTAssertEqual(cut.time, 60.5, accuracy: 0.2)
        XCTAssertTrue(cut.detail.contains("at least"), cut.detail)
        XCTAssertTrue(analysis.ledger.check().isClean)
    }

    func testBlackGapWithSoundIsOneSuggestedCut() async throws {
        // Three seconds of black with the audio carrying on: a dark scene or
        // a lens cap, not a boundary.
        let backend = FakeMediaBackend(
            duration: 120,
            stretches: [FakeMediaBackend.Stretch(60, 63, .black, loud: true)],
            hasAudio: true
        )
        let analysis = try await analyse(backend)

        XCTAssertEqual(analysis.segments.count, 1)
        XCTAssertEqual(analysis.suggestedCuts.count, 1)
        let cut = try XCTUnwrap(analysis.suggestedCuts.first)
        XCTAssertEqual(cut.reason, .blackGap)
        XCTAssertTrue(cut.detail.contains("sound"), cut.detail)
        XCTAssertEqual(analysis.gaps.first?.audio, .sound)
        XCTAssertTrue(analysis.ledger.check().isClean)
    }

    func testBlackGapWithSilenceIsOneAutomaticCut() async throws {
        let backend = FakeMediaBackend(
            duration: 120,
            stretches: [FakeMediaBackend.Stretch(60, 63, .black, loud: false)],
            hasAudio: true
        )
        let analysis = try await analyse(backend)

        XCTAssertEqual(analysis.segments.count, 2)
        XCTAssertTrue(analysis.suggestedCuts.isEmpty)
        XCTAssertEqual(analysis.gaps.first?.audio, .silent)
        XCTAssertTrue(analysis.ledger.check().isClean)
    }

    func testBlackGapOnATapeWithNoAudioTrackIsOneSuggestedCut() async throws {
        let backend = FakeMediaBackend(duration: 120, stretches: [
            FakeMediaBackend.Stretch(60, 64, .black),
        ])
        let analysis = try await analyse(backend)

        XCTAssertEqual(analysis.segments.count, 1)
        XCTAssertEqual(analysis.suggestedCuts.count, 1)
        XCTAssertEqual(analysis.gaps.first?.audio, .unknown)
        let cut = try XCTUnwrap(analysis.suggestedCuts.first)
        XCTAssertTrue(cut.detail.contains("no audio"), cut.detail)
        XCTAssertTrue(analysis.ledger.check().isClean)
    }

    func testSnowGapIsAnAutomaticCutWhateverTheAudio() async throws {
        let backend = FakeMediaBackend(
            duration: 120,
            stretches: [FakeMediaBackend.Stretch(60, 63, .noise, loud: true)],
            hasAudio: true
        )
        let analysis = try await analyse(backend)

        XCTAssertEqual(analysis.segments.count, 2)
        XCTAssertTrue(analysis.suggestedCuts.isEmpty)
        XCTAssertEqual(analysis.segments[0].endReason, .noiseGap)
    }

    func testBlueGapIsAnAutomaticCutWithNoAudioTrack() async throws {
        let backend = FakeMediaBackend(duration: 120, stretches: [
            FakeMediaBackend.Stretch(60, 63, .flatColor),
        ])
        let analysis = try await analyse(backend)

        XCTAssertEqual(analysis.segments.count, 2)
        XCTAssertTrue(analysis.suggestedCuts.isEmpty)
        XCTAssertEqual(analysis.gaps.first?.kind, .flatColor)
        XCTAssertEqual(analysis.segments[0].endReason, .blueGap)
        XCTAssertEqual(analysis.segments[1].startReason, .blueGap)
        XCTAssertTrue(analysis.ledger.check().isClean)
    }

    func testApplyingSuggestionsCutsAShortGap() async throws {
        let backend = FakeMediaBackend(duration: 120, stretches: [
            FakeMediaBackend.Stretch(60, 61, .black),
        ])
        var settings = uncachedSettings()
        settings.applySuggestions = true
        let analysis = try await analyse(backend, settings: settings)

        XCTAssertEqual(analysis.segments.count, 2)
        XCTAssertTrue(analysis.suggestedCuts.isEmpty)
        XCTAssertTrue(analysis.ledger.check().isClean)
    }

    // MARK: - Clock jumps

    func testClockJumpWithNoGapIsOneSuggestedCut() async throws {
        let analysis = try await analyseClockJumpTape(applying: false)

        XCTAssertEqual(analysis.segments.count, 1)
        XCTAssertEqual(analysis.suggestedCuts.count, 1)
        let cut = try XCTUnwrap(analysis.suggestedCuts.first)
        XCTAssertEqual(cut.reason, .clockJump)
        XCTAssertEqual(cut.time, 45, accuracy: 0.001)
        XCTAssertTrue(cut.detail.contains("1992-04-05"))
        XCTAssertTrue(cut.detail.contains("1992-04-06"))
    }

    func testApplyingSuggestionsSplitsTheTapeAndRedatesEachSegment() async throws {
        let analysis = try await analyseClockJumpTape(applying: true)

        XCTAssertEqual(analysis.segments.count, 2)
        XCTAssertTrue(analysis.suggestedCuts.isEmpty)
        XCTAssertEqual(analysis.segments[0].end, 45, accuracy: 0.001)
        XCTAssertEqual(analysis.segments[0].endReason, .clockJump)
        XCTAssertEqual(analysis.segments[0].date?.stamp.isoDate, "1992-04-05")
        XCTAssertEqual(analysis.segments[1].date?.stamp.isoDate, "1992-04-06")
        XCTAssertTrue(analysis.ledger.check().isClean)
    }

    // MARK: - Edge refinement

    func testRefinedEdgeMovesFromCoarseSampleToDenseEdge() async throws {
        // The coarse grid sees this gap as 60.5 to 64.5; the frames say 60.3 to 64.3.
        let backend = FakeMediaBackend(
            duration: 120,
            stretches: [FakeMediaBackend.Stretch(60.3, 64.3, .black)],
            hasAudio: true
        )
        let analysis = try await analyse(backend)

        let gap = try XCTUnwrap(analysis.gaps.first)
        XCTAssertEqual(gap.start, 60.3, accuracy: 0.02)
        XCTAssertEqual(gap.end, 64.3, accuracy: 0.02)
        XCTAssertEqual(analysis.segments.count, 2)
    }

    func testBlankDenseWindowKeepsTheCoarseEdge() async throws {
        let backend = FakeMediaBackend(
            duration: 120,
            stretches: [FakeMediaBackend.Stretch(60.3, 64.3, .black)],
            denseAlwaysBlank: true
        )
        let analysis = try await analyse(backend)

        let gap = try XCTUnwrap(analysis.gaps.first)
        XCTAssertEqual(gap.start, 60.5, accuracy: 1e-6)
        XCTAssertEqual(gap.end, 64.5, accuracy: 1e-6)
    }

    func testPictureBackBeforeTheLastBlankSampleIsNotBookedAsBlank() async throws {
        // The coarse frames really come from half a second earlier than their
        // stated times, so the coarse grid still calls 64.5 blank although
        // picture came back at 64.1. The end-edge window opens at 64.25, and
        // its first frame is already picture.
        var backend = FakeMediaBackend(
            duration: 120,
            stretches: [FakeMediaBackend.Stretch(60.3, 64.1, .black)]
        )
        backend.coarseLookOffset = -0.5
        let analysis = try await analyse(backend)

        let gap = try XCTUnwrap(analysis.gaps.first)
        XCTAssertLessThanOrEqual(gap.end, 64.25 + 1e-6)
        XCTAssertGreaterThan(gap.end, gap.start)
    }

    // MARK: - Ledger

    func testLedgerHoleIsReported() async throws {
        let backend = FakeMediaBackend(
            duration: 120,
            stretches: [FakeMediaBackend.Stretch(60, 64, .black)],
            hasAudio: true
        )
        var analysis = try await analyse(backend)
        XCTAssertTrue(analysis.ledger.check().isClean)

        // A segment lost from the account leaves its time unexplained.
        analysis.segments.removeLast()
        let report = analysis.ledger.check()
        XCTAssertFalse(report.isClean)
        let hole = try XCTUnwrap(report.uncovered.last)
        XCTAssertEqual(hole.end, 120, accuracy: 1e-6)
        XCTAssertGreaterThan(hole.duration, 50)
    }

    // MARK: - Dates after review edits

    func testAnalysisKeepsTheReadingsItDatedFrom() async throws {
        let analysis = try await analyseClockJumpTape(applying: false)
        XCTAssertEqual(analysis.observations.count, 4)
    }

    func testSegmentsMadeByAnEditAreDatedFromTheReadingsAlreadyTaken() async throws {
        let analysis = try await analyseClockJumpTape(applying: false)
        let edited = TapeEditor.apply([.acceptSuggestion(at: 45)], to: analysis)

        // The edit changed both segments' edges, so neither has a date yet.
        XCTAssertEqual(edited.analysis.segments.count, 2)
        XCTAssertNil(edited.analysis.segments[0].date)
        XCTAssertNil(edited.analysis.segments[1].date)

        let dated = edited.analysis.datingUndatedSegments()
        XCTAssertEqual(dated.segments[0].date?.stamp.isoDate, "1992-04-05")
        XCTAssertEqual(dated.segments[1].date?.stamp.isoDate, "1992-04-06")
        XCTAssertEqual(dated.segments[0].date?.source, .burnIn)
        XCTAssertTrue(dated.ledger.check().isClean)
    }

    func testASegmentTheReadingsDoNotSupportStaysUndated() async throws {
        var analysis = try await analyseClockJumpTape(applying: false)
        // Only one reading falls in the second half, and one is not enough.
        analysis.observations = analysis.observations.filter { $0.time != 80 }
        let edited = TapeEditor.apply([.acceptSuggestion(at: 45)], to: analysis)

        let dated = edited.analysis.datingUndatedSegments()
        XCTAssertEqual(dated.segments[0].date?.stamp.isoDate, "1992-04-05")
        XCTAssertNil(dated.segments[1].date)
    }

    func testASegmentThatAlreadyHasADateKeepsIt() async throws {
        var analysis = try await analyseClockJumpTape(applying: true)
        let before = analysis.segments[0].date
        XCTAssertNotNil(before)
        analysis.observations = []
        XCTAssertEqual(analysis.datingUndatedSegments().segments[0].date, before)
    }
}
