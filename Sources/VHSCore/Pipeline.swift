import Foundation

public struct PipelineSettings: Sendable {
    public var sampling: SamplingSettings
    public var detection: DetectionSettings
    public var numericOrder: NumericDateOrder
    /// Fraction of frame height searched for the timestamp.
    public var bottomStripFraction: Double
    /// Spacing of the whole-tape timestamp sweep used for clock-jump detection.
    public var clockSweepInterval: Double
    /// Frames recognised per segment when working out its date.
    public var ocrFramesPerSegment: Int
    /// Phrases repeated across every file in a collection — `Home Movies` —
    /// which carry no information and should not become event names.
    public var ignoredFilenamePhrases: [String]
    public var useCache: Bool

    public static let `default` = PipelineSettings(
        sampling: .default,
        detection: .default,
        numericOrder: .monthDayYear,
        bottomStripFraction: 0.22,
        clockSweepInterval: 30,
        ocrFramesPerSegment: 16,
        ignoredFilenamePhrases: FilenameParser.defaultIgnoredPhrases,
        useCache: true
    )

    public init(
        sampling: SamplingSettings,
        detection: DetectionSettings,
        numericOrder: NumericDateOrder,
        bottomStripFraction: Double,
        clockSweepInterval: Double,
        ocrFramesPerSegment: Int,
        ignoredFilenamePhrases: [String] = FilenameParser.defaultIgnoredPhrases,
        useCache: Bool
    ) {
        self.sampling = sampling
        self.detection = detection
        self.numericOrder = numericOrder
        self.bottomStripFraction = bottomStripFraction
        self.clockSweepInterval = clockSweepInterval
        self.ocrFramesPerSegment = ocrFramesPerSegment
        self.ignoredFilenamePhrases = ignoredFilenamePhrases
        self.useCache = useCache
    }
}

public enum PipelineStage: String, Sendable {
    case probing
    case sampling
    case scanningTimestamps
    case detecting
    case readingDates
    case exporting
}

public struct PipelineProgress: Sendable {
    public var stage: PipelineStage
    public var fraction: Double
    public var detail: String?

    public init(stage: PipelineStage, fraction: Double, detail: String? = nil) {
        self.stage = stage
        self.fraction = fraction
        self.detail = detail
    }
}

public struct ExportResult: Sendable {
    public var segment: Segment
    public var outputURL: URL
    public var succeeded: Bool
    public var errorDescription: String?
}

/// Ties the stages together: probe, sample, detect, date, export.
public struct SplitterPipeline: Sendable {

    private let backend: any MediaBackend
    private let cache: AnalysisCache

    public init(backend: any MediaBackend = AVFoundationBackend(), cache: AnalysisCache = AnalysisCache()) {
        self.backend = backend
        self.cache = cache
    }

    // MARK: - Analysis

    public func analyse(
        url: URL,
        settings: PipelineSettings = .default,
        progress: @Sendable @escaping (PipelineProgress) -> Void = { _ in }
    ) async throws -> TapeAnalysis {

        progress(PipelineProgress(stage: .probing, fraction: 0, detail: url.lastPathComponent))
        guard await backend.canOpen(url) else {
            throw VHSError.unreadableAsset(url, "\(backend.name) cannot read this container.")
        }
        let info = try await backend.probe(url)

        // Samples and the timestamp sweep are the only expensive work, so both
        // live behind the cache together.
        var samples: [FrameSample]
        var observations: [StampObservation]

        if settings.useCache, let cached = cache.load(for: url, settings: settings.sampling) {
            samples = cached.samples
            observations = cached.observations.map { StampObservation(time: $0.time, stamp: $0.stamp) }
            progress(PipelineProgress(stage: .sampling, fraction: 1, detail: "cached"))
        } else {
            progress(PipelineProgress(stage: .sampling, fraction: 0, detail: nil))
            samples = try await backend.sampleFrames(
                url: url,
                info: info,
                settings: settings.sampling,
                progress: { fraction in
                    progress(PipelineProgress(stage: .sampling, fraction: fraction, detail: nil))
                }
            )

            progress(PipelineProgress(stage: .scanningTimestamps, fraction: 0, detail: nil))
            observations = try await sweepTimestamps(url: url, info: info, settings: settings)
            progress(PipelineProgress(stage: .scanningTimestamps, fraction: 1, detail: nil))

            if settings.useCache {
                cache.store(
                    AnalysisCache.Entry(
                        samples: samples,
                        info: info,
                        observations: observations.map {
                            AnalysisCache.CachedObservation(time: $0.time, stamp: $0.stamp)
                        },
                        samplingSettings: settings.sampling
                    ),
                    for: url,
                    settings: settings.sampling
                )
            }
        }

        // Parsed before detection, not after, because the label's date span
        // filters out impossible readings — and a bad reading left in would
        // manufacture a clock-jump boundary that splits the tape at random.
        let parsedName = FilenameParser.parse(
            url,
            numericOrder: settings.numericOrder,
            ignoredPhrases: settings.ignoredFilenamePhrases
        )
        let credible = DateResolver.plausible(observations, within: parsedName.range)

        progress(PipelineProgress(stage: .detecting, fraction: 0, detail: nil))
        let clockBoundaries = DateResolver.clockBoundaries(
            from: credible,
            toleranceMinutes: settings.detection.clockJumpToleranceMinutes
        )
        let gaps = GapDetector.findGaps(
            in: samples,
            settings: settings.detection,
            duration: info.duration
        )
        let holes = GapDetector.findHoles(
            in: samples,
            duration: info.duration,
            settings: settings.detection
        )
        let clockCuts: [SuggestedCut] = clockBoundaries.map { SuggestedCut(time: $0, reason: .clockJump) }
        var segments = GapDetector.partition(
            gaps: gaps,
            duration: info.duration,
            acceptedCuts: clockCuts,
            settings: settings.detection
        )
        progress(PipelineProgress(stage: .detecting, fraction: 1, detail: "\(segments.count) segments"))

        progress(PipelineProgress(stage: .readingDates, fraction: 0, detail: nil))
        segments = try await assignDates(
            to: segments,
            url: url,
            sweepObservations: observations,
            parsedName: parsedName,
            settings: settings,
            progress: { fraction in
                progress(PipelineProgress(stage: .readingDates, fraction: fraction, detail: nil))
            }
        )

        return TapeAnalysis(
            sourceURL: url,
            info: info,
            samples: samples,
            segments: segments,
            tapeNumber: parsedName.tapeNumber,
            dateRange: parsedName.range,
            gaps: gaps,
            holes: holes
        )
    }

    private func sweepTimestamps(
        url: URL,
        info: MediaInfo,
        settings: PipelineSettings
    ) async throws -> [StampObservation] {
        let times = OCRSampling.sweepTimes(
            duration: info.duration,
            intervalSeconds: settings.clockSweepInterval
        )
        guard !times.isEmpty else { return [] }
        let frames = try await backend.ocrFrames(
            url: url,
            at: times,
            bottomStripFraction: settings.bottomStripFraction
        )
        return await BurnInReader(numericOrder: settings.numericOrder).read(frames: frames)
    }

    private func assignDates(
        to segments: [Segment],
        url: URL,
        sweepObservations: [StampObservation],
        parsedName: ParsedFilename,
        settings: PipelineSettings,
        progress: @Sendable @escaping (Double) -> Void
    ) async throws -> [Segment] {
        guard !segments.isEmpty else { return segments }

        let reader = BurnInReader(numericOrder: settings.numericOrder)
        var updated: [Segment] = []

        for (index, segment) in segments.enumerated() {
            // Anything the whole-tape sweep already saw inside this segment is
            // free evidence — no need to decode those frames twice.
            let inherited = sweepObservations.filter {
                $0.time >= segment.start && $0.time <= segment.end
            }

            var observations = inherited
            let targetTimes = OCRSampling.times(
                for: segment,
                frameCount: settings.ocrFramesPerSegment
            )
            if !targetTimes.isEmpty {
                let frames = try await backend.ocrFrames(
                    url: url,
                    at: targetTimes,
                    bottomStripFraction: settings.bottomStripFraction
                )
                observations.append(contentsOf: await reader.read(frames: frames))
            }

            var copy = segment
            copy.date = DateResolver.resolve(
                observations: observations,
                filenameRange: parsedName.range
            )
            updated.append(copy)

            progress(Double(index + 1) / Double(segments.count))
        }

        return updated
    }

    // MARK: - Export

    public func export(
        analysis: TapeAnalysis,
        to directory: URL,
        namer: SegmentNamer = SegmentNamer(),
        maximumConcurrent: Int = 3,
        progress: @Sendable @escaping (PipelineProgress) -> Void = { _ in }
    ) async throws -> [ExportResult] {

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let segments = analysis.segments.filter(\.isEnabled)
        guard !segments.isEmpty else { return [] }

        let names = namer.outputFilenames(for: analysis, in: directory)

        let counter = ProgressCounter(total: segments.count) { fraction in
            progress(PipelineProgress(stage: .exporting, fraction: fraction, detail: nil))
        }

        // Passthrough export is copying bytes, so this is disk-bound. A few
        // at a time helps; more than that just makes the drive seek.
        let limit = max(1, min(maximumConcurrent, segments.count))
        var results: [ExportResult] = []

        for batchStart in stride(from: 0, to: segments.count, by: limit) {
            let batchEnd = min(batchStart + limit, segments.count)
            let batch = try await withThrowingTaskGroup(of: ExportResult.self) { group in
                for index in batchStart..<batchEnd {
                    let segment = segments[index]
                    let output = directory.appendingPathComponent(names[index])
                    group.addTask {
                        do {
                            try await backend.exportSegment(
                                url: analysis.sourceURL,
                                start: segment.start,
                                end: segment.end,
                                to: output
                            )
                            await counter.increment()
                            return ExportResult(segment: segment, outputURL: output, succeeded: true)
                        } catch {
                            await counter.increment()
                            return ExportResult(
                                segment: segment,
                                outputURL: output,
                                succeeded: false,
                                errorDescription: error.localizedDescription
                            )
                        }
                    }
                }
                var collected: [ExportResult] = []
                for try await result in group { collected.append(result) }
                return collected
            }
            results.append(contentsOf: batch)
        }

        try writeManifest(for: analysis, results: results, to: directory)
        return results
    }

    /// A sidecar record of what came from where — source timecodes, the date
    /// and how it was arrived at, the clock if one was legible. Keeps the
    /// filenames readable without throwing away the detail.
    private func writeManifest(
        for analysis: TapeAnalysis,
        results: [ExportResult],
        to directory: URL
    ) throws {
        var rows = [
            "output,source,tape_number,label_span,start_seconds,end_seconds,duration_seconds,date,time,date_source,confidence,start_reason,end_reason,status",
        ]

        for result in results {
            let segment = result.segment
            let stamp = segment.date?.stamp
            // Each value is named and typed on its own line: one large array
            // literal of mixed optional expressions is too slow to type-check.
            let seconds: (Double) -> String = { String(format: "%.3f", $0) }
            var time = ""
            if let stamp, let hour = stamp.hour {
                time = String(format: "%02d:%02d", hour, stamp.minute ?? 0)
            }
            var confidence = ""
            if let date = segment.date {
                confidence = String(format: "%.2f", date.confidence)
            }
            let status: String = result.succeeded
                ? "ok"
                : "failed: \(result.errorDescription ?? "unknown")"

            var fields: [String] = []
            fields.append(result.outputURL.lastPathComponent)
            fields.append(analysis.sourceURL.lastPathComponent)
            fields.append(analysis.tapeNumber ?? "")
            // Kept alongside every row: it is what any burned-in reading
            // was checked against, so a wrong label explains a wrong date.
            fields.append(analysis.dateRange?.label ?? "")
            fields.append(seconds(segment.start))
            fields.append(seconds(segment.end))
            fields.append(seconds(segment.duration))
            fields.append(stamp?.isoDate ?? "")
            fields.append(time)
            fields.append(segment.date?.source.rawValue ?? "")
            fields.append(confidence)
            fields.append(segment.startReason.rawValue)
            fields.append(segment.endReason.rawValue)
            fields.append(status)
            rows.append(fields.map(csvEscaped).joined(separator: ","))
        }

        let manifest = directory.appendingPathComponent(
            "\(analysis.sourceURL.deletingPathExtension().lastPathComponent)-manifest.csv"
        )
        try rows.joined(separator: "\n").appending("\n").write(to: manifest, atomically: true, encoding: .utf8)
    }

    private func csvEscaped(_ field: String) -> String {
        guard field.contains(",") || field.contains("\"") || field.contains("\n") else { return field }
        return "\"\(field.replacingOccurrences(of: "\"", with: "\"\""))\""
    }
}
