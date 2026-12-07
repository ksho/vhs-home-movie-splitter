import Foundation

// MARK: - Truth file

/// What a real blank stretch between recordings looks like, as the tape's
/// owner would name it.
public enum TruthGapKind: String, Sendable {
    case black
    case snow
    case blue
}

/// A blank stretch the owner marked by hand: every cut inside it is right.
public struct TruthGap: Equatable, Sendable {
    public var start: Double
    public var end: Double
    public var kind: TruthGapKind

    public init(start: Double, end: Double, kind: TruthGapKind) {
        self.start = start
        self.end = end
        self.kind = kind
    }
}

/// A stretch that looks like a boundary but is not one, such as a dark scene.
public struct TruthNonBoundary: Equatable, Sendable {
    public var start: Double
    public var end: Double
    public var note: String?

    public init(start: Double, end: Double, note: String? = nil) {
        self.start = start
        self.end = end
        self.note = note
    }
}

/// Where a tape's recordings really begin and end, written by hand for the
/// few tapes the tool is checked against.
public struct TruthFile: Equatable, Sendable {
    /// Length of the whole tape file, in seconds.
    public var duration: Double
    /// The digitised file this truth describes. Optional: the command line
    /// can name the file instead.
    public var source: String?
    /// Blank stretches between recordings, in tape order, not overlapping.
    public var gaps: [TruthGap]
    /// Boundaries with no blank stretch at all, as single instants.
    public var boundaries: [Double]
    /// Stretches that must not be cut automatically.
    public var notBoundaries: [TruthNonBoundary]

    public init(
        duration: Double,
        source: String? = nil,
        gaps: [TruthGap] = [],
        boundaries: [Double] = [],
        notBoundaries: [TruthNonBoundary] = []
    ) {
        self.duration = duration
        self.source = source
        self.gaps = gaps
        self.boundaries = boundaries
        self.notBoundaries = notBoundaries
    }

    /// Seconds of the tape that are recorded picture: everything outside the
    /// marked gaps.
    public var pictureDuration: Double {
        var blank = 0.0
        for gap in gaps { blank += gap.end - gap.start }
        return max(0, duration - blank)
    }
}

public enum TruthFileError: LocalizedError, Equatable {
    case notJSON(String)
    case invalid(field: String, problem: String)

    public var errorDescription: String? {
        switch self {
        case .notJSON(let detail):
            return "The truth file is not valid JSON: \(detail)"
        case .invalid(let field, let problem):
            return "Truth file: \"\(field)\" \(problem)."
        }
    }
}

extension TruthFile {

    public static func load(from url: URL) throws -> TruthFile {
        let data = try Data(contentsOf: url)
        return try parse(data)
    }

    /// Reads the JSON by hand rather than through `Codable`, so a mistake is
    /// reported with the name of the field the owner has to fix.
    public static func parse(_ data: Data) throws -> TruthFile {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw TruthFileError.notJSON(error.localizedDescription)
        }
        guard let root = object as? [String: Any] else {
            throw TruthFileError.invalid(field: "(top level)", problem: "must be a JSON object")
        }

        let rootKeys: Set<String> = ["duration", "source", "gaps", "boundaries", "notBoundaries"]
        try rejectUnknownKeys(in: root, allowed: rootKeys, prefix: "")

        let duration = try number(root["duration"], field: "duration")
        guard duration > 0 else {
            throw TruthFileError.invalid(field: "duration", problem: "must be greater than zero")
        }

        var source: String?
        if let rawSource = root["source"] {
            guard let text = rawSource as? String, !text.isEmpty else {
                throw TruthFileError.invalid(field: "source", problem: "must be a file name")
            }
            source = text
        }

        var gaps: [TruthGap] = []
        let rawGaps = try list(root["gaps"], field: "gaps")
        for (index, raw) in rawGaps.enumerated() {
            let field = "gaps[\(index)]"
            let gap = try parseGap(raw, field: field, duration: duration)
            if let previous = gaps.last, gap.start < previous.end {
                throw TruthFileError.invalid(
                    field: "\(field).start",
                    problem: "starts before the previous gap ends (list gaps in tape order, not overlapping)"
                )
            }
            gaps.append(gap)
        }

        var boundaries: [Double] = []
        let rawBoundaries = try list(root["boundaries"], field: "boundaries")
        for (index, raw) in rawBoundaries.enumerated() {
            let field = "boundaries[\(index)]"
            let time = try number(raw, field: field)
            guard time >= 0, time <= duration else {
                throw TruthFileError.invalid(field: field, problem: "must be inside the tape (0 to duration)")
            }
            boundaries.append(time)
        }

        var notBoundaries: [TruthNonBoundary] = []
        let rawNon = try list(root["notBoundaries"], field: "notBoundaries")
        for (index, raw) in rawNon.enumerated() {
            let field = "notBoundaries[\(index)]"
            let item = try parseNonBoundary(raw, field: field, duration: duration)
            notBoundaries.append(item)
        }

        return TruthFile(
            duration: duration,
            source: source,
            gaps: gaps,
            boundaries: boundaries,
            notBoundaries: notBoundaries
        )
    }

    private static func parseGap(_ raw: Any, field: String, duration: Double) throws -> TruthGap {
        guard let object = raw as? [String: Any] else {
            throw TruthFileError.invalid(field: field, problem: "must be an object with start, end and kind")
        }
        try rejectUnknownKeys(in: object, allowed: ["start", "end", "kind"], prefix: field + ".")
        let start = try number(object["start"], field: field + ".start")
        let end = try number(object["end"], field: field + ".end")
        guard start >= 0 else {
            throw TruthFileError.invalid(field: field + ".start", problem: "must not be negative")
        }
        guard end > start else {
            throw TruthFileError.invalid(field: field + ".end", problem: "must be after start")
        }
        guard end <= duration else {
            throw TruthFileError.invalid(field: field + ".end", problem: "is past the end of the tape (duration)")
        }
        guard let kindText = object["kind"] as? String, let kind = TruthGapKind(rawValue: kindText) else {
            throw TruthFileError.invalid(field: field + ".kind", problem: "must be \"black\", \"snow\" or \"blue\"")
        }
        return TruthGap(start: start, end: end, kind: kind)
    }

    private static func parseNonBoundary(_ raw: Any, field: String, duration: Double) throws -> TruthNonBoundary {
        guard let object = raw as? [String: Any] else {
            throw TruthFileError.invalid(field: field, problem: "must be an object with start and end")
        }
        try rejectUnknownKeys(in: object, allowed: ["start", "end", "note"], prefix: field + ".")
        let start = try number(object["start"], field: field + ".start")
        let end = try number(object["end"], field: field + ".end")
        guard start >= 0 else {
            throw TruthFileError.invalid(field: field + ".start", problem: "must not be negative")
        }
        guard end > start else {
            throw TruthFileError.invalid(field: field + ".end", problem: "must be after start")
        }
        guard end <= duration else {
            throw TruthFileError.invalid(field: field + ".end", problem: "is past the end of the tape (duration)")
        }
        var note: String?
        if let rawNote = object["note"] {
            guard let text = rawNote as? String else {
                throw TruthFileError.invalid(field: field + ".note", problem: "must be text")
            }
            note = text
        }
        return TruthNonBoundary(start: start, end: end, note: note)
    }

    private static func number(_ value: Any?, field: String) throws -> Double {
        guard let value else {
            throw TruthFileError.invalid(field: field, problem: "is missing")
        }
        guard let number = value as? Double, number.isFinite else {
            throw TruthFileError.invalid(field: field, problem: "must be a number of seconds")
        }
        return number
    }

    private static func list(_ value: Any?, field: String) throws -> [Any] {
        guard let value else { return [] }
        guard let items = value as? [Any] else {
            throw TruthFileError.invalid(field: field, problem: "must be a list")
        }
        return items
    }

    /// A misspelt field name would otherwise be ignored without a word, and
    /// the check would run against a truth the owner did not write.
    private static func rejectUnknownKeys(in object: [String: Any], allowed: Set<String>, prefix: String) throws {
        for key in object.keys.sorted() where !allowed.contains(key) {
            throw TruthFileError.invalid(field: prefix + key, problem: "is not a field this file uses")
        }
    }
}

// MARK: - Measuring an export

/// What one exported file really contains, read off its decoded frames.
public struct ExportMeasurement: Equatable, Sendable {
    public var name: String
    public var frameRate: Double
    /// Frames between the blank at the head and the blank at the tail. A dark
    /// stretch in the middle is still picture.
    public var pictureFrames: Int
    public var leadingBlankFrames: Int
    public var trailingBlankFrames: Int

    public init(
        name: String,
        frameRate: Double,
        pictureFrames: Int,
        leadingBlankFrames: Int,
        trailingBlankFrames: Int
    ) {
        self.name = name
        self.frameRate = frameRate
        self.pictureFrames = pictureFrames
        self.leadingBlankFrames = leadingBlankFrames
        self.trailingBlankFrames = trailingBlankFrames
    }

    public var leadingBlank: Double { Double(leadingBlankFrames) / max(frameRate, 1) }
    public var trailingBlank: Double { Double(trailingBlankFrames) / max(frameRate, 1) }

    /// `samples` must be every frame of the file, in order.
    public static func measure(
        name: String,
        samples: [FrameSample],
        frameRate: Double,
        settings: DetectionSettings
    ) -> ExportMeasurement {
        var classes: [FrameClass] = []
        for sample in samples {
            classes.append(GapDetector.classify(sample, settings: settings))
        }

        var leading = 0
        while leading < classes.count, classes[leading] != .content { leading += 1 }

        // A file with no picture at all is all leading blank.
        if leading == classes.count {
            return ExportMeasurement(
                name: name,
                frameRate: frameRate,
                pictureFrames: 0,
                leadingBlankFrames: leading,
                trailingBlankFrames: 0
            )
        }

        var trailing = 0
        while trailing < classes.count, classes[classes.count - 1 - trailing] != .content { trailing += 1 }

        return ExportMeasurement(
            name: name,
            frameRate: frameRate,
            pictureFrames: classes.count - leading - trailing,
            leadingBlankFrames: leading,
            trailingBlankFrames: trailing
        )
    }

    /// Decodes every video file in a folder, frame by frame. The manifest and
    /// anything else the backend cannot open are skipped.
    public static func measureFolder(
        _ directory: URL,
        backend: any MediaBackend,
        settings: DetectionSettings,
        sampling: SamplingSettings
    ) async throws -> [ExportMeasurement] {
        let entries = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        let files = entries.sorted { $0.lastPathComponent < $1.lastPathComponent }

        var measurements: [ExportMeasurement] = []
        for file in files {
            if file.pathExtension.lowercased() == "csv" { continue }
            guard await backend.canOpen(file) else { continue }
            let info = try await backend.probe(file)
            let samples = try await backend.denseSamples(
                url: file,
                start: 0,
                end: info.duration,
                settings: sampling
            )
            let measurement = measure(
                name: file.lastPathComponent,
                samples: samples,
                frameRate: info.nominalFrameRate,
                settings: settings
            )
            measurements.append(measurement)
        }
        return measurements
    }
}

// MARK: - Report

public struct EvaluationReport: Equatable, Sendable {

    public enum Finding: Equatable, Sendable {
        case foundByAutomaticCut
        /// Found, but only by a suggestion a person would have to accept.
        case foundBySuggestion
        case missed
    }

    public struct BoundaryResult: Equatable, Sendable {
        public var label: String
        public var finding: Finding

        public init(label: String, finding: Finding) {
            self.label = label
            self.finding = finding
        }
    }

    public struct FalseCut: Equatable, Sendable {
        public var time: Double
        public var reason: String

        public init(time: Double, reason: String) {
            self.time = time
            self.reason = reason
        }
    }

    public struct ExportSummary: Equatable, Sendable {
        public var files: [ExportMeasurement]
        /// Frames of picture the truth says the tape holds.
        public var expectedPictureFrames: Int
        public var deliveredPictureFrames: Int
        public var lostFrames: Int
        public var endTolerance: Double
        /// One line for each file end that has more blank than the tolerance.
        public var blankOverTolerance: [String]
        public var worstBlank: Double

        public init(
            files: [ExportMeasurement],
            expectedPictureFrames: Int,
            deliveredPictureFrames: Int,
            lostFrames: Int,
            endTolerance: Double,
            blankOverTolerance: [String],
            worstBlank: Double
        ) {
            self.files = files
            self.expectedPictureFrames = expectedPictureFrames
            self.deliveredPictureFrames = deliveredPictureFrames
            self.lostFrames = lostFrames
            self.endTolerance = endTolerance
            self.blankOverTolerance = blankOverTolerance
            self.worstBlank = worstBlank
        }
    }

    public var boundaries: [BoundaryResult]
    public var falseCuts: [FalseCut]
    /// Nil when no export folder was given: those two measures were not taken.
    public var export: ExportSummary?

    public init(boundaries: [BoundaryResult], falseCuts: [FalseCut], export: ExportSummary? = nil) {
        self.boundaries = boundaries
        self.falseCuts = falseCuts
        self.export = export
    }

    public var foundByAutomaticCount: Int {
        boundaries.filter { $0.finding == .foundByAutomaticCut }.count
    }

    public var foundBySuggestionCount: Int {
        boundaries.filter { $0.finding == .foundBySuggestion }.count
    }

    public var missedCount: Int {
        boundaries.filter { $0.finding == .missed }.count
    }

    /// True when every measure taken is zero.
    public var passes: Bool {
        if missedCount > 0 { return false }
        if !falseCuts.isEmpty { return false }
        if let export {
            if export.lostFrames > 0 { return false }
            if !export.blankOverTolerance.isEmpty { return false }
        }
        return true
    }
}

// MARK: - Evaluation

public enum Evaluation {

    /// How close to a no-gap boundary a cut must fall to count as finding it.
    public static let instantTolerance = 1.0
    /// The most blank allowed at either end of an exported file.
    public static let defaultEndTolerance = 0.5

    /// The cuts a run made, as single instants: the middle of each blank
    /// stretch cut automatically, and the time of each suggestion.
    public static func cuts(
        of analysis: TapeAnalysis,
        settings: DetectionSettings
    ) -> (automatic: [Double], suggested: [Double]) {
        var automatic: [Double] = []
        for gap in analysis.gaps where GapDetector.isAutomaticCut(gap, settings: settings) {
            automatic.append(gap.midpoint)
        }
        var suggested: [Double] = []
        for cut in analysis.suggestedCuts {
            suggested.append(cut.time)
        }
        return (automatic, suggested)
    }

    public static func evaluate(
        truth: TruthFile,
        automaticCuts: [Double],
        suggestedCuts: [Double],
        exports: [ExportMeasurement]? = nil,
        instantTolerance: Double = Evaluation.instantTolerance,
        endTolerance: Double = Evaluation.defaultEndTolerance
    ) -> EvaluationReport {

        var results: [EvaluationReport.BoundaryResult] = []

        for gap in truth.gaps {
            let label = "gap \(clock(gap.start)) to \(clock(gap.end)) (\(gap.kind.rawValue))"
            let hitsAutomatic = automaticCuts.contains { $0 >= gap.start && $0 <= gap.end }
            let hitsSuggested = suggestedCuts.contains { $0 >= gap.start && $0 <= gap.end }
            results.append(EvaluationReport.BoundaryResult(
                label: label,
                finding: finding(automatic: hitsAutomatic, suggested: hitsSuggested)
            ))
        }

        for time in truth.boundaries {
            let label = "boundary at \(clock(time))"
            let hitsAutomatic = automaticCuts.contains { abs($0 - time) <= instantTolerance }
            let hitsSuggested = suggestedCuts.contains { abs($0 - time) <= instantTolerance }
            results.append(EvaluationReport.BoundaryResult(
                label: label,
                finding: finding(automatic: hitsAutomatic, suggested: hitsSuggested)
            ))
        }

        var falseCuts: [EvaluationReport.FalseCut] = []
        for cut in automaticCuts.sorted() {
            let inGap = truth.gaps.contains { cut >= $0.start && cut <= $0.end }
            let nearInstant = truth.boundaries.contains { abs($0 - cut) <= instantTolerance }
            if inGap || nearInstant { continue }

            var reason = "matches no true boundary"
            if let dark = truth.notBoundaries.first(where: { cut >= $0.start && cut <= $0.end }) {
                let note = dark.note ?? "no note"
                reason = "inside a marked non-boundary (\(note))"
            }
            falseCuts.append(EvaluationReport.FalseCut(time: cut, reason: reason))
        }

        var summary: EvaluationReport.ExportSummary?
        if let exports {
            summary = summarise(truth: truth, exports: exports, endTolerance: endTolerance)
        }

        return EvaluationReport(boundaries: results, falseCuts: falseCuts, export: summary)
    }

    private static func finding(automatic: Bool, suggested: Bool) -> EvaluationReport.Finding {
        if automatic { return .foundByAutomaticCut }
        if suggested { return .foundBySuggestion }
        return .missed
    }

    /// Picture lost is the picture the truth says is there minus the picture
    /// the files hold. Frames a file repeats from a neighbour would hide a
    /// loss elsewhere, so a clean result here is necessary, not sufficient.
    private static func summarise(
        truth: TruthFile,
        exports: [ExportMeasurement],
        endTolerance: Double
    ) -> EvaluationReport.ExportSummary {
        var delivered = 0
        var worst = 0.0
        var over: [String] = []
        let slack = 1e-9

        for file in exports {
            delivered += file.pictureFrames
            if file.leadingBlank > endTolerance + slack {
                over.append("\(file.name): \(seconds(file.leadingBlank)) of blank at the start")
            }
            if file.trailingBlank > endTolerance + slack {
                over.append("\(file.name): \(seconds(file.trailingBlank)) of blank at the end")
            }
            worst = max(worst, max(file.leadingBlank, file.trailingBlank))
        }

        var frameRate = 0.0
        if let first = exports.first { frameRate = first.frameRate }
        let expected = Int((truth.pictureDuration * frameRate).rounded())
        let lost = max(0, expected - delivered)

        return EvaluationReport.ExportSummary(
            files: exports,
            expectedPictureFrames: expected,
            deliveredPictureFrames: delivered,
            lostFrames: lost,
            endTolerance: endTolerance,
            blankOverTolerance: over,
            worstBlank: worst
        )
    }

    private static func seconds(_ value: Double) -> String {
        String(format: "%.2fs", value)
    }

    /// `H:MM:SS.s`.
    static func clock(_ time: Double) -> String {
        let tenths = Int((max(time, 0) * 10).rounded())
        let total = tenths / 10
        return String(format: "%d:%02d:%02d.%d", total / 3600, (total % 3600) / 60, total % 60, tenths % 10)
    }
}
