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
    /// Turns every suggested cut into a real one. Off by default: suggestions
    /// are for a person to decide on.
    public var applySuggestions: Bool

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
        useCache: Bool,
        applySuggestions: Bool = false
    ) {
        self.sampling = sampling
        self.detection = detection
        self.numericOrder = numericOrder
        self.bottomStripFraction = bottomStripFraction
        self.clockSweepInterval = clockSweepInterval
        self.ocrFramesPerSegment = ocrFramesPerSegment
        self.ignoredFilenamePhrases = ignoredFilenamePhrases
        self.useCache = useCache
        self.applySuggestions = applySuggestions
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
    /// What reopening the written file found. Nil when no file was written.
    public var verification: ExportCheck?
    /// Earlier footage the file also stores, because it begins on the
    /// keyframe before the cut. A player that honours the file's edit list
    /// does not show it; one that does not would.
    public var repeated: [TimeRange] = []

    /// How much footage is stored twice, in seconds.
    public var repeatedSeconds: Double {
        var total = 0.0
        for range in repeated { total += range.duration }
        return total
    }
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

        // Samples and the timestamp sweep are the only expensive work. Each
        // has its own cache entry, so having one never implies having the other.
        let samples: [FrameSample]
        let observations: [StampObservation]

        if settings.useCache, let cached = cache.loadSamples(for: url, settings: settings.sampling) {
            samples = cached.samples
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
            if settings.useCache {
                cache.storeSamples(
                    AnalysisCache.SamplesEntry(
                        samples: samples,
                        info: info,
                        samplingSettings: settings.sampling
                    ),
                    for: url,
                    settings: settings.sampling
                )
            }
        }

        let readingSettings = AnalysisCache.ReadingSettings(
            numericOrder: settings.numericOrder,
            sweepInterval: settings.clockSweepInterval,
            bottomStripFraction: settings.bottomStripFraction
        )
        if settings.useCache,
           let cached = cache.loadReadings(for: url, sampling: settings.sampling, reading: readingSettings) {
            observations = cached.observations.map { StampObservation(time: $0.time, stamp: $0.stamp) }
            progress(PipelineProgress(stage: .scanningTimestamps, fraction: 1, detail: "cached"))
        } else {
            progress(PipelineProgress(stage: .scanningTimestamps, fraction: 0, detail: nil))
            observations = try await sweepTimestamps(url: url, info: info, settings: settings)
            progress(PipelineProgress(stage: .scanningTimestamps, fraction: 1, detail: nil))
            if settings.useCache {
                let cachedObservations = observations.map {
                    AnalysisCache.CachedObservation(time: $0.time, stamp: $0.stamp)
                }
                cache.storeReadings(
                    AnalysisCache.ReadingsEntry(
                        observations: cachedObservations,
                        readingSettings: readingSettings
                    ),
                    for: url,
                    sampling: settings.sampling,
                    reading: readingSettings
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
        // Looked for at the suggest duration so short blanks are seen too; the
        // automatic-cut duration then decides which of them are cut.
        let candidateDuration = min(
            settings.detection.suggestGapDuration,
            settings.detection.minGapDuration
        )
        let coarseGaps = GapDetector.findGaps(
            in: samples,
            settings: settings.detection,
            minimumDuration: candidateDuration,
            duration: info.duration
        )
        var gaps: [Gap] = []
        for (index, coarse) in coarseGaps.enumerated() {
            let refined = try await refine(coarse, url: url, info: info, settings: settings)
            gaps.append(refined)
            progress(PipelineProgress(
                stage: .detecting,
                fraction: Double(index + 1) / Double(coarseGaps.count),
                detail: "refining gap edges"
            ))
        }
        let holes = GapDetector.findHoles(
            in: samples,
            duration: info.duration,
            settings: settings.detection
        )

        var automaticGaps: [Gap] = []
        var suggestedCuts: [SuggestedCut] = []
        for gap in gaps {
            if GapDetector.isAutomaticCut(gap, settings: settings.detection) {
                automaticGaps.append(gap)
            } else {
                suggestedCuts.append(suggestion(for: gap, settings: settings.detection))
            }
        }
        for boundary in clockBoundaries {
            // A jump inside a blank stretch is the same event as the gap.
            let insideGap = gaps.contains { $0.contains(boundary) }
            if !insideGap {
                suggestedCuts.append(clockSuggestion(at: boundary, observations: credible))
            }
        }
        suggestedCuts.sort { $0.time < $1.time }

        let applying = settings.applySuggestions
        let cutGaps: [Gap] = applying ? gaps : automaticGaps
        let acceptedCuts: [SuggestedCut] = applying ? suggestedCuts : []
        var segments = GapDetector.partition(
            gaps: cutGaps,
            duration: info.duration,
            acceptedCuts: acceptedCuts,
            settings: settings.detection
        )
        progress(PipelineProgress(stage: .detecting, fraction: 1, detail: "\(segments.count) segments"))

        // Dates are read after the cut list is final, so every segment is
        // dated against its own boundaries.
        progress(PipelineProgress(stage: .readingDates, fraction: 0, detail: nil))
        let dated = try await assignDates(
            to: segments,
            url: url,
            sweepObservations: observations,
            parsedName: parsedName,
            settings: settings,
            progress: { fraction in
                progress(PipelineProgress(stage: .readingDates, fraction: fraction, detail: nil))
            }
        )
        segments = dated.segments
        let allObservations: [StampObservation] = observations + dated.observations

        return TapeAnalysis(
            sourceURL: url,
            info: info,
            samples: samples,
            segments: segments,
            tapeNumber: parsedName.tapeNumber,
            dateRange: parsedName.range,
            suggestedCuts: applying ? [] : suggestedCuts,
            gaps: gaps,
            holes: holes,
            observations: allObservations
        )
    }

    // MARK: - Cut candidates

    /// Pins each edge of a coarsely-found gap to the exact frame. An edge whose
    /// dense window shows no picture at all, or no blank, stays where the
    /// coarse pass put it.
    private func refine(
        _ gap: Gap,
        url: URL,
        info: MediaInfo,
        settings: PipelineSettings
    ) async throws -> Gap {
        let spacing = 1.0 / max(settings.sampling.samplesPerSecond, 0.1)
        var start = gap.start
        var end = gap.end

        if gap.start > 0 {
            let low = max(0.0, gap.start - spacing)
            let high = min(gap.start + spacing, gap.midpoint)
            if high > low {
                let dense = try await backend.denseSamples(
                    url: url,
                    start: low,
                    end: high,
                    settings: settings.sampling
                )
                let sawPicture = dense.contains {
                    GapDetector.classify($0, settings: settings.detection) == .content
                }
                if sawPicture,
                   let edge = GapRefiner.refinedStart(dense: dense, settings: settings.detection),
                   edge < gap.end {
                    start = edge
                } else if sawPicture {
                    // Picture is still showing at the window's last frame, so
                    // the coarse start is too early. When unsure the gap gets
                    // smaller: it begins after that last frame, never later
                    // than its own middle.
                    let sorted = dense.sorted { $0.time < $1.time }
                    if let last = sorted.last,
                       GapDetector.classify(last, settings: settings.detection) == .content {
                        var step = spacing / 2
                        if sorted.count >= 2 {
                            step = last.time - sorted[sorted.count - 2].time
                        }
                        let later = min(last.time + step, gap.midpoint)
                        if later > start, later < gap.end {
                            start = later
                        }
                    }
                }
            }
        }

        if gap.end < info.duration {
            // The coarse frame nearest the last blank sample may lie half an
            // interval away, so picture can already be back at that sample's
            // time. The window opens half an interval earlier, inside the blank.
            let low = max(gap.midpoint, start, gap.end - spacing - spacing / 2)
            let high = min(gap.end + spacing / 2, info.duration)
            if high > low {
                let dense = try await backend.denseSamples(
                    url: url,
                    start: low,
                    end: high,
                    settings: settings.sampling
                )
                if let edge = GapRefiner.refinedEnd(dense: dense, settings: settings.detection),
                   edge > start {
                    end = edge
                } else if let first = dense.min(by: { $0.time < $1.time }),
                          GapDetector.classify(first, settings: settings.detection) == .content,
                          first.time > start {
                    // Picture was already back when the window opened, so the
                    // gap ends there, not at the later coarse sample.
                    end = first.time
                }
            }
        }

        return Gap(start: start, end: end, kind: gap.kind, audio: gap.audio)
    }

    private func suggestion(for gap: Gap, settings: DetectionSettings) -> SuggestedCut {
        let length = String(format: "%.1f", gap.duration)
        let needed = String(format: "%.1f", settings.minGapDuration)

        let word: String
        switch gap.kind {
        case .noise: word = "snow"
        case .flatColor: word = "blue screen"
        case .black, .content: word = "black"
        }

        var why = "automatic cuts need at least \(needed)s"
        if gap.duration >= settings.minGapDuration, gap.kind == .black {
            switch gap.audio {
            case .sound: why = "there is sound on the audio, so it may be a dark scene"
            case .unknown: why = "no audio reading, so it may be a dark scene"
            case .silent: why = "automatic cuts need at least \(needed)s"
            }
        }
        return SuggestedCut(
            time: gap.midpoint,
            reason: gap.reason,
            detail: "\(length)s of \(word); \(why)"
        )
    }

    private func clockSuggestion(at time: Double, observations: [StampObservation]) -> SuggestedCut {
        let sorted = observations.sorted { $0.time < $1.time }
        let before = sorted.last { $0.time < time }
        let after = sorted.first { $0.time > time }
        var detail = "burned-in clock jumps here"
        if let before, let after {
            detail = "burned-in clock jumps from \(stampText(before.stamp)) to \(stampText(after.stamp))"
        }
        return SuggestedCut(time: time, reason: .clockJump, detail: detail)
    }

    private func stampText(_ stamp: BurnInStamp) -> String {
        guard let hour = stamp.hour, let minute = stamp.minute else { return stamp.isoDate }
        return stamp.isoDate + String(format: " %02d:%02d", hour, minute)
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
    ) async throws -> (segments: [Segment], observations: [StampObservation]) {
        guard !segments.isEmpty else { return (segments, []) }

        let reader = BurnInReader(numericOrder: settings.numericOrder)
        var updated: [Segment] = []
        // Readings taken here, beyond the sweep's, kept for dating again
        // after review changes where segments begin and end.
        var taken: [StampObservation] = []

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
                let read = await reader.read(frames: frames)
                observations.append(contentsOf: read)
                taken.append(contentsOf: read)
            }

            var copy = segment
            copy.date = DateResolver.resolve(
                observations: observations,
                filenameRange: parsedName.range
            )
            updated.append(copy)

            progress(Double(index + 1) / Double(segments.count))
        }

        return (updated, taken)
    }


    // MARK: - Export

    /// Writes one file per enabled segment into `directory`.
    ///
    /// Each file is written under a hidden temporary name beside its final
    /// one, reopened and checked, and only then renamed into place, so the
    /// folder never holds a half-written file under a real name and a file
    /// that was already there is never touched. Cancelling the calling task
    /// stops the copies and removes their temporary files; completed files
    /// stay. A file that fails its check is never deleted and never given its
    /// real name: it is moved to "UNVERIFIED - <name>" in the same folder, its
    /// result says it did not succeed, and its manifest row says so. Throws before writing anything when the source cannot be copied
    /// into its container or the destination has less free space than the
    /// source takes.
    public func export(
        analysis: TapeAnalysis,
        to directory: URL,
        namer: SegmentNamer = SegmentNamer(),
        maximumConcurrent: Int = 3,
        availableSpace: (URL) -> Int64? = SplitterPipeline.availableSpace(at:),
        progress: @Sendable @escaping (PipelineProgress) -> Void = { _ in }
    ) async throws -> [ExportResult] {

        let segments = analysis.segments.filter(\.isEnabled)
        guard !segments.isEmpty else { return [] }

        try await backend.prepareExport(
            url: analysis.sourceURL,
            info: analysis.info,
            fileExtension: analysis.info.passthroughFileExtension
        )
        try checkFreeSpace(source: analysis.sourceURL, directory: directory, availableSpace: availableSpace)

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // Where the keyframes fall decides what each file stores before its
        // cut. Without them nothing can be declared, and nothing is.
        let keyframes: [Double] = (try? await backend.keyframeTimes(url: analysis.sourceURL)) ?? []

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
                    let name = names[index]
                    let storedStart = Self.storedStart(for: segment, keyframes: keyframes)
                    let repeated = CoverageLedger.repeatedRanges(
                        for: segment,
                        among: analysis.segments,
                        keyframes: keyframes
                    )
                    group.addTask {
                        let result = try await self.exportOne(
                            analysis: analysis,
                            segment: segment,
                            name: name,
                            directory: directory,
                            storedStart: storedStart,
                            repeated: repeated
                        )
                        await counter.increment()
                        return result
                    }
                }
                var collected: [ExportResult] = []
                for try await result in group { collected.append(result) }
                return collected
            }
            results.append(contentsOf: batch)
        }

        results.sort { $0.segment.start < $1.segment.start }
        try writeManifest(for: analysis, results: results, to: directory)
        return results
    }

    /// Free space on the volume that holds `directory`, in bytes, or nil when
    /// it cannot be read. A folder not made yet is measured by the nearest
    /// folder above it that exists.
    public static func availableSpace(at directory: URL) -> Int64? {
        var probe = directory
        while !FileManager.default.fileExists(atPath: probe.path) {
            let parent = probe.deletingLastPathComponent()
            if parent.path == probe.path { return nil }
            probe = parent
        }
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey]
        guard let values = try? probe.resourceValues(forKeys: keys) else { return nil }
        return values.volumeAvailableCapacityForImportantUsage
    }

    /// The segments together can be no larger than the source, so a
    /// destination with less room than the source cannot be trusted with
    /// them. A size or a free-space figure that cannot be read does not block.
    private func checkFreeSpace(
        source: URL,
        directory: URL,
        availableSpace: (URL) -> Int64?
    ) throws {
        let attributes = try? FileManager.default.attributesOfItem(atPath: source.path)
        guard let sizeValue = attributes?[.size] as? NSNumber else { return }
        let needed = sizeValue.int64Value
        guard let available = availableSpace(directory) else { return }
        if available < needed {
            throw VHSError.insufficientSpace(needed: needed, available: available)
        }
    }

    /// Where the file for `segment` begins storing footage: the latest
    /// keyframe at or before its start. The export is asked for the cut as
    /// wanted; the keyframe is where the copy has to begin, and the lead-in
    /// it adds is hidden by the file's edit list.
    private static func storedStart(for segment: Segment, keyframes: [Double]) -> Double {
        CoverageLedger.keyframe(atOrBefore: segment.start, in: keyframes) ?? segment.start
    }

    private func exportOne(
        analysis: TapeAnalysis,
        segment: Segment,
        name: String,
        directory: URL,
        storedStart: Double,
        repeated: [TimeRange]
    ) async throws -> ExportResult {
        let output = directory.appendingPathComponent(name)
        let temporary = directory.appendingPathComponent(".partial-\(UUID().uuidString)-\(name)")
        do {
            try await backend.exportSegment(
                url: analysis.sourceURL,
                start: segment.start,
                end: segment.end,
                to: temporary
            )
            try Task.checkCancellation()
            let check = await backend.verifyExport(
                of: temporary,
                source: analysis.info,
                start: segment.start,
                end: segment.end,
                storedStart: storedStart
            )

            if !check.passed {
                // Never deleted, never under a real name: it gets a plain
                // marker in front of its name, beside where it would have gone.
                let marked = Self.unverifiedURL(for: name, in: directory)
                try FileManager.default.moveItem(at: temporary, to: marked)
                return ExportResult(
                    segment: segment,
                    outputURL: marked,
                    succeeded: false,
                    errorDescription: "the file failed its check: \(check.detail)",
                    verification: check,
                    repeated: []
                )
            }

            // Moving never replaces: it fails if the name has been taken.
            try FileManager.default.moveItem(at: temporary, to: output)
            return ExportResult(
                segment: segment,
                outputURL: output,
                succeeded: true,
                errorDescription: nil,
                verification: check,
                repeated: repeated
            )
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            if error is CancellationError || Task.isCancelled {
                throw CancellationError()
            }
            return ExportResult(
                segment: segment,
                outputURL: output,
                succeeded: false,
                errorDescription: error.localizedDescription,
                verification: nil,
                repeated: []
            )
        }
    }

    /// The name a file that failed its check is kept under: "UNVERIFIED - "
    /// before its name, or "UNVERIFIED (2) - " and so on when that is taken.
    private static func unverifiedURL(for name: String, in directory: URL) -> URL {
        var candidate = directory.appendingPathComponent("UNVERIFIED - \(name)")
        var number = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("UNVERIFIED (\(number)) - \(name)")
            number += 1
        }
        return candidate
    }

    private static let manifestColumns = [
        "output", "source", "tape_number", "label_span", "start_seconds", "end_seconds",
        "duration_seconds", "date", "time", "date_source", "confidence", "start_reason",
        "end_reason", "status", "verification", "short", "repeat_seconds", "ledger_category",
    ]

    private func writeManifest(
        for analysis: TapeAnalysis,
        results: [ExportResult],
        to directory: URL
    ) throws {
        var repeats: [TimeRange] = []
        for result in results where result.succeeded {
            repeats.append(contentsOf: result.repeated)
        }
        let ledger = analysis.ledger(repeats: repeats)

        let seconds: (Double) -> String = { String(format: "%.3f", $0) }
        let sourceName = analysis.sourceURL.lastPathComponent
        let tapeNumber = analysis.tapeNumber ?? ""
        let labelSpan = analysis.dateRange?.label ?? ""

        var rows: [(start: Double, row: [String])] = []

        for result in results {
            let segment = result.segment
            let stamp = segment.date?.stamp
            // Each value is named and typed on its own line: one large array
            // literal of mixed optional expressions is too slow to type-check.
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
            var verification = ""
            if let check = result.verification {
                verification = check.passed ? "ok" : "failed: \(check.detail)"
            }

            var fields: [String] = []
            fields.append(result.outputURL.lastPathComponent)
            fields.append(sourceName)
            fields.append(tapeNumber)
            // Kept alongside every row: it is what any burned-in reading
            // was checked against, so a wrong label explains a wrong date.
            fields.append(labelSpan)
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
            fields.append(verification)
            fields.append(segment.isShort ? "yes" : "no")
            fields.append(seconds(result.succeeded ? result.repeatedSeconds : 0))
            fields.append(result.succeeded ? "exported" : "export_failed")
            rows.append((segment.start, fields))

            if result.succeeded {
                for range in result.repeated {
                    rows.append((range.start, otherRow(
                        output: result.outputURL.lastPathComponent,
                        sourceName: sourceName,
                        tapeNumber: tapeNumber,
                        labelSpan: labelSpan,
                        range: range,
                        status: "stored again in this file",
                        repeatSeconds: range.duration,
                        category: "repeat"
                    )))
                }
            }
        }

        for entry in ledger.entries {
            switch entry.kind {
            case .exported, .repeatedFootage:
                continue
            case .excludedByUser:
                rows.append((entry.range.start, otherRow(
                    output: "",
                    sourceName: sourceName,
                    tapeNumber: tapeNumber,
                    labelSpan: labelSpan,
                    range: entry.range,
                    status: "excluded by user",
                    repeatSeconds: 0,
                    category: "excluded by user"
                )))
            case .discardedBlank(let kind):
                rows.append((entry.range.start, otherRow(
                    output: "",
                    sourceName: sourceName,
                    tapeNumber: tapeNumber,
                    labelSpan: labelSpan,
                    range: entry.range,
                    status: "discarded blank (\(kind.rawValue))",
                    repeatSeconds: 0,
                    category: "discarded blank"
                )))
            }
        }

        let ordered = rows.enumerated().sorted { lhs, rhs in
            if lhs.element.start != rhs.element.start { return lhs.element.start < rhs.element.start }
            return lhs.offset < rhs.offset
        }

        var lines: [String] = [Self.manifestColumns.joined(separator: ",")]
        for item in ordered {
            lines.append(item.element.row.map(csvEscaped).joined(separator: ","))
        }
        let text = lines.joined(separator: "\n") + "\n"

        let stem = analysis.sourceURL.deletingPathExtension().lastPathComponent
        var manifest = directory.appendingPathComponent("\(stem)-manifest.csv")
        var suffix = 2
        while FileManager.default.fileExists(atPath: manifest.path) {
            manifest = directory.appendingPathComponent("\(stem)-manifest (\(suffix)).csv")
            suffix += 1
        }
        try Data(text.utf8).write(to: manifest, options: [.withoutOverwriting])
    }

    /// A manifest row for a stretch of the tape that is not itself an
    /// exported file: only its place on the tape and what became of it.
    private func otherRow(
        output: String,
        sourceName: String,
        tapeNumber: String,
        labelSpan: String,
        range: TimeRange,
        status: String,
        repeatSeconds: Double,
        category: String
    ) -> [String] {
        let seconds: (Double) -> String = { String(format: "%.3f", $0) }
        var fields: [String] = []
        fields.append(output)
        fields.append(sourceName)
        fields.append(tapeNumber)
        fields.append(labelSpan)
        fields.append(seconds(range.start))
        fields.append(seconds(range.end))
        fields.append(seconds(range.duration))
        fields.append("")
        fields.append("")
        fields.append("")
        fields.append("")
        fields.append("")
        fields.append("")
        fields.append(status)
        fields.append("")
        fields.append("")
        fields.append(seconds(repeatSeconds))
        fields.append(category)
        return fields
    }

    private func csvEscaped(_ field: String) -> String {
        guard field.contains(",") || field.contains("\"") || field.contains("\n") else { return field }
        return "\"\(field.replacingOccurrences(of: "\"", with: "\"\""))\""
    }
}

extension TapeAnalysis {
    /// Gives a date to every segment that has none, from the readings
    /// already taken from the picture. Used after review edits, which leave
    /// a segment whose edges changed without a date. The picture is not read
    /// again, and a segment the readings do not support stays undated:
    /// dates are never guessed.
    public func datingUndatedSegments() -> TapeAnalysis {
        var copy = self
        for index in copy.segments.indices where copy.segments[index].date == nil {
            let segment = copy.segments[index]
            let inside = observations.filter {
                $0.time >= segment.start && $0.time <= segment.end
            }
            copy.segments[index].date = DateResolver.resolve(
                observations: inside,
                filenameRange: dateRange
            )
        }
        return copy
    }
}
