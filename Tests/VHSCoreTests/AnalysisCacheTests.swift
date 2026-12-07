import XCTest
@testable import VHSCore

final class AnalysisCacheTests: XCTestCase {

    private var directory: URL!
    private var cacheDirectory: URL!
    private var source: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vhs-cache-\(UUID().uuidString)", isDirectory: true)
        cacheDirectory = directory.appendingPathComponent("cache", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        source = directory.appendingPathComponent("tape.mp4")
        try Data("source".utf8).write(to: source)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Helpers

    private func makeCache() -> AnalysisCache {
        AnalysisCache(directory: cacheDirectory)
    }

    private func makeInfo() -> MediaInfo {
        MediaInfo(
            duration: 60,
            videoCodec: "avc1",
            width: 640,
            height: 480,
            nominalFrameRate: 30,
            hasAudio: true,
            passthroughFileExtension: "mp4"
        )
    }

    private func makeSamplesEntry(version: Int = AnalysisCache.currentFormatVersion) -> AnalysisCache.SamplesEntry {
        var samples: [FrameSample] = []
        samples.append(FrameSample(time: 0, meanLuma: 0.4, stdDevLuma: 0.15, temporalDelta: 0.05))
        samples.append(FrameSample(time: 0.5, meanLuma: 0.4, stdDevLuma: 0.15, temporalDelta: 0.05))
        return AnalysisCache.SamplesEntry(
            samples: samples,
            info: makeInfo(),
            samplingSettings: .default,
            formatVersion: version
        )
    }

    private func makeReadings(
        order: NumericDateOrder = .monthDayYear,
        interval: Double = 30,
        fraction: Double = 0.22
    ) -> AnalysisCache.ReadingSettings {
        AnalysisCache.ReadingSettings(
            numericOrder: order,
            sweepInterval: interval,
            bottomStripFraction: fraction
        )
    }

    private func makeReadingsEntry(
        _ settings: AnalysisCache.ReadingSettings,
        version: Int = AnalysisCache.currentFormatVersion
    ) -> AnalysisCache.ReadingsEntry {
        let stamp = BurnInStamp(year: 1992, month: 4, day: 5, hour: 10, minute: 0)
        var observations: [AnalysisCache.CachedObservation] = []
        observations.append(AnalysisCache.CachedObservation(time: 10, stamp: stamp))
        return AnalysisCache.ReadingsEntry(
            observations: observations,
            readingSettings: settings,
            formatVersion: version
        )
    }

    private func storeBoth(_ cache: AnalysisCache) {
        let readings = makeReadings()
        cache.storeSamples(makeSamplesEntry(), for: source, settings: .default)
        cache.storeReadings(
            makeReadingsEntry(readings),
            for: source,
            sampling: .default,
            reading: readings
        )
    }

    private func entryFiles(prefix: String) throws -> [URL] {
        let all = try FileManager.default.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: nil
        )
        return all.filter { $0.lastPathComponent.hasPrefix(prefix) }
    }

    // MARK: - Tests

    func testSamplesAloneNeverProduceReadings() {
        let cache = makeCache()
        cache.storeSamples(makeSamplesEntry(), for: source, settings: .default)

        XCTAssertNotNil(cache.loadSamples(for: source, settings: .default))
        let readings = cache.loadReadings(for: source, sampling: .default, reading: makeReadings())
        XCTAssertNil(readings)
    }

    func testBothEntriesRoundTrip() {
        let cache = makeCache()
        storeBoth(cache)

        let samples = cache.loadSamples(for: source, settings: .default)
        XCTAssertEqual(samples?.samples.count, 2)
        let readings = cache.loadReadings(for: source, sampling: .default, reading: makeReadings())
        XCTAssertEqual(readings?.observations.count, 1)
    }

    func testChangingNumericOrderMissesReadingsOnly() {
        let cache = makeCache()
        storeBoth(cache)

        let changed = makeReadings(order: .dayMonthYear)
        XCTAssertNil(cache.loadReadings(for: source, sampling: .default, reading: changed))
        XCTAssertNotNil(cache.loadSamples(for: source, settings: .default))
    }

    func testChangingSweepIntervalMissesReadingsOnly() {
        let cache = makeCache()
        storeBoth(cache)

        let changed = makeReadings(interval: 10)
        XCTAssertNil(cache.loadReadings(for: source, sampling: .default, reading: changed))
        XCTAssertNotNil(cache.loadSamples(for: source, settings: .default))
    }

    func testChangingStripFractionMissesReadingsOnly() {
        let cache = makeCache()
        storeBoth(cache)

        let changed = makeReadings(fraction: 0.3)
        XCTAssertNil(cache.loadReadings(for: source, sampling: .default, reading: changed))
        XCTAssertNotNil(cache.loadSamples(for: source, settings: .default))
    }

    func testChangingSamplingSettingsMissesSamples() {
        let cache = makeCache()
        storeBoth(cache)

        var other = SamplingSettings.default
        other.samplesPerSecond = 4
        XCTAssertNil(cache.loadSamples(for: source, settings: other))
    }

    func testOlderFormatVersionIsNotLoaded() {
        let cache = makeCache()
        let readings = makeReadings()
        let older = AnalysisCache.currentFormatVersion - 1
        cache.storeSamples(makeSamplesEntry(version: older), for: source, settings: .default)
        cache.storeReadings(
            makeReadingsEntry(readings, version: older),
            for: source,
            sampling: .default,
            reading: readings
        )

        XCTAssertNil(cache.loadSamples(for: source, settings: .default))
        XCTAssertNil(cache.loadReadings(for: source, sampling: .default, reading: readings))
    }

    func testTruncatedEntryLoadsAsNothing() throws {
        let cache = makeCache()
        storeBoth(cache)

        for prefix in ["samples-", "readings-"] {
            let files = try entryFiles(prefix: prefix)
            XCTAssertEqual(files.count, 1)
            for file in files {
                let data = try Data(contentsOf: file)
                try data.prefix(data.count / 2).write(to: file)
            }
        }

        XCTAssertNil(cache.loadSamples(for: source, settings: .default))
        XCTAssertNil(cache.loadReadings(for: source, sampling: .default, reading: makeReadings()))
    }

    func testChangedSizeMissesBothEntries() throws {
        let cache = makeCache()
        storeBoth(cache)

        try Data("a longer source file".utf8).write(to: source)

        XCTAssertNil(cache.loadSamples(for: source, settings: .default))
        XCTAssertNil(cache.loadReadings(for: source, sampling: .default, reading: makeReadings()))
    }

    func testChangedModificationTimeMissesBothEntries() throws {
        let cache = makeCache()
        storeBoth(cache)

        let later = Date().addingTimeInterval(3600)
        try FileManager.default.setAttributes([.modificationDate: later], ofItemAtPath: source.path)

        XCTAssertNil(cache.loadSamples(for: source, settings: .default))
        XCTAssertNil(cache.loadReadings(for: source, sampling: .default, reading: makeReadings()))
    }

    func testWritesLeaveNoTemporaryFiles() throws {
        let cache = makeCache()
        storeBoth(cache)

        let names = try FileManager.default.contentsOfDirectory(atPath: cacheDirectory.path)
        XCTAssertEqual(names.count, 2)
        for name in names {
            XCTAssertTrue(name.hasSuffix(".json"), name)
        }
    }
}
