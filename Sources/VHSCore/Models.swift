import Foundation

/// One sampled frame's cheap statistics. This is the only thing the expensive
/// decode pass produces, and the only thing we cache — everything downstream
/// (detection, threshold tuning) replays from an array of these without
/// touching the source file again.
public struct FrameSample: Codable, Equatable, Sendable {
    /// Seconds from the start of the asset.
    public var time: Double
    /// Mean luma, normalised 0...1.
    public var meanLuma: Double
    /// Luma standard deviation, normalised 0...1. Analog snow is high, black is low.
    public var stdDevLuma: Double
    /// Mean absolute luma difference against the previous sample, normalised 0...1.
    /// A still black gap is near zero; static is very high.
    public var temporalDelta: Double

    public init(time: Double, meanLuma: Double, stdDevLuma: Double, temporalDelta: Double) {
        self.time = time
        self.meanLuma = meanLuma
        self.stdDevLuma = stdDevLuma
        self.temporalDelta = temporalDelta
    }
}

/// What a sampled frame looks like to the detector.
public enum FrameClass: String, Codable, Sendable {
    /// Recorded picture.
    case content
    /// Dark and still — a cut to black between recordings.
    case black
    /// Analog snow, blue screen, or unrecorded tape.
    case noise
}

/// A timestamp burned into the picture by the camcorder.
public struct BurnInStamp: Codable, Equatable, Hashable, Sendable {
    public var year: Int
    public var month: Int
    public var day: Int
    /// 24-hour, if a clock was legible alongside the date.
    public var hour: Int?
    public var minute: Int?

    public init(year: Int, month: Int, day: Int, hour: Int? = nil, minute: Int? = nil) {
        self.year = year
        self.month = month
        self.day = day
        self.hour = hour
        self.minute = minute
    }

    public var dateOnly: BurnInStamp {
        BurnInStamp(year: year, month: month, day: day)
    }

    /// `YYYY-MM-DD`.
    public var isoDate: String {
        String(format: "%04d-%02d-%02d", year, month, day)
    }

    /// `HHMM`, or nil when no clock was read.
    public var compactTime: String? {
        guard let hour, let minute else { return nil }
        return String(format: "%02d%02d", hour, minute)
    }

    /// Minutes since midnight, for detecting clock jumps between segments.
    public var minutesSinceMidnight: Int? {
        guard let hour, let minute else { return nil }
        return hour * 60 + minute
    }

    /// Days since a fixed epoch. Only used to compare two stamps, so the
    /// epoch itself is arbitrary — this deliberately avoids Calendar, which
    /// would drag time zones into what is a pure date comparison.
    public var dayNumber: Int {
        // Howard Hinnant's days_from_civil.
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }
}

/// Where a date came from. Ranked — when several sources disagree, the
/// lowest `rank` wins.
public enum DateSource: String, Codable, Sendable {
    /// OCR'd off the picture. Most trustworthy: it is what the camera recorded.
    case burnIn
    /// A single exact date parsed out of the source filename.
    case filename
    /// The opening date of a range written on the filename — `7-6-90 - 12-12-90`
    /// describes a whole tape, so for any one recording it is a bound, not a
    /// date.
    case filenameRange
    /// The source file's own creation date. A guess, and marked as one.
    case fileCreation
    /// Typed in during review.
    case manual

    public var rank: Int {
        switch self {
        case .manual: return 0
        case .burnIn: return 1
        case .filename: return 2
        case .filenameRange: return 3
        case .fileCreation: return 4
        }
    }

    /// Whether a date from this source can stand unqualified in a filename.
    public var isTrustworthy: Bool {
        marker == nil
    }

    /// Suffix appended to a filename so a guess never passes for a reading.
    public var marker: String? {
        switch self {
        case .manual, .burnIn, .filename: return nil
        case .filenameRange: return "est"
        case .fileCreation: return "undated"
        }
    }
}

/// A date that may be missing its day, or its day and month.
///
/// Tape labels are written at whatever precision the writer bothered with:
/// `12-25-91`, `8-93`, `12-2001`. Forcing these into a full date would invent
/// precision that was never there.
public struct PartialDate: Codable, Equatable, Hashable, Sendable {
    public var year: Int
    public var month: Int?
    public var day: Int?

    public init(year: Int, month: Int? = nil, day: Int? = nil) {
        self.year = year
        self.month = month
        self.day = day
    }

    public var isExact: Bool { month != nil && day != nil }

    /// The first instant this could mean — January 1st when only a year is
    /// known, the 1st when only a month is.
    public var earliest: BurnInStamp {
        BurnInStamp(year: year, month: month ?? 1, day: day ?? 1)
    }

    /// The last instant this could mean.
    public var latest: BurnInStamp {
        let resolvedMonth = month ?? 12
        let resolvedDay = day ?? daysInMonth(month: resolvedMonth, year: year)
        return BurnInStamp(year: year, month: resolvedMonth, day: resolvedDay)
    }

    public var exactStamp: BurnInStamp? {
        isExact ? earliest : nil
    }

    /// Rendered at the precision actually known: `1992-04-05`, `1993-08`, `1993`.
    public var label: String {
        guard let month else { return String(format: "%04d", year) }
        guard let day else { return String(format: "%04d-%02d", year, month) }
        return String(format: "%04d-%02d-%02d", year, month, day)
    }
}

/// What a tape label says about when its contents were recorded.
///
/// `7-6-90 - 12-12-90` covers a whole cassette, so it cannot date any single
/// recording on it. Its real value is as a bound: anything OCR reads outside
/// this window is a misread, not a discovery.
public struct FilenameDateRange: Codable, Equatable, Sendable {
    public var start: PartialDate
    /// Nil when the label named a single date, or trailed off unfinished.
    public var end: PartialDate?
    /// Set when the label trailed off — `12-25-93 -`. The start is still known
    /// exactly; it is the extent that is not.
    public var isOpenEnded: Bool

    public init(start: PartialDate, end: PartialDate? = nil, isOpenEnded: Bool = false) {
        self.start = start
        self.end = end
        self.isOpenEnded = isOpenEnded
    }

    /// A single exact date, when the label named one rather than a span.
    ///
    /// `12-25-93 -` does not qualify: it says when the tape *began*, not what
    /// is on the rest of it.
    public var singleExactDate: BurnInStamp? {
        (end == nil && !isOpenEnded) ? start.exactStamp : nil
    }

    public var label: String {
        if let end { return "\(start.label) … \(end.label)" }
        if isOpenEnded { return "\(start.label) … ?" }
        return start.label
    }

    /// Whether a reading is plausible for this tape.
    ///
    /// Slack is generous because these labels were written by hand, from
    /// memory, years ago. The point is to reject a reading that is wrong by
    /// years, not to police one that is wrong by a fortnight.
    public func contains(_ stamp: BurnInStamp, slackDays: Int = 45) -> Bool {
        let day = stamp.dayNumber
        if day < start.earliest.dayNumber - slackDays { return false }
        guard let end else { return true }
        return day <= end.latest.dayNumber + slackDays
    }
}

func daysInMonth(month: Int, year: Int) -> Int {
    switch month {
    case 1, 3, 5, 7, 8, 10, 12: return 31
    case 4, 6, 9, 11: return 30
    case 2:
        let isLeap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
        return isLeap ? 29 : 28
    default: return 0
    }
}

func isValidDate(year: Int, month: Int, day: Int) -> Bool {
    guard (1970...2035).contains(year), (1...12).contains(month), day >= 1 else { return false }
    return day <= daysInMonth(month: month, year: year)
}

/// Two-digit years are unambiguous on home video: `90` is 1990, `02` is 2002.
func normaliseYear(_ value: Int) -> Int? {
    switch value {
    case 1970...2035: return value
    case 70...99: return 1900 + value
    case 0...35: return 2000 + value
    default: return nil
    }
}

public struct DatedStamp: Codable, Equatable, Sendable {
    public var stamp: BurnInStamp
    public var source: DateSource
    /// 0...1. For burn-in, the share of sampled frames that agreed.
    public var confidence: Double

    public init(stamp: BurnInStamp, source: DateSource, confidence: Double) {
        self.stamp = stamp
        self.source = source
        self.confidence = confidence
    }
}

/// Why the detector cut here.
public enum BoundaryReason: String, Codable, Sendable {
    case blackGap
    case noiseGap
    /// The burned-in clock jumped backwards, or forwards by more than the
    /// elapsed footage can explain. Catches back-to-back recordings with no
    /// visual gap at all.
    case clockJump
    case startOfTape
    case endOfTape
}

/// A place the tape *might* divide, left for a person to decide.
///
/// Automatic cuts are reserved for unmistakable gaps. Anything weaker — a
/// blank stretch too short to be sure of, or a jump in the burned-in clock —
/// is offered, never applied on its own.
public struct SuggestedCut: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var time: Double
    public var reason: BoundaryReason
    public var detail: String

    public init(id: UUID = UUID(), time: Double, reason: BoundaryReason, detail: String = "") {
        self.id = id
        self.time = time
        self.reason = reason
        self.detail = detail
    }
}

/// One recording, to become one output file.
public struct Segment: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    /// Seconds into the source.
    public var start: Double
    public var end: Double
    public var startReason: BoundaryReason
    public var endReason: BoundaryReason
    /// Best known date, once resolution has run. Nil until then.
    public var date: DatedStamp?
    /// Event name, usually inherited from the source filename.
    public var eventName: String?
    /// Cleared in the review UI to skip a segment on export.
    public var isEnabled: Bool

    public init(
        id: UUID = UUID(),
        start: Double,
        end: Double,
        startReason: BoundaryReason,
        endReason: BoundaryReason,
        date: DatedStamp? = nil,
        eventName: String? = nil,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.start = start
        self.end = end
        self.startReason = startReason
        self.endReason = endReason
        self.date = date
        self.eventName = eventName
        self.isEnabled = isEnabled
    }

    public var duration: Double { end - start }
}

/// What the media backend could work out about a source file.
public struct MediaInfo: Codable, Equatable, Sendable {
    public var duration: Double
    public var videoCodec: String
    public var width: Int
    public var height: Int
    public var nominalFrameRate: Double
    public var hasAudio: Bool
    /// File extension the exporter should use so the container can legally
    /// hold this codec without re-encoding.
    public var passthroughFileExtension: String
    public var creationDate: Date?

    public init(
        duration: Double,
        videoCodec: String,
        width: Int,
        height: Int,
        nominalFrameRate: Double,
        hasAudio: Bool,
        passthroughFileExtension: String,
        creationDate: Date? = nil
    ) {
        self.duration = duration
        self.videoCodec = videoCodec
        self.width = width
        self.height = height
        self.nominalFrameRate = nominalFrameRate
        self.hasAudio = hasAudio
        self.passthroughFileExtension = passthroughFileExtension
        self.creationDate = creationDate
    }
}

/// Everything known about one tape.
public struct TapeAnalysis: Codable, Sendable {
    public var sourceURL: URL
    public var info: MediaInfo
    public var samples: [FrameSample]
    public var segments: [Segment]
    /// Event name parsed from the source filename, offered to every segment.
    public var tapeEventName: String?
    /// Catalogue number from the filename — `07`, `20A`.
    public var tapeNumber: String?
    /// The span the label claims the tape covers. Bounds every date on it.
    public var dateRange: FilenameDateRange?
    /// Possible boundaries that were not cut automatically.
    public var suggestedCuts: [SuggestedCut]
    /// Stretches of picture too short to count as a recording. Not exported,
    /// but kept visible so nothing disappears without being seen.
    public var setAside: [Segment]

    public init(
        sourceURL: URL,
        info: MediaInfo,
        samples: [FrameSample],
        segments: [Segment],
        tapeEventName: String? = nil,
        tapeNumber: String? = nil,
        dateRange: FilenameDateRange? = nil,
        suggestedCuts: [SuggestedCut] = [],
        setAside: [Segment] = []
    ) {
        self.sourceURL = sourceURL
        self.info = info
        self.samples = samples
        self.segments = segments
        self.tapeEventName = tapeEventName
        self.tapeNumber = tapeNumber
        self.dateRange = dateRange
        self.suggestedCuts = suggestedCuts
        self.setAside = setAside
    }
}

public enum VHSError: LocalizedError {
    case unreadableAsset(URL, String)
    case noVideoTrack(URL)
    case unsupportedForPassthrough(String)
    case exportFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unreadableAsset(let url, let detail):
            return """
            Could not open \(url.lastPathComponent): \(detail)
            If QuickTime Player cannot open it either, the container is not \
            supported natively and needs converting first.
            """
        case .noVideoTrack(let url):
            return "\(url.lastPathComponent) has no video track."
        case .unsupportedForPassthrough(let codec):
            return "Cannot copy \(codec) into a supported container without re-encoding."
        case .exportFailed(let detail):
            return "Export failed: \(detail)"
        }
    }
}
