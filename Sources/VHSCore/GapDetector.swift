import Foundation

/// Everything tunable about detection. Defaults are starting points, not
/// gospel — run `vhssplit plot` on a real tape and adjust against the actual
/// noise floor. Re-detection replays cached samples, so this is cheap to
/// iterate on.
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
    /// Non-content shorter than this is a dark scene or a dropout, not a gap.
    public var minGapDuration: Double
    /// Content shorter than this is junk between recordings.
    public var minSegmentDuration: Double
    /// Trimmed off each end of a kept segment so gap edges do not bleed in.
    public var segmentPadding: Double
    /// A backwards clock jump, or a forward jump exceeding elapsed footage by
    /// more than this many minutes, marks a boundary on its own.
    public var clockJumpToleranceMinutes: Int

    public static let `default` = DetectionSettings(
        blackLumaThreshold: 0.12,
        blackStdDevCeiling: 0.06,
        noiseStdDevThreshold: 0.22,
        noiseTemporalDeltaThreshold: 0.18,
        minGapDuration: 1.5,
        minSegmentDuration: 20.0,
        segmentPadding: 0.25,
        clockJumpToleranceMinutes: 5
    )

    public init(
        blackLumaThreshold: Double,
        blackStdDevCeiling: Double,
        noiseStdDevThreshold: Double,
        noiseTemporalDeltaThreshold: Double,
        minGapDuration: Double,
        minSegmentDuration: Double,
        segmentPadding: Double,
        clockJumpToleranceMinutes: Int
    ) {
        self.blackLumaThreshold = blackLumaThreshold
        self.blackStdDevCeiling = blackStdDevCeiling
        self.noiseStdDevThreshold = noiseStdDevThreshold
        self.noiseTemporalDeltaThreshold = noiseTemporalDeltaThreshold
        self.minGapDuration = minGapDuration
        self.minSegmentDuration = minSegmentDuration
        self.segmentPadding = segmentPadding
        self.clockJumpToleranceMinutes = clockJumpToleranceMinutes
    }
}

/// A stretch of non-content between two recordings.
public struct Gap: Equatable, Sendable {
    public var start: Double
    public var end: Double
    public var kind: FrameClass
    public var duration: Double { end - start }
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

    /// Contiguous runs of non-content that last at least `minGapDuration`.
    public static func findGaps(
        in samples: [FrameSample],
        settings: DetectionSettings = .default
    ) -> [Gap] {
        guard samples.count > 1 else { return [] }

        var gaps: [Gap] = []
        var runStart: Int?
        var sawNoise = false

        func closeRun(endingBefore index: Int) {
            guard let first = runStart else { return }
            runStart = nil
            let last = index - 1
            // A run's span reaches to the next sample, since the gap persisted
            // through the interval that sample terminates.
            let start = samples[first].time
            let end = index < samples.count ? samples[index].time : samples[last].time
            defer { sawNoise = false }
            guard end - start >= settings.minGapDuration else { return }
            gaps.append(Gap(start: start, end: end, kind: sawNoise ? .noise : .black))
        }

        for (index, sample) in samples.enumerated() {
            let cls = classify(sample, settings: settings)
            if cls == .content {
                closeRun(endingBefore: index)
            } else {
                if runStart == nil { runStart = index }
                if cls == .noise { sawNoise = true }
            }
        }
        closeRun(endingBefore: samples.count)

        return gaps
    }

    /// Turns gaps into the segments between them.
    ///
    /// `clockBoundaries` are extra split points contributed by burned-in
    /// timestamps — a date change or a clock that ran backwards. They cut even
    /// where the picture is continuous, which is the only way to catch two
    /// recordings made back to back with no gap between them.
    public static func segments(
        from samples: [FrameSample],
        duration: Double,
        clockBoundaries: [Double] = [],
        settings: DetectionSettings = .default
    ) -> [Segment] {
        let gaps = findGaps(in: samples, settings: settings)

        // Build the boundary list: tape ends, gap midpoints, clock jumps.
        var cuts: [(time: Double, reason: BoundaryReason)] = []
        for gap in gaps {
            cuts.append((gap.start, gap.kind == .noise ? .noiseGap : .blackGap))
            cuts.append((gap.end, gap.kind == .noise ? .noiseGap : .blackGap))
        }
        for time in clockBoundaries where time > 0 && time < duration {
            // A clock jump that lands inside a detected gap is the same event
            // seen twice; the gap already covers it.
            let insideGap = gaps.contains { time >= $0.start && time <= $0.end }
            if !insideGap {
                cuts.append((time, .clockJump))
                cuts.append((time, .clockJump))
            }
        }
        cuts.sort { $0.time < $1.time }

        // Walk the cuts pairwise: content lives between an end-cut and the
        // next start-cut. Seed with the head of the tape.
        var segments: [Segment] = []
        var cursor = 0.0
        var cursorReason = BoundaryReason.startOfTape
        var index = 0

        while index < cuts.count {
            let cutStart = cuts[index]
            // Close the segment running up to this cut.
            appendSegment(
                &segments,
                start: cursor,
                end: cutStart.time,
                startReason: cursorReason,
                endReason: cutStart.reason,
                settings: settings
            )
            // Skip the paired closing cut and resume after it.
            index += 1
            if index < cuts.count {
                cursor = cuts[index].time
                cursorReason = cuts[index].reason
                index += 1
            } else {
                cursor = cutStart.time
                cursorReason = cutStart.reason
            }
        }

        appendSegment(
            &segments,
            start: cursor,
            end: duration,
            startReason: cursorReason,
            endReason: .endOfTape,
            settings: settings
        )

        return segments
    }

    private static func appendSegment(
        _ segments: inout [Segment],
        start: Double,
        end: Double,
        startReason: BoundaryReason,
        endReason: BoundaryReason,
        settings: DetectionSettings
    ) {
        guard end - start >= settings.minSegmentDuration else { return }
        // Pad inward, but never at the tape's own ends — there is nothing
        // there to bleed in from.
        let padStart = startReason == .startOfTape ? start : start + settings.segmentPadding
        let padEnd = endReason == .endOfTape ? end : end - settings.segmentPadding
        guard padEnd > padStart else { return }
        segments.append(
            Segment(
                start: padStart,
                end: padEnd,
                startReason: startReason,
                endReason: endReason
            )
        )
    }
}
