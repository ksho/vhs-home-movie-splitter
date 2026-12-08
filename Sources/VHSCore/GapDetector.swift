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
    /// Mean blue-minus-luma above which a flat, still frame is a blue screen.
    /// Well above a clear sky or a blue wall, well below a signal-less blue.
    public var blueChromaThreshold: Double
    /// A blue screen must be still: frame-to-frame change at or below this.
    public var flatColorDeltaCeiling: Double
    /// Audio at or above this level (RMS, 0...1) is sound, not silence. About
    /// -40 dBFS: above the hiss of a quiet room, below speech.
    public var silenceLevelThreshold: Double

    public static let `default` = DetectionSettings(
        blackLumaThreshold: 0.12,
        blackStdDevCeiling: 0.06,
        noiseStdDevThreshold: 0.22,
        noiseTemporalDeltaThreshold: 0.18,
        minGapDuration: 1.5,
        suggestGapDuration: 0.75,
        minSegmentDuration: 20.0,
        boundaryMargin: 0.5,
        clockJumpToleranceMinutes: 5,
        blueChromaThreshold: 0.45,
        flatColorDeltaCeiling: 0.03,
        silenceLevelThreshold: 0.01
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
        clockJumpToleranceMinutes: Int,
        blueChromaThreshold: Double = 0.45,
        flatColorDeltaCeiling: Double = 0.03,
        silenceLevelThreshold: Double = 0.01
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
        self.blueChromaThreshold = blueChromaThreshold
        self.flatColorDeltaCeiling = flatColorDeltaCeiling
        self.silenceLevelThreshold = silenceLevelThreshold
    }
}

/// What the audio said while a blank stretch lasted.
public enum AudioVerdict: String, Codable, Sendable {
    /// Every reading in the stretch was under the silence threshold.
    case silent
    /// Some reading in the stretch was at or above it.
    case sound
    /// No reading, or a missing one: no audio track, or audio that could not
    /// be decoded. Never taken to mean silence.
    case unknown
}

/// A stretch of non-content between two recordings.
public struct Gap: Codable, Equatable, Sendable {
    public var start: Double
    public var end: Double
    public var kind: FrameClass
    /// What the audio did during the stretch. Only black needs it to decide
    /// whether the stretch is cut automatically.
    public var audio: AudioVerdict

    public init(start: Double, end: Double, kind: FrameClass, audio: AudioVerdict = .unknown) {
        self.start = start
        self.end = end
        self.kind = kind
        self.audio = audio
    }

    public var duration: Double { end - start }
    public var midpoint: Double { (start + end) / 2 }

    public func contains(_ time: Double) -> Bool { time >= start && time <= end }

    public var reason: BoundaryReason {
        switch kind {
        case .noise: return .noiseGap
        case .flatColor: return .blueGap
        case .black, .content: return .blackGap
        }
    }
}

public enum GapDetector {

    public static func classify(_ sample: FrameSample, settings: DetectionSettings) -> FrameClass {
        // Checked before black: a saturated blue is dark in luma, so it would
        // otherwise pass for black. Black itself has no blue chroma, and a
        // bright flat wall has none either, so neither is taken for this.
        if sample.blueChroma >= settings.blueChromaThreshold,
           sample.stdDevLuma <= settings.blackStdDevCeiling,
           sample.temporalDelta <= settings.flatColorDeltaCeiling {
            return .flatColor
        }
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

        /// `reachesNext` is false when the run stops because the samples stop
        /// or the picture of the next sample is unknown, not because picture
        /// returned.
        func closeRun(endingBefore requestedIndex: Int, reachesNext requestedReachesNext: Bool) {
            guard let first = runStart else { return }
            runStart = nil
            var index = requestedIndex
            var reachesNext = requestedReachesNext

            // The first bright frame after a blank differs completely from the
            // black before it, so it can read as snow. One noise sample at the
            // end of a run that was otherwise black or flat colour is picture
            // arriving, not part of the run.
            if index - first >= 2, classify(samples[index - 1], settings: settings) == .noise {
                var earlierAreBlank = true
                for earlier in first..<(index - 1) {
                    let earlierClass = classify(samples[earlier], settings: settings)
                    if earlierClass != .black && earlierClass != .flatColor {
                        earlierAreBlank = false
                        break
                    }
                }
                if earlierAreBlank {
                    index -= 1
                    reachesNext = true
                }
            }

            // A run's span reaches to the next sample, since the gap persisted
            // through the interval that sample terminates. At the head of the
            // file it reaches back to 0 only when the first sample is close
            // enough to 0 to vouch for the time before it.
            let reachesHead = first == 0 && samples[0].time <= spacingLimit
            let start = reachesHead ? 0.0 : samples[first].time
            var end = samples[index - 1].time
            if reachesNext, index < samples.count {
                end = samples[index].time
            } else if index >= samples.count, let duration, duration - end <= spacingLimit {
                end = max(end, duration)
            }
            guard end - start >= threshold else { return }

            // Snow needs at least two noise samples in the run (or a run that
            // is that one sample): a lone noise-looking frame is not snow. Blue
            // needs most of the run: one blue frame in a dark stretch is not a
            // blue screen.
            let runLength = index - first
            var noiseCount = 0
            var flatCount = 0
            for member in first..<index {
                let memberClass = classify(samples[member], settings: settings)
                if memberClass == .noise {
                    noiseCount += 1
                } else if memberClass == .flatColor {
                    flatCount += 1
                }
            }
            let kind: FrameClass
            if noiseCount >= 2 || (runLength == 1 && noiseCount == 1) {
                kind = .noise
            } else if flatCount * 2 > runLength {
                kind = .flatColor
            } else {
                kind = .black
            }
            let verdict = audioVerdict(for: samples[first..<index], settings: settings)
            gaps.append(Gap(start: start, end: end, kind: kind, audio: verdict))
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
            }
        }
        closeRun(endingBefore: samples.count, reachesNext: false)

        return gaps
    }

    /// Whether the audio was silent for the whole of a blank run.
    ///
    /// The first and last readings of a run are left out when there are
    /// three or more: their windows reach across the edge of the run into
    /// the recording beside it. A missing reading anywhere makes the answer
    /// unknown, never silent.
    static func audioVerdict(for run: ArraySlice<FrameSample>, settings: DetectionSettings) -> AudioVerdict {
        var inside = run
        if inside.count >= 3 {
            inside = inside.dropFirst().dropLast()
        }
        guard !inside.isEmpty else { return .unknown }

        var loudest = 0.0
        for sample in inside {
            guard let level = sample.audioLevel else { return .unknown }
            loudest = max(loudest, level)
        }
        return loudest < settings.silenceLevelThreshold ? .silent : .sound
    }

    /// Whether a gap is cut without anyone asking. Snow and a blue screen are
    /// unmistakable. Black alone is not: a lens cap or a dark room is black
    /// too, so it counts only together with silent audio. Everything else is
    /// left as a suggestion for a person to decide.
    public static func isAutomaticCut(_ gap: Gap, settings: DetectionSettings) -> Bool {
        guard gap.duration >= settings.minGapDuration else { return false }
        switch gap.kind {
        case .noise, .flatColor: return true
        case .black: return gap.audio == .silent
        case .content: return false
        }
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
            let insideGap = gaps.contains { $0.contains(cut.time) }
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
        let automatic = findGaps(in: samples, settings: settings, duration: duration).filter {
            isAutomaticCut($0, settings: settings)
        }
        return partition(
            gaps: automatic,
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
