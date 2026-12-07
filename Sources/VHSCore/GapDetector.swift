import Foundation

/// Everything tunable about detection. Defaults are starting points, not
/// gospel — run `vhssplit plot` on a real tape and adjust against the actual
/// noise floor.
public struct DetectionSettings: Codable, Equatable, Sendable {
    /// Below this mean luma a frame may be black. VHS black floats well above
    /// zero, so this is deliberately generous.
    public var blackLumaThreshold: Double
    /// A black frame must also be flat. Above this deviation it is picture,
    /// however dark.
    public var blackStdDevCeiling: Double
    /// Analog snow has extreme spatial deviation.
    public var noiseStdDevThreshold: Double
    /// ...and changes completely frame to frame. Both must hold, which is what
    /// separates snow from a busy but coherent picture.
    public var noiseTemporalDeltaThreshold: Double
    /// A gap at least this long is cut automatically.
    public var minGapDuration: Double
    /// A gap shorter than `minGapDuration` but at least this long is not cut;
    /// it is offered as a suggestion for a person to decide.
    public var suggestGapDuration: Double
    /// Content shorter than this is still exported, but flagged as short so a
    /// person can look at it.
    public var minSegmentDuration: Double
    /// How far a segment reaches *into* the gap on each side. Outward, never
    /// inward: a little black at the ends of a file is harmless, a clipped
    /// first second of a recording is not.
    public var boundaryMargin: Double
    /// A backwards clock jump, or a forward jump exceeding elapsed footage by
    /// more than this many minutes, is suggested as a boundary.
    public var clockJumpToleranceMinutes: Int

    public static let `default` = DetectionSettings(
        blackLumaThreshold: 0.12,
        blackStdDevCeiling: 0.06,
        noiseStdDevThreshold: 0.22,
        noiseTemporalDeltaThreshold: 0.18,
        minGapDuration: 1.5,
        suggestGapDuration: 0.75,
        minSegmentDuration: 20.0,
        boundaryMargin: 0.5,
        clockJumpToleranceMinutes: 5
    )

    public init(
        blackLumaThreshold: Double,
        blackStdDevCeiling: Double,
        noiseStdDevThreshold: Double,
        noiseTemporalDeltaThreshold: Double,
        minGapDuration: Double,
        suggestGapDuration: Double,
        minSegmentDuration: Double,
        boundaryMargin: Double,
        clockJumpToleranceMinutes: Int
    ) {
        self.blackLumaThreshold = blackLumaThreshold
        self.blackStdDevCeiling = blackStdDevCeiling
        self.noiseStdDevThreshold = noiseStdDevThreshold
        self.noiseTemporalDeltaThreshold = noiseTemporalDeltaThreshold
        self.minGapDuration = minGapDuration
        self.suggestGapDuration = suggestGapDuration
        self.minSegmentDuration = minSegmentDuration
        self.boundaryMargin = boundaryMargin
        self.clockJumpToleranceMinutes = clockJumpToleranceMinutes
    }
}

/// A stretch of non-content between two recordings.
public struct Gap: Codable, Equatable, Sendable {
    public var start: Double
    public var end: Double
    public var kind: FrameClass

    public init(start: Double, end: Double, kind: FrameClass) {
        self.start = start
        self.end = end
        self.kind = kind
    }

    public var duration: Double { end - start }
    public var midpoint: Double { (start + end) / 2 }
    public var reason: BoundaryReason { kind == .noise ? .noiseGap : .blackGap }
}

public enum GapDetector {

    public static func classify(_ sample: FrameSample, settings: DetectionSettings) -> FrameClass {
        if sample.meanLuma <= settings.blackLumaThreshold,
           sample.stdDevLuma <= settings.blackStdDevCeiling {
            return .black
        }
        // Both conditions are required. Spatial deviation alone flags any
        // detailed picture; temporal delta alone flags fast motion or a cut.
        // Only snow does both at once.
        if sample.stdDevLuma >= settings.noiseStdDevThreshold,
           sample.temporalDelta >= settings.noiseTemporalDeltaThreshold {
            return .noise
        }
        return .content
    }

    /// The widest spacing between samples that still lets a shortest-possible
    /// gap be seen. Further apart than this, nothing can be said about the
    /// time in between.
    static func maximumSampleSpacing(settings: DetectionSettings) -> Double {
        settings.suggestGapDuration
    }

    /// Stretches of the file that the samples say nothing about: between two
    /// samples further apart than the shortest detectable gap, or at either
    /// end of the file. They are never blank, only unknown.
    public static func findHoles(
        in samples: [FrameSample],
        duration: Double,
        settings: DetectionSettings = .default
    ) -> [TimeRange] {
        let limit = maximumSampleSpacing(settings: settings)
        guard let first = samples.first, let last = samples.last else {
            return duration > 0 ? [TimeRange(start: 0, end: duration)] : []
        }

        var holes: [TimeRange] = []
        if first.time > limit {
            holes.append(TimeRange(start: 0, end: first.time))
        }
        for index in 1..<max(samples.count, 1) {
            let before = samples[index - 1].time
            let after = samples[index].time
            if after - before > limit {
                holes.append(TimeRange(start: before, end: after))
            }
        }
        if duration - last.time > limit {
            holes.append(TimeRange(start: last.time, end: duration))
        }
        return holes
    }

    /// Contiguous runs of non-content lasting at least `minimumDuration`
    /// (default: `settings.minGapDuration`).
    ///
    /// A run never spans a stretch where samples are too far apart to vouch
    /// for the time between them. When `duration` is given, a run that reaches
    /// the last sample extends to the end of the file, so blank tape at the end
    /// is not left as a sliver after the last sample.
    public static func findGaps(
        in samples: [FrameSample],
        settings: DetectionSettings = .default,
        minimumDuration: Double? = nil,
        duration: Double? = nil
    ) -> [Gap] {
        guard samples.count > 1 else { return [] }
        let threshold = minimumDuration ?? settings.minGapDuration
        let spacingLimit = maximumSampleSpacing(settings: settings)

        var gaps: [Gap] = []
        var runStart: Int?
        var sawNoise = false

        /// `reachesNext` is false when the run stops because the samples stop
        /// or the picture of the next sample is unknown, not because picture
        /// returned.
        func closeRun(endingBefore index: Int, reachesNext: Bool) {
            guard let first = runStart else { return }
            runStart = nil
            defer { sawNoise = false }
            // A run's span reaches to the next sample, since the gap persisted
            // through the interval that sample terminates.
            let start = first == 0 ? 0.0 : samples[first].time
            var end = samples[index - 1].time
            if reachesNext, index < samples.count {
                end = samples[index].time
            } else if index >= samples.count, let duration, duration - end <= spacingLimit {
                end = max(end, duration)
            }
            guard end - start >= threshold else { return }
            gaps.append(Gap(start: start, end: end, kind: sawNoise ? .noise : .black))
        }

        for (index, sample) in samples.enumerated() {
            if index > 0, sample.time - samples[index - 1].time > spacingLimit {
                closeRun(endingBefore: index, reachesNext: false)
            }
            let cls = classify(sample, settings: settings)
            if cls == .content {
                closeRun(endingBefore: index, reachesNext: true)
            } else {
                if runStart == nil { runStart = index }
                if cls == .noise { sawNoise = true }
            }
        }
        closeRun(endingBefore: samples.count, reachesNext: false)

        return gaps
    }

    /// Splits a tape at its gaps and at any accepted suggestions.
    ///
    /// Each segment reaches `boundaryMargin` into the gap on either side, but
    /// never past the gap's midpoint — so two neighbours can never overlap,
    /// and whatever imprecision the exporter has lands in dead tape.
    ///
    /// Every stretch that is not blank becomes a segment, however short; one
    /// under `minSegmentDuration` is only flagged short. Blank at the very head
    /// or tail of the tape produces no segment at all. When unsure, do not cut,
    /// and never drop picture.
    public static func partition(
        gaps: [Gap],
        duration: Double,
        acceptedCuts: [SuggestedCut] = [],
        settings: DetectionSettings = .default
    ) -> [Segment] {
        struct Cut {
            var endOfPrevious: Double
            var startOfNext: Double
            var reason: BoundaryReason
        }

        var cuts: [Cut] = gaps.map { (gap: Gap) -> Cut in
            // Blank that begins the file has no recording before it to reach
            // into, and likewise at the end.
            let previousEnd: Double = gap.start <= 0
                ? 0.0
                : min(gap.start + settings.boundaryMargin, gap.midpoint)
            let nextStart: Double = gap.end >= duration
                ? duration
                : max(gap.end - settings.boundaryMargin, gap.midpoint)
            return Cut(endOfPrevious: previousEnd, startOfNext: nextStart, reason: gap.reason)
        }
        for cut in acceptedCuts where cut.time > 0 && cut.time < duration {
            // A suggestion landing inside a detected gap is the same event
            // seen twice; the gap already covers it.
            let insideGap = gaps.contains { cut.time >= $0.start && cut.time <= $0.end }
            if !insideGap {
                cuts.append(Cut(endOfPrevious: cut.time, startOfNext: cut.time, reason: cut.reason))
            }
        }
        cuts.sort { $0.endOfPrevious < $1.endOfPrevious }

        var segments: [Segment] = []

        func append(_ start: Double, _ end: Double, _ startReason: BoundaryReason, _ endReason: BoundaryReason) {
            guard end > start else { return }
            var segment = Segment(start: start, end: end, startReason: startReason, endReason: endReason)
            segment.isShort = segment.duration < settings.minSegmentDuration
            segments.append(segment)
        }

        var cursor = 0.0
        var cursorReason = BoundaryReason.startOfTape
        for cut in cuts {
            append(cursor, cut.endOfPrevious, cursorReason, cut.reason)
            cursor = max(cursor, cut.startOfNext)
            cursorReason = cut.reason
        }
        append(cursor, duration, cursorReason, .endOfTape)

        return segments
    }

    /// Convenience: detect gaps in `samples` and split at them.
    public static func segments(
        from samples: [FrameSample],
        duration: Double,
        clockBoundaries: [Double] = [],
        settings: DetectionSettings = .default
    ) -> [Segment] {
        partition(
            gaps: findGaps(in: samples, settings: settings, duration: duration),
            duration: duration,
            acceptedCuts: clockBoundaries.map { SuggestedCut(time: $0, reason: .clockJump) },
            settings: settings
        )
    }
}

/// Sharpens a coarsely-located gap edge to the exact frame.
///
/// The first pass samples a couple of frames a second, so it knows a gap's
/// edges only to within one sampling interval. Here every frame in a narrow
/// window around the edge is examined, and the edge moves to the first frame
/// that is actually blank (or the first that is actually picture again).
public enum GapRefiner {

    /// `dense` must end inside the gap. Returns the time of the first blank
    /// frame of the unbroken blank run the window ends with.
    public static func refinedStart(
        dense: [FrameSample],
        settings: DetectionSettings
    ) -> Double? {
        let sorted = dense.sorted { $0.time < $1.time }
        guard let last = sorted.last,
              GapDetector.classify(last, settings: settings) != .content
        else { return nil }

        var edge = last.time
        for sample in sorted.reversed() {
            if GapDetector.classify(sample, settings: settings) == .content { break }
            edge = sample.time
        }
        return edge
    }

    /// `dense` must begin inside the gap. Returns the time of the first frame
    /// of picture after the unbroken blank run the window begins with.
    public static func refinedEnd(
        dense: [FrameSample],
        settings: DetectionSettings
    ) -> Double? {
        let sorted = dense.sorted { $0.time < $1.time }
        guard let first = sorted.first,
              GapDetector.classify(first, settings: settings) != .content
        else { return nil }

        return sorted.first { GapDetector.classify($0, settings: settings) == .content }?.time
    }
}
