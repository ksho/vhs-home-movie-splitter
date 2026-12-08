import Foundation

/// A span of the source file, in seconds.
public struct TimeRange: Codable, Equatable, Sendable {
    public var start: Double
    public var end: Double

    public init(start: Double, end: Double) {
        self.start = start
        self.end = end
    }

    public var duration: Double { end - start }
}

/// What became of every second of the source file.
///
/// Each stretch is exported, excluded by the user, or discarded as blank.
/// Anything else is a hole in the account, and the check reports it, so lost
/// footage cannot go unnoticed.
public struct CoverageLedger: Equatable, Sendable {

    public enum Kind: Equatable, Sendable {
        /// A segment that will be exported; `isShort` only asks for a look.
        case exported(isShort: Bool)
        /// A segment the user switched off.
        case excludedByUser
        /// Dead tape between recordings, of the kind the detector found.
        case discardedBlank(FrameClass)
        /// Footage an exported file stores a second time, because it had to
        /// start on the keyframe before its cut. The one declared overlap:
        /// the time is also in the entry that owns it, and the check does
        /// not count it as a second claim.
        case repeatedFootage
    }

    public struct Entry: Equatable, Sendable {
        public var range: TimeRange
        public var kind: Kind

        public init(range: TimeRange, kind: Kind) {
            self.range = range
            self.kind = kind
        }
    }

    /// What `check` found wrong with the account.
    public struct Report: Equatable, Sendable {
        /// Time no entry accounts for.
        public var uncovered: [TimeRange]
        /// Time more than one entry claims.
        public var doublyCovered: [TimeRange]

        public init(uncovered: [TimeRange], doublyCovered: [TimeRange]) {
            self.uncovered = uncovered
            self.doublyCovered = doublyCovered
        }

        public var isClean: Bool { uncovered.isEmpty && doublyCovered.isEmpty }
    }

    /// The file's duration. Coverage is measured against this, not against
    /// where the last sample happened to fall.
    public var duration: Double
    public var entries: [Entry]
    /// Stretches the analysis could not see. These sit inside entries (they
    /// are exported, not dropped) but mean the tape was not fully analysed.
    public var holes: [TimeRange]

    public init(duration: Double, entries: [Entry], holes: [TimeRange] = []) {
        self.duration = duration
        self.entries = entries
        self.holes = holes
    }

    /// Accounts for the file from its segments and gaps. Whatever part of a
    /// gap a segment does not reach into is the discarded blank.
    public static func build(
        duration: Double,
        segments: [Segment],
        gaps: [Gap],
        holes: [TimeRange] = [],
        repeats: [TimeRange] = []
    ) -> CoverageLedger {
        var entries: [Entry] = []

        for segment in segments {
            let range = TimeRange(start: segment.start, end: segment.end)
            let kind: Kind = segment.isEnabled
                ? .exported(isShort: segment.isShort)
                : .excludedByUser
            entries.append(Entry(range: range, kind: kind))
        }

        let taken: [TimeRange] = segments
            .map { TimeRange(start: $0.start, end: $0.end) }
            .sorted { $0.start < $1.start }

        for gap in gaps {
            let clipped = TimeRange(start: max(gap.start, 0), end: min(gap.end, duration))
            for piece in subtract(taken, from: clipped) {
                entries.append(Entry(range: piece, kind: .discardedBlank(gap.kind)))
            }
        }

        for repeated in repeats where repeated.duration > 0 {
            entries.append(Entry(range: repeated, kind: .repeatedFootage))
        }

        entries.sort { $0.range.start < $1.range.start }
        return CoverageLedger(duration: duration, entries: entries, holes: holes)
    }

    /// How far past a start a keyframe may fall and still count as at it.
    static let keyframeSlack = 0.001

    /// The last keyframe at or before `start`, reading `keyframes` in order
    /// and stopping at the first one past it.
    static func keyframe(atOrBefore start: Double, in keyframes: [Double]) -> Double? {
        var found: Double?
        for time in keyframes {
            if time > start + keyframeSlack { break }
            found = time
        }
        return found
    }

    /// The stretches of earlier footage that `segment`'s file also stores.
    ///
    /// A file cut by copying starts on the keyframe at or before its start,
    /// so it carries whatever lies between that keyframe and the cut. That is
    /// footage of an earlier segment only where the keyframe falls before
    /// that segment's end; a keyframe inside blank tape repeats nothing.
    /// `keyframes` are the source's keyframe times, ascending.
    public static func repeatedRanges(
        for segment: Segment,
        among segments: [Segment],
        keyframes: [Double]
    ) -> [TimeRange] {
        let slack = Self.keyframeSlack
        guard segment.start > slack else { return [] }

        guard let keyframe = Self.keyframe(atOrBefore: segment.start, in: keyframes),
              segment.start - keyframe > slack else { return [] }

        var ranges: [TimeRange] = []
        for other in segments where other.start < segment.start {
            let low = max(keyframe, other.start)
            let high = min(segment.start, other.end)
            if high - low > slack {
                ranges.append(TimeRange(start: low, end: high))
            }
        }
        ranges.sort { $0.start < $1.start }
        return ranges
    }

    /// Finds the time from 0 to the file's duration that no entry accounts
    /// for, and the time that more than one entry claims.
    public func check(tolerance: Double = 1e-6) -> Report {
        var ranges: [TimeRange] = []
        for entry in entries {
            if entry.kind == .repeatedFootage { continue }
            let start = max(entry.range.start, 0)
            let end = min(entry.range.end, duration)
            if end > start {
                ranges.append(TimeRange(start: start, end: end))
            }
        }
        ranges.sort { $0.start < $1.start }

        var uncovered: [TimeRange] = []
        var doubly: [TimeRange] = []
        var reach = 0.0

        for range in ranges {
            if range.start > reach + tolerance {
                uncovered.append(TimeRange(start: reach, end: range.start))
            } else if range.start < reach - tolerance {
                doubly.append(TimeRange(start: range.start, end: min(range.end, reach)))
            }
            reach = max(reach, range.end)
        }
        if duration > reach + tolerance {
            uncovered.append(TimeRange(start: reach, end: duration))
        }

        return Report(uncovered: uncovered, doublyCovered: doubly)
    }

    /// The parts of `range` that none of `taken` (sorted by start) covers.
    private static func subtract(_ taken: [TimeRange], from range: TimeRange) -> [TimeRange] {
        var pieces: [TimeRange] = []
        var cursor = range.start
        for block in taken {
            if block.end <= cursor { continue }
            if block.start >= range.end { break }
            if block.start > cursor {
                pieces.append(TimeRange(start: cursor, end: block.start))
            }
            cursor = max(cursor, block.end)
        }
        if cursor < range.end {
            pieces.append(TimeRange(start: cursor, end: range.end))
        }
        return pieces
    }
}
