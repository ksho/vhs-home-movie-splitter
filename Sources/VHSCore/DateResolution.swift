import Foundation

/// One legible timestamp, and where in the tape it was seen.
public struct StampObservation: Equatable, Sendable {
    public var time: Double
    public var stamp: BurnInStamp

    public init(time: Double, stamp: BurnInStamp) {
        self.time = time
        self.stamp = stamp
    }
}

/// Decides what date each segment gets, and finds boundaries the picture alone
/// cannot reveal.
public enum DateResolver {

    /// How many frames must agree before a burned-in date is believed. A
    /// single frame is not enough — analog noise produces plausible misreads,
    /// and a wrong date is worse than no date because it looks authoritative.
    public static let minimumAgreeingFrames = 2

    // MARK: - Per-segment dates

    /// Discards readings the tape label says are impossible.
    ///
    /// A cassette labelled `7-6-90 - 12-12-90` cannot contain footage from
    /// 1996, so a reading of 1996 is a misread — and worth dropping before it
    /// can win a vote or, worse, manufacture a clock-jump boundary.
    public static func plausible(
        _ observations: [StampObservation],
        within range: FilenameDateRange?
    ) -> [StampObservation] {
        guard let range else { return observations }
        return observations.filter { range.contains($0.stamp) }
    }

    /// Picks the best available date for one segment.
    ///
    /// Burn-in beats an exact filename date beats a range's opening date beats
    /// the file's own timestamp — the order in which they are actually
    /// evidence of when the recording happened.
    ///
    /// The range case matters most in practice. `7-6-90 - 12-12-90` covers a
    /// whole cassette, so it dates no single recording on it; the opening date
    /// is used to keep things sorted and ordered, and marked `est` so it never
    /// passes for a reading.
    public static func resolve(
        observations: [StampObservation],
        filenameRange: FilenameDateRange?,
        fileCreationDate: Date?
    ) -> DatedStamp? {
        if let voted = vote(on: plausible(observations, within: filenameRange)) {
            return voted
        }
        if let exact = filenameRange?.singleExactDate {
            return DatedStamp(stamp: exact, source: .filename, confidence: 1.0)
        }
        if let filenameRange {
            return DatedStamp(
                stamp: filenameRange.start.earliest,
                source: .filenameRange,
                confidence: 0.5
            )
        }
        return SegmentNamer.fallbackStamp(from: fileCreationDate)
    }

    /// Modal date across the sampled frames, with the clock from the earliest
    /// frame that carried one.
    public static func vote(on observations: [StampObservation]) -> DatedStamp? {
        guard !observations.isEmpty else { return nil }

        var tally: [BurnInStamp: Int] = [:]
        for observation in observations {
            tally[observation.stamp.dateOnly, default: 0] += 1
        }

        // Ties broken by the earliest occurrence, so a stable result.
        guard let winner = tally.max(by: { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value < rhs.value }
            let lhsFirst = observations.first { $0.stamp.dateOnly == lhs.key }?.time ?? .infinity
            let rhsFirst = observations.first { $0.stamp.dateOnly == rhs.key }?.time ?? .infinity
            return lhsFirst > rhsFirst
        }) else { return nil }

        guard winner.value >= minimumAgreeingFrames else { return nil }

        // Attach a clock if any agreeing frame had one. The earliest is the
        // closest thing to "when this recording started".
        let clock = observations
            .filter { $0.stamp.dateOnly == winner.key && $0.stamp.hour != nil }
            .min { $0.time < $1.time }?
            .stamp

        let stamp = BurnInStamp(
            year: winner.key.year,
            month: winner.key.month,
            day: winner.key.day,
            hour: clock?.hour,
            minute: clock?.minute
        )

        return DatedStamp(
            stamp: stamp,
            source: .burnIn,
            confidence: Double(winner.value) / Double(observations.count)
        )
    }

    // MARK: - Clock-jump boundaries

    /// Times where the burned-in clock says a new recording started, even
    /// though the picture ran straight through.
    ///
    /// Two recordings made back to back — camera stopped, restarted minutes or
    /// days later, no blank tape between — are invisible to black and noise
    /// detection. The clock is the only witness.
    ///
    /// A discontinuity has to be confirmed by several consecutive frames
    /// before it counts, since one misread digit would otherwise split a tape
    /// at random.
    public static func clockBoundaries(
        from observations: [StampObservation],
        toleranceMinutes: Int = 5,
        minimumConfirmations: Int = 2
    ) -> [Double] {
        let sorted = observations.sorted { $0.time < $1.time }
        guard sorted.count > minimumConfirmations else { return [] }

        var boundaries: [Double] = []

        for index in 1..<sorted.count {
            let previous = sorted[index - 1]
            let current = sorted[index]
            guard isDiscontinuous(
                from: previous,
                to: current,
                toleranceMinutes: toleranceMinutes
            ) else { continue }

            // The new reading has to hold for a few frames. One frame agreeing
            // with itself proves nothing.
            let confirmEnd = min(index + minimumConfirmations, sorted.count)
            let confirming = sorted[index..<confirmEnd]
            guard confirming.count >= minimumConfirmations,
                  confirming.allSatisfy({ $0.stamp.dateOnly == current.stamp.dateOnly })
            else { continue }

            // The true cut is somewhere in the unsampled span between the two
            // readings; without finer sampling the midpoint is the honest guess.
            boundaries.append((previous.time + current.time) / 2)
        }

        return boundaries
    }

    static func isDiscontinuous(
        from previous: StampObservation,
        to current: StampObservation,
        toleranceMinutes: Int
    ) -> Bool {
        // A different calendar day is a new recording, full stop.
        if previous.stamp.dateOnly != current.stamp.dateOnly { return true }

        // Same day: compare clocks against how much footage actually elapsed.
        guard let before = absoluteMinutes(previous.stamp),
              let after = absoluteMinutes(current.stamp)
        else { return false }

        let elapsedMinutes = (current.time - previous.time) / 60.0
        let clockDelta = Double(after - before)

        // Ran backwards, or leapt further ahead than the footage can account for.
        if clockDelta < 0 { return true }
        return clockDelta > elapsedMinutes + Double(toleranceMinutes)
    }

    /// Minutes on an absolute timeline, so comparisons survive midnight.
    private static func absoluteMinutes(_ stamp: BurnInStamp) -> Int? {
        guard let minutes = stamp.minutesSinceMidnight else { return nil }
        return stamp.dayNumber * 1440 + minutes
    }
}
