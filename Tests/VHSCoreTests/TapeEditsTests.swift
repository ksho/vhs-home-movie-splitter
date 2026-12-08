import XCTest
@testable import VHSCore

final class TapeEditsTests: XCTestCase {

    private let settings = DetectionSettings.default

    /// A ten-minute tape with two automatic gaps (100-104 and 300-304), a
    /// clock-jump suggestion at 200 and a short blank at 450-451 that is only
    /// suggested.
    private func makeAnalysis(
        duration: Double = 600,
        gaps: [Gap]? = nil,
        suggestions: [SuggestedCut]? = nil
    ) -> TapeAnalysis {
        let defaultGaps: [Gap] = [
            Gap(start: 100, end: 104, kind: .black, audio: .silent),
            Gap(start: 300, end: 304, kind: .black, audio: .silent),
            Gap(start: 450, end: 451, kind: .black),
        ]
        let defaultSuggestions: [SuggestedCut] = [
            SuggestedCut(time: 200, reason: .clockJump, detail: "clock"),
            SuggestedCut(time: 450.5, reason: .blackGap, detail: "short blank"),
        ]
        let allGaps = gaps ?? defaultGaps
        let allSuggestions = suggestions ?? defaultSuggestions

        let info = MediaInfo(
            duration: duration,
            videoCodec: "avc1",
            width: 720,
            height: 480,
            nominalFrameRate: 29.97,
            hasAudio: true,
            passthroughFileExtension: "mp4"
        )
        let automatic = allGaps.filter { GapDetector.isAutomaticCut($0, settings: settings) }
        let segments = GapDetector.partition(gaps: automatic, duration: duration, settings: settings)
        return TapeAnalysis(
            sourceURL: URL(fileURLWithPath: "/tmp/tape.mp4"),
            info: info,
            samples: [],
            segments: segments,
            suggestedCuts: allSuggestions,
            gaps: allGaps
        )
    }

    private func blankRanges(_ ledger: CoverageLedger) -> [TimeRange] {
        var ranges: [TimeRange] = []
        for entry in ledger.entries {
            if case .discardedBlank = entry.kind { ranges.append(entry.range) }
        }
        return ranges
    }

    private func assertLedgerClean(_ edited: EditedTape, file: StaticString = #filePath, line: UInt = #line) {
        let report = edited.analysis.ledger.check()
        XCTAssertTrue(report.isClean, "ledger: \(report)", file: file, line: line)
    }

    func testAcceptingASuggestedCutSplitsOneSegmentIntoTwo() {
        let analysis = makeAnalysis()
        XCTAssertEqual(analysis.segments.count, 3)

        let edited = TapeEditor.apply([.acceptSuggestion(at: 200)], to: analysis, settings: settings)
        let segments = edited.analysis.segments

        XCTAssertEqual(segments.count, 4)
        XCTAssertEqual(segments[1].end, 200, accuracy: 1e-9)
        XCTAssertEqual(segments[2].start, 200, accuracy: 1e-9)
        XCTAssertEqual(segments[1].endReason, .clockJump)
        XCTAssertEqual(edited.analysis.suggestedCuts.count, 1)
        XCTAssertTrue(edited.orphaned.isEmpty)
        assertLedgerClean(edited)
    }

    func testAcceptingASuggestionFromAShortBlankCutsOutThatBlank() {
        let edited = TapeEditor.apply([.acceptSuggestion(at: 450.5)], to: makeAnalysis(), settings: settings)
        XCTAssertEqual(edited.analysis.segments.count, 4)
        XCTAssertTrue(edited.orphaned.isEmpty)
        assertLedgerClean(edited)
    }

    private func darkSceneWithSoundAnalysis() -> TapeAnalysis {
        let gaps: [Gap] = [Gap(start: 300, end: 304, kind: .black, audio: .sound)]
        let suggestions: [SuggestedCut] = [SuggestedCut(time: 302, reason: .blackGap, detail: "dark")]
        return makeAnalysis(gaps: gaps, suggestions: suggestions)
    }

    func testALongBlackGapWithSoundIsNotCutUntilTheSuggestionIsAccepted() {
        let analysis = darkSceneWithSoundAnalysis()
        XCTAssertEqual(analysis.segments.count, 1)

        let edited = TapeEditor.apply([], to: analysis, settings: settings)

        XCTAssertEqual(edited.analysis.segments.count, 1)
        XCTAssertEqual(edited.analysis.segments[0].start, 0, accuracy: 1e-9)
        XCTAssertEqual(edited.analysis.segments[0].end, 600, accuracy: 1e-9)
        XCTAssertEqual(edited.analysis.suggestedCuts.count, 1)
        XCTAssertTrue(edited.orphaned.isEmpty)
        assertLedgerClean(edited)
    }

    func testAcceptingTheSuggestionForALongBlackGapWithSoundRemovesTheGap() {
        let edited = TapeEditor.apply(
            [.acceptSuggestion(at: 302)],
            to: darkSceneWithSoundAnalysis(),
            settings: settings
        )
        let segments = edited.analysis.segments

        XCTAssertEqual(segments.count, 2)
        XCTAssertLessThan(segments[0].end, segments[1].start)
        XCTAssertEqual(segments[0].end, 300.5, accuracy: 1e-9)
        XCTAssertEqual(segments[1].start, 303.5, accuracy: 1e-9)
        XCTAssertTrue(edited.analysis.suggestedCuts.isEmpty)
        XCTAssertTrue(edited.orphaned.isEmpty)
        assertLedgerClean(edited)
    }

    func testRejectingAGapCutMergesNeighboursAroundTheWholeGap() {
        let edited = TapeEditor.apply([.rejectCut(at: 102)], to: makeAnalysis(), settings: settings)
        let segments = edited.analysis.segments

        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments[0].start, 0, accuracy: 1e-9)
        // The first segment now runs straight through the rejected gap and
        // on to the next one.
        XCTAssertGreaterThan(segments[0].end, 104)
        XCTAssertLessThan(segments[0].end, 304)
        XCTAssertTrue(edited.orphaned.isEmpty)

        // Only the other gap is still discarded blank.
        let blank = blankRanges(edited.analysis.ledger)
        XCTAssertEqual(blank.count, 1)
        XCTAssertGreaterThan(blank[0].start, 300)
        assertLedgerClean(edited)
    }

    func testAddingACutMidSegmentCreatesTwoSegmentsAndMovingItChangesBoth() {
        let analysis = makeAnalysis()

        let added = TapeEditor.apply([.addCut(at: 50)], to: analysis, settings: settings)
        XCTAssertEqual(added.analysis.segments.count, 4)
        XCTAssertEqual(added.analysis.segments[0].end, 50, accuracy: 1e-9)
        XCTAssertEqual(added.analysis.segments[1].start, 50, accuracy: 1e-9)
        XCTAssertEqual(added.analysis.segments[0].endReason, .userCut)
        assertLedgerClean(added)

        let moved = TapeEditor.apply(
            [.addCut(at: 50), .moveCut(from: 50, to: 70)],
            to: analysis,
            settings: settings
        )
        XCTAssertEqual(moved.analysis.segments.count, 4)
        XCTAssertEqual(moved.analysis.segments[0].end, 70, accuracy: 1e-9)
        XCTAssertEqual(moved.analysis.segments[1].start, 70, accuracy: 1e-9)
        XCTAssertTrue(moved.orphaned.isEmpty)
        assertLedgerClean(moved)
    }

    func testExcludingASegmentMovesItToExcludedByUserInTheLedger() {
        let analysis = makeAnalysis()
        let middle = analysis.segments[1]
        let exclude = TapeEdit.excludeSegment(at: 200, start: middle.start, end: middle.end)
        let edited = TapeEditor.apply([exclude], to: analysis, settings: settings)

        XCTAssertFalse(edited.analysis.segments[1].isEnabled)
        XCTAssertTrue(edited.orphaned.isEmpty)
        var excluded: [TimeRange] = []
        for entry in edited.analysis.ledger.entries {
            if case .excludedByUser = entry.kind { excluded.append(entry.range) }
        }
        XCTAssertEqual(excluded.count, 1)
        XCTAssertEqual(excluded[0].start, edited.analysis.segments[1].start, accuracy: 1e-9)
        assertLedgerClean(edited)

        let restored = TapeEditor.apply(
            [exclude, .includeSegment(at: 200)],
            to: analysis,
            settings: settings
        )
        XCTAssertTrue(restored.analysis.segments[1].isEnabled)
    }

    func testRejectingTheCutNextToAnExcludedSegmentOrphansTheExclusion() {
        let analysis = makeAnalysis()
        let middle = analysis.segments[1]
        let exclude = TapeEdit.excludeSegment(at: 200, start: middle.start, end: middle.end)

        // The cut at 300-304 goes, so the excluded segment merges into the
        // one after it. The merged segment must stay in the export.
        let edited = TapeEditor.apply([exclude, .rejectCut(at: 302)], to: analysis, settings: settings)

        XCTAssertEqual(edited.analysis.segments.count, 2)
        for segment in edited.analysis.segments {
            XCTAssertTrue(segment.isEnabled)
        }
        XCTAssertEqual(edited.orphaned, [exclude])
        assertLedgerClean(edited)
    }

    func testARenamedSegmentKeepsItsNameWhenAnEarlierCutIsRejected() {
        let analysis = makeAnalysis()

        let before = TapeEditor.apply([.renameSegment(at: 450, name: "Beach")], to: analysis, settings: settings)
        XCTAssertEqual(before.analysis.segments[2].name, "Beach")

        let after = TapeEditor.apply(
            [.renameSegment(at: 450, name: "Beach"), .rejectCut(at: 102)],
            to: analysis,
            settings: settings
        )
        XCTAssertEqual(after.analysis.segments.count, 2)
        XCTAssertEqual(after.analysis.segments[1].name, "Beach")
        XCTAssertNil(after.analysis.segments[0].name)
        assertLedgerClean(after)
    }

    func testARejectionStillAppliesWhenReanalysisMovesTheCutByAFewTenths() {
        let original = makeAnalysis(
            duration: 1000,
            gaps: [Gap(start: 748, end: 752, kind: .black, audio: .silent)],
            suggestions: []
        )
        let reanalysed = makeAnalysis(
            duration: 1000,
            gaps: [Gap(start: 748.4, end: 752.4, kind: .black, audio: .silent)],
            suggestions: []
        )
        let edits: [TapeEdit] = [.rejectCut(at: 750.0)]

        XCTAssertEqual(TapeEditor.apply(edits, to: original, settings: settings).analysis.segments.count, 1)

        let edited = TapeEditor.apply(edits, to: reanalysed, settings: settings)
        XCTAssertEqual(reanalysed.segments.count, 2)
        XCTAssertEqual(edited.analysis.segments.count, 1)
        XCTAssertTrue(edited.orphaned.isEmpty)
        assertLedgerClean(edited)
    }

    func testARejectionWithNoCutWithinASecondIsOrphanedAndChangesNothing() {
        let analysis = makeAnalysis()
        let edit = TapeEdit.rejectCut(at: 700)

        let edited = TapeEditor.apply([edit], to: analysis, settings: settings)

        XCTAssertEqual(edited.orphaned, [edit])
        XCTAssertEqual(edited.analysis.segments.count, analysis.segments.count)
        for (original, result) in zip(analysis.segments, edited.analysis.segments) {
            XCTAssertEqual(original.start, result.start, accuracy: 1e-9)
            XCTAssertEqual(original.end, result.end, accuracy: 1e-9)
        }
        XCTAssertEqual(edited.analysis.suggestedCuts, analysis.suggestedCuts)
        assertLedgerClean(edited)
    }

    func testEditsInsideAnActiveGapOrOffTheTapeAreOrphaned() {
        let analysis = makeAnalysis()
        let edits: [TapeEdit] = [
            .addCut(at: 102),
            .addCut(at: 0),
            .moveCut(from: 102, to: 700),
            .excludeSegment(at: 5000, start: 4990, end: 5010),
        ]
        let edited = TapeEditor.apply(edits, to: analysis, settings: settings)
        XCTAssertEqual(edited.orphaned, edits)
        XCTAssertEqual(edited.analysis.segments.count, analysis.segments.count)
        assertLedgerClean(edited)
    }

    func testUnchangedSegmentsKeepTheirDate() {
        var analysis = makeAnalysis()
        let stamp = DatedStamp(stamp: BurnInStamp(year: 1992, month: 4, day: 5), source: .burnIn, confidence: 1)
        analysis.segments[2].date = stamp

        let edited = TapeEditor.apply([.rejectCut(at: 102)], to: analysis, settings: settings)
        XCTAssertEqual(edited.analysis.segments[1].date, stamp)
        XCTAssertNil(edited.analysis.segments[0].date)
    }
}
