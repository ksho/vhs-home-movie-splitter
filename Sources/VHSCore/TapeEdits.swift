import Foundation

/// One review decision about a tape.
///
/// A tape is an ordered list of cuts over its duration, and segments are
/// whatever lies between them. So merging two segments is rejecting the cut
/// between them, and splitting one is adding a cut. Every edit is anchored to
/// a time in the source rather than to a position or an identifier, because
/// those change whenever the tape is analysed again.
public enum TapeEdit: Codable, Equatable, Sendable {
    /// Turn the suggested cut near `at` into a real cut.
    case acceptSuggestion(at: Double)
    /// Remove the cut near `at`, merging the segments on either side.
    case rejectCut(at: Double)
    /// Cut the segment containing `at` in two.
    case addCut(at: Double)
    /// Move the cut near `from` to `to`.
    case moveCut(from: Double, to: Double)
    /// Skip the segment containing `at` on export. `start` and `end` are the
    /// edges the segment had when it was excluded; the exclusion applies only
    /// to a segment that still has those edges, so it can never leave out a
    /// larger segment that the original one has since merged into.
    case excludeSegment(at: Double, start: Double, end: Double)
    /// Undo an exclusion of the segment containing `at`.
    case includeSegment(at: Double)
    /// Name the segment containing `at`. An empty name clears it.
    case renameSegment(at: Double, name: String)
}

/// A tape with its edits applied.
public struct EditedTape: Sendable {
    public var analysis: TapeAnalysis
    /// Edits that matched nothing, in log order. They change nothing, and are
    /// kept in the log so they stay visible rather than vanishing when
    /// detection moves a cut out from under them.
    public var orphaned: [TapeEdit]

    public init(analysis: TapeAnalysis, orphaned: [TapeEdit]) {
        self.analysis = analysis
        self.orphaned = orphaned
    }
}

public enum TapeEditor {

    /// How far a re-detected cut may sit from where an edit remembers it, in
    /// seconds, and still be the same cut.
    public static let matchTolerance = 1.0

    private enum Origin {
        case detected
        case suggested
        case added
    }

    /// A place the tape may be cut. Everything the edits can touch is one of
    /// these, active or not.
    private struct Candidate {
        var time: Double
        /// The blank stretch this cut removes, when there is one.
        var gap: Gap?
        var reason: BoundaryReason
        var origin: Origin
        var isActive: Bool
        var suggestion: SuggestedCut?

        /// A cut at a blank stretch is matched anywhere along the stretch,
        /// since re-detection may pick a different point inside it.
        func distance(to target: Double) -> Double {
            if let gap {
                if target < gap.start { return gap.start - target }
                if target > gap.end { return target - gap.end }
                return 0
            }
            return abs(time - target)
        }
    }

    /// Replays `edits`, in order, over the analysis.
    ///
    /// The analysis should be one made without applying suggestions, so its
    /// own segments are only the automatic cuts. Cut edits are applied first,
    /// in log order; edits to segments are then applied to the resulting
    /// segments, so a name outlives any later change to the cuts around it. An
    /// exclusion also outlives them, but only while the segment keeps the edges
    /// it had; once it has merged into another it is orphaned and the footage
    /// stays included.
    ///
    /// Segments whose edges are unchanged keep their date. A segment whose
    /// edges moved has no date until the dates are read again, because a date
    /// read for a different stretch of tape would be a guess.
    public static func apply(
        _ edits: [TapeEdit],
        to analysis: TapeAnalysis,
        settings: DetectionSettings = .default
    ) -> EditedTape {
        let duration = analysis.info.duration
        var candidates = initialCandidates(for: analysis, settings: settings)
        var orphanedIndexes: [Int] = []

        for (editIndex, edit) in edits.enumerated() {
            var matched = true
            switch edit {
            case .acceptSuggestion(let time):
                let found = nearest(candidates, to: time) { $0.origin == .suggested && !$0.isActive }
                if let found {
                    candidates[found].isActive = true
                } else {
                    matched = false
                }

            case .rejectCut(let time):
                let found = nearest(candidates, to: time) { $0.isActive }
                if let found {
                    if candidates[found].origin == .added {
                        candidates.remove(at: found)
                    } else {
                        candidates[found].isActive = false
                    }
                } else {
                    matched = false
                }

            case .addCut(let time):
                let usable = time > 0 && time < duration
                if usable && !isInsideActiveGap(candidates, time: time, excluding: nil) {
                    candidates.append(Candidate(
                        time: time,
                        gap: nil,
                        reason: .userCut,
                        origin: .added,
                        isActive: true,
                        suggestion: nil
                    ))
                } else {
                    matched = false
                }

            case .moveCut(let from, let to):
                let found = nearest(candidates, to: from) { $0.isActive }
                let usable = to > 0 && to < duration
                if let found, usable,
                   !isInsideActiveGap(candidates, time: to, excluding: found) {
                    // A moved cut is a point cut from then on: the blank it
                    // used to remove stays inside a segment.
                    candidates[found].time = to
                    candidates[found].gap = nil
                    candidates[found].origin = .added
                    candidates[found].suggestion = nil
                } else {
                    matched = false
                }

            case .excludeSegment, .includeSegment, .renameSegment:
                break
            }
            if !matched { orphanedIndexes.append(editIndex) }
        }

        var activeGaps: [Gap] = []
        var points: [SuggestedCut] = []
        for candidate in candidates where candidate.isActive {
            if let gap = candidate.gap {
                activeGaps.append(gap)
            } else {
                points.append(SuggestedCut(time: candidate.time, reason: candidate.reason))
            }
        }
        var segments = GapDetector.partition(
            gaps: activeGaps,
            duration: duration,
            acceptedCuts: points,
            settings: settings
        )

        for index in segments.indices {
            segments[index].date = unchangedDate(for: segments[index], in: analysis.segments)
        }

        for (editIndex, edit) in edits.enumerated() {
            switch edit {
            case .excludeSegment(let time, let start, let end):
                // Applied only to a segment with the recorded edges. If a
                // neighbouring cut has since gone, the segment has merged into
                // a larger one, and leaving that out would drop footage the
                // edit never named.
                if let found = segmentIndex(segments, at: time),
                   abs(segments[found].start - start) <= matchTolerance,
                   abs(segments[found].end - end) <= matchTolerance {
                    segments[found].isEnabled = false
                } else {
                    orphanedIndexes.append(editIndex)
                }
            case .includeSegment(let time):
                if let found = segmentIndex(segments, at: time) {
                    segments[found].isEnabled = true
                } else {
                    orphanedIndexes.append(editIndex)
                }
            case .renameSegment(let time, let name):
                if let found = segmentIndex(segments, at: time) {
                    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    segments[found].name = trimmed.isEmpty ? nil : trimmed
                } else {
                    orphanedIndexes.append(editIndex)
                }
            case .acceptSuggestion, .rejectCut, .addCut, .moveCut:
                break
            }
        }

        var remaining: [SuggestedCut] = []
        for candidate in candidates where candidate.origin == .suggested && !candidate.isActive {
            if let suggestion = candidate.suggestion { remaining.append(suggestion) }
        }
        remaining.sort { $0.time < $1.time }

        var result = analysis
        result.segments = segments
        result.suggestedCuts = remaining

        let orphaned: [TapeEdit] = orphanedIndexes.sorted().map { edits[$0] }
        return EditedTape(analysis: result, orphaned: orphaned)
    }

    // MARK: - Helpers

    private static func initialCandidates(
        for analysis: TapeAnalysis,
        settings: DetectionSettings
    ) -> [Candidate] {
        var candidates: [Candidate] = []

        // Only a gap the pipeline would cut by itself starts out cut. A long
        // black gap with sound is a suggestion, like a short one.
        for gap in analysis.gaps where GapDetector.isAutomaticCut(gap, settings: settings) {
            candidates.append(Candidate(
                time: gap.midpoint,
                gap: gap,
                reason: gap.reason,
                origin: .detected,
                isActive: true,
                suggestion: nil
            ))
        }

        for cut in analysis.suggestedCuts {
            // A suggestion made from a blank stretch that is not cut
            // automatically removes that stretch when accepted, as accepting
            // every suggestion does.
            var containing: Gap?
            for gap in analysis.gaps where !GapDetector.isAutomaticCut(gap, settings: settings) {
                if gap.contains(cut.time) {
                    containing = gap
                    break
                }
            }
            candidates.append(Candidate(
                time: cut.time,
                gap: containing,
                reason: cut.reason,
                origin: .suggested,
                isActive: false,
                suggestion: cut
            ))
        }
        return candidates
    }

    private static func nearest(
        _ candidates: [Candidate],
        to time: Double,
        matching include: (Candidate) -> Bool
    ) -> Int? {
        var best: Int?
        var bestDistance = matchTolerance
        for (index, candidate) in candidates.enumerated() where include(candidate) {
            let distance = candidate.distance(to: time)
            if distance <= bestDistance {
                best = index
                bestDistance = distance
            }
        }
        return best
    }

    /// A cut placed inside a stretch that is already being cut away would
    /// have no effect, so it is treated as matching nothing.
    private static func isInsideActiveGap(
        _ candidates: [Candidate],
        time: Double,
        excluding skipped: Int?
    ) -> Bool {
        for (index, candidate) in candidates.enumerated() {
            if index == skipped || !candidate.isActive { continue }
            guard let gap = candidate.gap else { continue }
            if gap.contains(time) { return true }
        }
        return false
    }

    private static func segmentIndex(_ segments: [Segment], at time: Double) -> Int? {
        var best: Int?
        var bestDistance = matchTolerance
        for (index, segment) in segments.enumerated() {
            var distance = 0.0
            if time < segment.start {
                distance = segment.start - time
            } else if time > segment.end {
                distance = time - segment.end
            }
            if distance <= bestDistance {
                best = index
                bestDistance = distance
            }
        }
        return best
    }

    private static func unchangedDate(for segment: Segment, in originals: [Segment]) -> DatedStamp? {
        for original in originals {
            if abs(original.start - segment.start) < 1e-6 && abs(original.end - segment.end) < 1e-6 {
                return original.date
            }
        }
        return nil
    }
}
