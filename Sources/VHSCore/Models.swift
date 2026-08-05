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
    /// Parsed out of the source filename.
    case filename
    /// The source file's own creation date. A guess, and marked as one.
    case fileCreation
    /// Typed in during review.
    case manual

    public var rank: Int {
        switch self {
        case .manual: return 0
        case .burnIn: return 1
        case .filename: return 2
        case .fileCreation: return 3
        }
    }

    /// Whether a date from this source is good enough to stand unqualified in
    /// a filename. `fileCreation` is not — it gets an `_undated` marker.
    public var isTrustworthy: Bool {
        self != .fileCreation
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

    public init(
        sourceURL: URL,
        info: MediaInfo,
        samples: [FrameSample],
        segments: [Segment],
        tapeEventName: String? = nil
    ) {
        self.sourceURL = sourceURL
        self.info = info
        self.samples = samples
        self.segments = segments
        self.tapeEventName = tapeEventName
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
