import ArgumentParser
import Foundation
import VHSCore

@main
struct VHSSplit: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "vhssplit",
        abstract: "Split digitised VHS tapes into one file per recording.",
        discussion: """
        Start with `plot` on one real tape. It draws the brightness and noise \
        signals over the whole timeline so you can see what your gaps actually \
        look like, then set thresholds against that rather than against \
        guessed defaults. Analysis is cached, so re-running detection with \
        different thresholds is instant.
        """,
        subcommands: [Probe.self, Analyze.self, Plot.self, Split.self, ClearCache.self, CutProbe.self, Eval.self],
        defaultSubcommand: Analyze.self
    )
}

// MARK: - Shared options

struct DetectionOptions: ParsableArguments {
    @Option(help: "Mean luma below which a frame may be a black gap (0-1).")
    var blackLuma: Double = DetectionSettings.default.blackLumaThreshold

    @Option(help: "Maximum luma deviation for a frame to count as flat black (0-1).")
    var blackFlatness: Double = DetectionSettings.default.blackStdDevCeiling

    @Option(help: "Luma deviation above which a frame may be analog snow (0-1).")
    var noiseDeviation: Double = DetectionSettings.default.noiseStdDevThreshold

    @Option(help: "Frame-to-frame change above which a frame may be analog snow (0-1).")
    var noiseDelta: Double = DetectionSettings.default.noiseTemporalDeltaThreshold

    @Option(help: "Mean blue-minus-luma above which a flat, still frame is a blue screen (0-1).")
    var blueChroma: Double = DetectionSettings.default.blueChromaThreshold

    @Option(help: "Audio level (RMS, 0-1) below which a black stretch counts as silent.")
    var silenceLevel: Double = DetectionSettings.default.silenceLevelThreshold

    @Option(help: "Shortest blank stretch cut automatically, in seconds.")
    var minGap: Double = DetectionSettings.default.minGapDuration

    @Option(help: "Shortest blank stretch offered as a suggested cut, in seconds.")
    var suggestGap: Double = DetectionSettings.default.suggestGapDuration

    @Option(help: "How far each segment reaches into the blank beside it, in seconds.")
    var boundaryMargin: Double = DetectionSettings.default.boundaryMargin

    @Option(help: "Shortest run of content worth keeping, in seconds.")
    var minSegment: Double = DetectionSettings.default.minSegmentDuration

    @Option(help: "Frames analysed per second of footage.")
    var sampleRate: Double = SamplingSettings.default.samplesPerSecond

    @Option(help: "Concurrent readers. 0 picks a value from the hardware.")
    var workers: Int = 0

    @Flag(help: "Read ambiguous numeric dates as day-first rather than month-first.")
    var dayFirst: Bool = false

    @Flag(help: "Ignore cached analysis and decode the tape again.")
    var noCache: Bool = false

    @Flag(help: "Turn every suggested cut into a real one.")
    var applySuggestions: Bool = false

    var pipelineSettings: PipelineSettings {
        var settings = PipelineSettings.default
        settings.detection.blackLumaThreshold = blackLuma
        settings.detection.blackStdDevCeiling = blackFlatness
        settings.detection.noiseStdDevThreshold = noiseDeviation
        settings.detection.noiseTemporalDeltaThreshold = noiseDelta
        settings.detection.blueChromaThreshold = blueChroma
        settings.detection.silenceLevelThreshold = silenceLevel
        settings.detection.minGapDuration = minGap
        settings.detection.suggestGapDuration = suggestGap
        settings.detection.boundaryMargin = boundaryMargin
        settings.detection.minSegmentDuration = minSegment
        settings.sampling = SamplingSettings(
            samplesPerSecond: sampleRate,
            analysisWidth: SamplingSettings.default.analysisWidth,
            analysisHeight: SamplingSettings.default.analysisHeight,
            chunkCount: workers
        )
        settings.numericOrder = dayFirst ? .dayMonthYear : .monthDayYear
        settings.useCache = !noCache
        settings.applySuggestions = applySuggestions
        return settings
    }
}

// MARK: - probe

struct Probe: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Report what a file contains and whether it can be read natively."
    )

    @Argument(help: "Video file to inspect.")
    var input: String

    func run() async throws {
        let url = URL(fileURLWithPath: input)
        let backend = AVFoundationBackend()

        guard await backend.canOpen(url) else {
            print("""
            \(url.lastPathComponent): cannot be opened by AVFoundation.

            Try opening it in QuickTime Player. If that fails too, the \
            container is not supported natively — most likely DV-in-AVI or an \
            MPEG-2 program stream — and needs converting before use.
            """)
            throw ExitCode.failure
        }

        let info = try await backend.probe(url)
        let parsed = FilenameParser.parse(url)

        print("File:        \(url.lastPathComponent)")
        print("Duration:    \(formatTimecode(info.duration))")
        print("Codec:       \(info.videoCodec)")
        print("Dimensions:  \(info.width)x\(info.height) @ \(String(format: "%.2f", info.nominalFrameRate)) fps")
        print("Audio:       \(info.hasAudio ? "yes" : "no")")
        print("Copies into: .\(info.passthroughFileExtension) without re-encoding")
        if let created = info.creationDate {
            print("File date:   \(ISO8601DateFormatter().string(from: created))")
        }
        print("Tape number: \(parsed.tapeNumber ?? "none found")")
        print("Label span:  \(parsed.range?.label ?? "none found")")
        print("Name event:  \(parsed.eventName ?? "none found")")
    }
}

// MARK: - analyse

struct Analyze: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "analyze",
        abstract: "Detect segments and dates without writing any files."
    )

    @Argument(help: "Video file to analyse.")
    var input: String

    @Option(help: "Session file holding this tape's saved edits. Created if missing.")
    var session: String?

    @OptionGroup var options: DetectionOptions

    func run() async throws {
        let url = URL(fileURLWithPath: input)
        let pipeline = SplitterPipeline()
        let analysis = try await analyseApplyingSession(
            pipeline: pipeline,
            url: url,
            options: options,
            sessionPath: session
        )
        clearProgressLine()
        printSegmentTable(analysis)
        let clean = printAnalysisReport(analysis, suggestionsApplied: options.applySuggestions)
        if !clean { throw ExitCode.failure }
    }
}

// MARK: - plot

struct Plot: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Draw the detection signals across the tape, for calibration.",
        discussion: """
        Run this first on a tape you know well. The strip shows how every \
        sampled instant was classified; the histograms show where your \
        black level and noise floor actually sit. Set --black-luma just above \
        the black cluster and --noise-deviation just below the snow cluster. \
        A black stretch is cut automatically only when the audio strip shows it \
        silent; blue screens are marked "=" on the timeline.
        """
    )

    @Argument(help: "Video file to plot.")
    var input: String

    @Option(help: "Write raw per-sample values to this CSV as well.")
    var csv: String?

    @OptionGroup var options: DetectionOptions

    func run() async throws {
        let url = URL(fileURLWithPath: input)
        let settings = options.pipelineSettings
        let backend = AVFoundationBackend()

        guard await backend.canOpen(url) else {
            throw VHSError.unreadableAsset(url, "AVFoundation cannot read this container.")
        }
        let info = try await backend.probe(url)

        let cache = AnalysisCache()
        let samples: [FrameSample]
        if settings.useCache, let cached = cache.loadSamples(for: url, settings: settings.sampling) {
            samples = cached.samples
            print("Using cached analysis (\(samples.count) samples).")
        } else {
            samples = try await backend.sampleFrames(
                url: url,
                info: info,
                settings: settings.sampling,
                progress: { fraction in
                    reportProgress(PipelineProgress(stage: .sampling, fraction: fraction, detail: nil))
                }
            )
            clearProgressLine()
            // Samples only: plot never reads dates, so it must not leave
            // anything that looks like a finished analysis.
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

        guard !samples.isEmpty else {
            print("No samples were produced — the file decoded to nothing.")
            throw ExitCode.failure
        }

        printTimeline(samples: samples, duration: info.duration, settings: settings.detection)
        printAudioStrip(samples: samples, duration: info.duration, settings: settings.detection)
        printHistogram(
            title: "Mean luma  (black gaps cluster at the left)",
            values: samples.map(\.meanLuma),
            marker: settings.detection.blackLumaThreshold,
            markerLabel: "--black-luma"
        )
        printHistogram(
            title: "Luma deviation  (analog snow clusters at the right)",
            values: samples.map(\.stdDevLuma),
            marker: settings.detection.noiseStdDevThreshold,
            markerLabel: "--noise-deviation"
        )
        printHistogram(
            title: "Frame-to-frame change  (snow at the right, still black at the left)",
            values: samples.map(\.temporalDelta),
            marker: settings.detection.noiseTemporalDeltaThreshold,
            markerLabel: "--noise-delta"
        )

        printHistogram(
            title: "Blue chroma  (blue screens cluster at the right)",
            values: samples.map(\.blueChroma),
            marker: settings.detection.blueChromaThreshold,
            markerLabel: "--blue-chroma"
        )
        let audioLevels = samples.compactMap(\.audioLevel)
        if audioLevels.isEmpty {
            print("\nAudio level: no readings, so black stretches can only be suggested cuts.")
        } else {
            printHistogram(
                title: "Audio level  (silence clusters at the left)",
                values: audioLevels,
                marker: settings.detection.silenceLevelThreshold,
                markerLabel: "--silence-level"
            )
        }

        let gaps = GapDetector.findGaps(in: samples, settings: settings.detection)
        print("\nGaps found at current thresholds: \(gaps.count)")
        for gap in gaps {
            let verdict = GapDetector.isAutomaticCut(gap, settings: settings.detection)
                ? "automatic cut"
                : "suggestion only"
            print(String(
                format: "  %@ -> %@  (%.1fs, %@, audio %@, %@)",
                formatTimecode(gap.start),
                formatTimecode(gap.end),
                gap.duration,
                gap.kind.rawValue,
                gap.audio.rawValue,
                verdict
            ))
        }

        if let csv {
            let header = "time,mean_luma,std_dev,temporal_delta,blue_chroma,audio_level,class"
            var rows = [header]
            for sample in samples {
                var fields: [String] = []
                fields.append(String(format: "%.3f", sample.time))
                fields.append(String(format: "%.5f", sample.meanLuma))
                fields.append(String(format: "%.5f", sample.stdDevLuma))
                fields.append(String(format: "%.5f", sample.temporalDelta))
                fields.append(String(format: "%.5f", sample.blueChroma))
                // Left empty, not zero, when there was no audio reading.
                if let level = sample.audioLevel {
                    fields.append(String(format: "%.5f", level))
                } else {
                    fields.append("")
                }
                fields.append(GapDetector.classify(sample, settings: settings.detection).rawValue)
                rows.append(fields.joined(separator: ","))
            }
            try rows.joined(separator: "\n").appending("\n")
                .write(to: URL(fileURLWithPath: csv), atomically: true, encoding: .utf8)
            print("\nRaw samples written to \(csv)")
        }
    }
}

// MARK: - split

struct Split: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Analyse a tape and write one file per recording."
    )

    @Argument(help: "Video file to split.")
    var input: String

    @Option(name: .shortAndLong, help: "Output directory. Defaults to <name>-split beside the source.")
    var output: String?

    @Flag(name: .shortAndLong, help: "Show what would be written without writing it.")
    var dryRun: Bool = false

    @Option(help: "Session file holding this tape's saved edits. Created if missing.")
    var session: String?

    @OptionGroup var options: DetectionOptions

    func run() async throws {
        let url = URL(fileURLWithPath: input)
        let pipeline = SplitterPipeline()
        let analysis = try await analyseApplyingSession(
            pipeline: pipeline,
            url: url,
            options: options,
            sessionPath: session
        )
        clearProgressLine()
        printSegmentTable(analysis)
        let clean = printAnalysisReport(analysis, suggestionsApplied: options.applySuggestions)
        if !clean {
            throw ExitCode.failure
        }

        let directory = output.map { URL(fileURLWithPath: $0) }
            ?? url.deletingLastPathComponent().appendingPathComponent(
                "\(url.deletingPathExtension().lastPathComponent)-split",
                isDirectory: true
            )

        let names = SegmentNamer().outputFilenames(for: analysis, in: directory)

        print("\nOutput directory: \(directory.path)")
        for name in names { print("  \(name)") }

        if dryRun {
            print("\nDry run — nothing written.")
            return
        }

        warnAboutLeftoverPartialFiles(in: directory)

        let results = try await pipeline.export(
            analysis: analysis,
            to: directory,
            progress: reportProgress
        )
        clearProgressLine()

        // A file that failed its check is not a success: it is kept under a
        // marked name, and counted with the failures.
        let failures = results.filter { !$0.succeeded }
        print("\nWrote \(results.count - failures.count) of \(results.count) segments.")
        for failure in failures {
            let reason = failure.errorDescription ?? "unknown"
            if let check = failure.verification, !check.passed {
                print("  CHECK FAILED, kept as \(failure.outputURL.lastPathComponent): \(reason)")
            } else {
                print("  FAILED \(failure.outputURL.lastPathComponent): \(reason)")
            }
        }

        for result in results where result.succeeded {
            if result.repeatedSeconds > 0.05 {
                let text = String(format: "%.1f", result.repeatedSeconds)
                print("  \(result.outputURL.lastPathComponent) also stores \(text)s of the recording before it (hidden by players that honour edit lists)")
            }
        }
        if !failures.isEmpty { throw ExitCode.failure }
    }

    /// Names any hidden temporary files an interrupted run left in the
    /// folder. They are only listed: deleting is the owner's choice.
    private func warnAboutLeftoverPartialFiles(in directory: URL) {
        let found = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        let leftovers = found.filter { $0.hasPrefix(".partial-") }.sorted()
        guard !leftovers.isEmpty else { return }
        print("\nWarning: \(directory.path) holds leftovers from an interrupted run. They are safe to delete:")
        for name in leftovers { print("  \(name)") }
    }
}

// MARK: - clear-cache

struct ClearCache: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "clear-cache",
        abstract: "Delete cached analysis for every tape."
    )

    func run() async throws {
        try AnalysisCache().clear()
        print("Analysis cache cleared.")
    }
}

// MARK: - Session

/// Analyses a tape and, when a session file is given, replays that tape's
/// saved edits over the result.
///
/// With a session, `--apply-suggestions` is written into the session as
/// accepted suggestions instead of being applied on the spot, so the choice
/// is kept and can be undone like any other edit. Edits that no longer match
/// a cut are listed, never dropped.
func analyseApplyingSession(
    pipeline: SplitterPipeline,
    url: URL,
    options: DetectionOptions,
    sessionPath: String?
) async throws -> TapeAnalysis {
    var settings = options.pipelineSettings
    guard let sessionPath else {
        return try await pipeline.analyse(url: url, settings: settings, progress: reportProgress)
    }

    // The edits decide which suggestions become cuts, so the analysis itself
    // must not apply them.
    settings.applySuggestions = false
    let analysis = try await pipeline.analyse(url: url, settings: settings, progress: reportProgress)

    let sessionURL = URL(fileURLWithPath: sessionPath)
    let fingerprint = try TapeFingerprint.compute(for: url, duration: analysis.info.duration)
    var session = try TapeSession.loadOrCreate(at: sessionURL, fingerprint: fingerprint)

    var edited = session.applied(to: analysis, settings: settings.detection)
    if options.applySuggestions && !edited.analysis.suggestedCuts.isEmpty {
        for cut in edited.analysis.suggestedCuts {
            session.append(.acceptSuggestion(at: cut.time))
        }
        try session.save(to: sessionURL)
        edited = session.applied(to: analysis, settings: settings.detection)
    } else if !FileManager.default.fileExists(atPath: sessionURL.path) {
        try session.save(to: sessionURL)
    }

    clearProgressLine()
    if !edited.orphaned.isEmpty {
        print("Saved edits that match no cut (kept in the session, changing nothing):")
        for edit in edited.orphaned {
            print("  \(describeEdit(edit))")
        }
    }
    // Edits leave a segment whose edges moved without a date; the readings
    // already taken give it one back where they support it.
    return edited.analysis.datingUndatedSegments()
}

func describeEdit(_ edit: TapeEdit) -> String {
    switch edit {
    case .acceptSuggestion(let time): return "accept suggestion at \(formatTimecode(time))"
    case .rejectCut(let time): return "reject cut at \(formatTimecode(time))"
    case .addCut(let time): return "add cut at \(formatTimecode(time))"
    case .moveCut(let from, let to): return "move cut \(formatTimecode(from)) to \(formatTimecode(to))"
    case .excludeSegment(let time, _, _): return "exclude segment at \(formatTimecode(time))"
    case .includeSegment(let time): return "include segment at \(formatTimecode(time))"
    case .renameSegment(let time, let name): return "rename segment at \(formatTimecode(time)) to \(name)"
    }
}

// MARK: - Output helpers

func printSegmentTable(_ analysis: TapeAnalysis) {
    print("")
    print("\(analysis.sourceURL.lastPathComponent) — \(formatTimecode(analysis.info.duration)), \(analysis.segments.count) segments")
    if let number = analysis.tapeNumber {
        print("Tape number: \(number)")
    }
    if let range = analysis.dateRange {
        // Worth showing: this span is what any burned-in reading is checked
        // against, so a wrong label explains a lot of wrong dates.
        print("Label span: \(range.label)")
    }
    print("")
    print("  #  start       end         length    date         src        why")
    print("  -  ----------  ----------  --------  -----------  ---------  ----------------")

    for (index, segment) in analysis.segments.enumerated() {
        let date = segment.date
        let dateText = date?.stamp.isoDate ?? "—"
        let sourceText: String
        switch date?.source {
        case .burnIn: sourceText = "burn-in"
        case .manual: sourceText = "manual"
        case nil: sourceText = "none"
        }

        let columns = [
            (String(index + 1), 1),
            (formatTimecode(segment.start), 10),
            (formatTimecode(segment.end), 10),
            (formatDuration(segment.duration), 8),
            (dateText, 11),
            (sourceText, 9),
            ("\(segment.startReason.rawValue) → \(segment.endReason.rawValue)", 0),
        ]
        print("  " + columns.map { padded($0.0, to: $0.1) }.joined(separator: "  "))
    }
}

/// The rest of what the analysis decided, after the segment table: the cuts
/// made, the cuts only suggested, segments worth a second look, and where
/// every second of the file went. Returns false when the ledger has a hole.
func printAnalysisReport(_ analysis: TapeAnalysis, suggestionsApplied: Bool) -> Bool {
    let segments = analysis.segments

    print("")
    print(suggestionsApplied ? "Cuts (suggestions applied):" : "Automatic cuts:")
    var cutCount = 0
    if segments.count > 1 {
        for index in 0..<(segments.count - 1) {
            let before = segments[index]
            let after = segments[index + 1]
            let text = "  at \(formatTimecode(before.end)): \(before.endReason.rawValue)"
            print(text + " (next segment begins \(formatTimecode(after.start)))")
            cutCount += 1
        }
    }
    if cutCount == 0 { print("  none") }

    print("")
    print("Suggested cuts (not applied; use --apply-suggestions to accept all):")
    if analysis.suggestedCuts.isEmpty { print("  none") }
    for cut in analysis.suggestedCuts {
        print("  at \(formatTimecode(cut.time)): \(cut.reason.rawValue) — \(cut.detail)")
    }

    print("")
    print("Short segments:")
    let shortSegments = segments.filter { $0.isShort }
    if shortSegments.isEmpty { print("  none") }
    for segment in shortSegments {
        let range = "\(formatTimecode(segment.start)) -> \(formatTimecode(segment.end))"
        print("  \(range)  (\(formatDuration(segment.duration)))")
    }

    print("")
    print("Ledger:")
    let ledger = analysis.ledger
    var exported = 0.0
    var excluded = 0.0
    var blank = 0.0
    for entry in ledger.entries {
        switch entry.kind {
        case .exported: exported += entry.range.duration
        case .excludedByUser: excluded += entry.range.duration
        case .discardedBlank: blank += entry.range.duration
        case .repeatedFootage: break
        }
    }
    print("  exported         \(formatDuration(exported))")
    print("  excluded by you  \(formatDuration(excluded))")
    print("  discarded blank  \(formatDuration(blank))")

    if analysis.isIncomplete {
        print("  warning: \(analysis.holes.count) stretch(es) could not be analysed and were kept, not discarded:")
        for hole in analysis.holes {
            print("    \(formatTimecode(hole.start)) -> \(formatTimecode(hole.end))")
        }
    }

    let report = ledger.check()
    for range in report.uncovered {
        let text = "\(formatTimecode(range.start)) -> \(formatTimecode(range.end))"
        print("  ERROR: not accounted for: \(text) (\(String(format: "%.1f", range.duration))s)")
    }
    for range in report.doublyCovered {
        let text = "\(formatTimecode(range.start)) -> \(formatTimecode(range.end))"
        print("  ERROR: counted twice: \(text) (\(String(format: "%.1f", range.duration))s)")
    }
    if report.isClean { print("  every second of the file is accounted for") }
    return report.isClean
}

/// Foundation's `String(format:)` will not pad `%@` arguments, so columns are
/// laid out by hand.
private func padded(_ text: String, to width: Int) -> String {
    guard text.count < width else { return text }
    return text + String(repeating: " ", count: width - text.count)
}

/// One character per column of tape: content, black, or snow.
func printTimeline(samples: [FrameSample], duration: Double, settings: DetectionSettings) {
    let width = 100
    guard duration > 0 else { return }

    var columns = [Character](repeating: " ", count: width)
    var counts = [[FrameClass: Int]](repeating: [:], count: width)

    for sample in samples {
        let column = min(width - 1, max(0, Int(sample.time / duration * Double(width))))
        counts[column][GapDetector.classify(sample, settings: settings), default: 0] += 1
    }

    for index in 0..<width {
        guard let dominant = counts[index].max(by: { $0.value < $1.value })?.key else {
            columns[index] = " "
            continue
        }
        switch dominant {
        case .content: columns[index] = "#"
        case .black: columns[index] = "."
        case .noise: columns[index] = "~"
        case .flatColor: columns[index] = "="
        }
    }

    print("\nTimeline   # content   . black   ~ snow   = blue   (blank = no samples)")
    print("  " + String(columns))
    print("  " + String(repeating: "-", count: width))
    print("  \(formatTimecode(0))" + String(repeating: " ", count: max(1, width - 16)) + formatTimecode(duration))
}

/// One character per column of tape for the audio: silent, sound, or no reading.
func printAudioStrip(samples: [FrameSample], duration: Double, settings: DetectionSettings) {
    let width = 100
    guard duration > 0 else { return }

    var loudest = [Double?](repeating: nil, count: width)
    for sample in samples {
        guard let level = sample.audioLevel else { continue }
        let column = min(width - 1, max(0, Int(sample.time / duration * Double(width))))
        loudest[column] = max(loudest[column] ?? 0, level)
    }

    var columns = [Character](repeating: " ", count: width)
    for index in 0..<width {
        guard let level = loudest[index] else { continue }
        columns[index] = level < settings.silenceLevelThreshold ? "_" : "|"
    }

    print("\nAudio      _ silent   | sound   (blank = no reading)")
    print("  " + String(columns))
}

/// Where the values actually cluster, so thresholds can be set from evidence.
func printHistogram(title: String, values: [Double], marker: Double, markerLabel: String) {
    let bins = 40
    guard !values.isEmpty else { return }

    var counts = [Int](repeating: 0, count: bins)
    for value in values {
        let bin = min(bins - 1, max(0, Int(value * Double(bins))))
        counts[bin] += 1
    }
    let peak = max(1, counts.max() ?? 1)

    print("\n\(title)")
    for (index, count) in counts.enumerated() where count > 0 {
        let low = Double(index) / Double(bins)
        let barWidth = Int(Double(count) / Double(peak) * 50)
        print(String(format: "  %.3f  %@ %d", low, String(repeating: "█", count: max(1, barWidth)), count))
    }
    let markerBin = Int(marker * Double(bins))
    print(String(format: "  %@ currently %.3f (bin %d)", markerLabel, marker, markerBin))
}

func reportProgress(_ progress: PipelineProgress) {
    let percent = Int(progress.fraction * 100)
    let detail = progress.detail.map { " — \($0)" } ?? ""
    FileHandle.standardError.write(
        Data("\r\(progress.stage.rawValue): \(percent)%\(detail)          ".utf8)
    )
}

func clearProgressLine() {
    FileHandle.standardError.write(Data("\r\(String(repeating: " ", count: 60))\r".utf8))
}

func formatTimecode(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "--:--:--" }
    let total = Int(seconds.rounded(.down))
    return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
}

func formatDuration(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "--" }
    let total = Int(seconds.rounded())
    return total >= 60
        ? String(format: "%dm %02ds", total / 60, total % 60)
        : String(format: "%ds", total)
}
