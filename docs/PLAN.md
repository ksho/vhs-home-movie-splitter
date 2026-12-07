# Plan — work in progress

> **Status: unfinished, and the package does not build at HEAD.** Nothing in
> this repository has ever been compiled or run: it was written in a Linux
> container with no Swift toolchain. Treat every file as a draft. This
> document is the handoff for whoever (or whichever session) picks it up next.

## What we are building

A Mac app (Apple silicon, Mac App Store) that takes digitised VHS tapes — one
long video file per cassette — and splits each into one file per recording.

Decisions made by the owner, in priority order:

1. **Splitting is the product, and it must be rock solid.** Reliable split
   points, no lost footage. When unsure, do not cut.
2. **Labeling is optional.** A segment gets a date only when a date was read
   off a burned-in camcorder timestamp. Otherwise it keeps the source file's
   name plus its position on the tape. No guessed dates.
3. **Apple frameworks only**, the whole way through: AVFoundation,
   VideoToolbox, Vision. No FFmpeg.
4. **Simple UI**: drop one or many videos, review proposed cuts, export.
5. **Delightful, very Mac-native, subtle.** See "Interface" below.
6. **No re-encoding.** Segments are copied out of the source losslessly.
7. Files are multi-gigabyte; use parallelism where the hardware allows.

Source material: mostly MP4 (H.264) that opens in QuickTime Player. Many tapes
have no burned-in date. Filenames look like
`08. Home Movies 7-6-90 - 12-12-90.mp4` — a catalogue number, a phrase common
to the whole collection, and a date *span* covering the cassette. Burned-in
stamps look like `PM12:17` / `APR. 5 1992` in the bottom-left of the frame.

## State of the code

| Area | File(s) | State |
|---|---|---|
| Gap detection, partitioning, edge refinement logic | `GapDetector.swift` | Rewritten in the last commit; **tests not updated to match** |
| Segment naming | `SegmentNaming.swift` | Rewritten to the new naming rule; **tests not updated** |
| Models | `Models.swift` | `SuggestedCut`, `setAside` added |
| Video reading, dense frame pass, export | `AVFoundationBackend.swift`, `MediaBackend.swift` | Written, never run |
| Orchestration | `Pipeline.swift` | **Stale** — still uses the old settings, naming and date-resolution shapes |
| Command-line tool | `Sources/vhssplit/VHSSplit.swift` | **Stale** — same |
| Date parsing from OCR text | `BurnInDateParser.swift` | Written, unit tests exist, never run |
| Filename parsing | `FilenameParser.swift` | Written, unit tests exist, never run |
| Date voting, clock jumps | `DateResolution.swift` | **Stale** — still falls back to filename and file dates |
| OCR | `BurnInReader.swift` | Written, never run on a real frame |
| Tests | `Tests/VHSCoreTests/` | Naming, gap and date-resolution tests are out of date |

### To make HEAD consistent again

- `Pipeline.swift`: find gaps at `suggestGapDuration`; refine each gap edge
  with `backend.denseSamples` + `GapRefiner`; gaps ≥ `minGapDuration` become
  cuts, shorter ones become `SuggestedCut`s; clock jumps become
  `SuggestedCut`s, never automatic cuts; call `GapDetector.partition`; store
  `suggestedCuts` and `setAside` on `TapeAnalysis`.
- `DateResolution.resolve`: return a date only from a confirmed burned-in
  reading (after filtering by the filename's span). Remove the filename and
  file-date fallbacks.
- Export: name with `SegmentNamer.filenames(for:fileExtension:sourceName:avoiding:)`,
  passing the names already present in the output folder. Never overwrite.
- After each export, reopen the file and check it has video, has audio if the
  source did, and its duration is close to what was requested. Report
  mismatches; add a column to the manifest.
- `VHSSplit.swift`: build `DetectionSettings` by mutating `.default`
  (`segmentPadding` is now `boundaryMargin`, plus `suggestGapDuration`); print
  suggested cuts and set-aside stretches; add a flag to apply suggestions.
- Tests: update `GapDetectorTests` (segments now reach *into* the gap, up to
  the midpoint, instead of stopping short of it), rewrite
  `SegmentNamingTests`, update the `resolve` tests in `DateResolutionTests`,
  add tests for `partition`, `GapRefiner` and `SuggestedCut` handling.

## Known gaps in the plan

1. **Nothing compiles yet.** Add a GitHub Actions workflow on a macOS runner
   that runs `swift build` and `swift test` on every push. Do this first; it
   removes the need for anyone to paste compiler errors by hand.
2. **"Rock solid" has no numbers.** Proposed acceptance test, on tapes whose
   true split points the owner has marked by hand: zero missed gaps, zero
   false automatic cuts, zero frames of picture lost, at most half a second of
   blank at each end of an exported file.
3. **Blue screen is not detected.** Many VCRs output solid blue with no
   signal. The detector knows only black and snow; a blue gap reads as
   picture. Needs a flat-colour class (low deviation, any brightness, high
   blue chroma) — which means sampling chroma, not just luma.
4. **Export accuracy is unverified.** Does `AVAssetExportSession` passthrough
   cut exactly, or snap to keyframes? Does audio stay in sync at the cut? A
   short experiment on a real file has to answer this before more is built on
   it. Cutting inside the gap makes snapping harmless for gap cuts, but not
   for back-to-back recordings with no gap.
5. **No test footage.** Generate small clips with known gaps (black, snow,
   blue) in the test suite with `AVAssetWriter`, so reading and export are
   tested automatically.
6. **Audio is unused.** Silence is a cheap second opinion on a gap and should
   reduce false cuts in dark scenes.
7. **The editing model is not designed.** Accept/reject a cut, merge, split,
   nudge, undo, and remembering review decisions across launches need a data
   model before the interface is built.
8. **Failure states are unspecified.** Unreadable file, full disk, cancelling
   mid-export, a source on a disconnected drive, a queue of thirty tapes.
9. **App project setup is undecided.** Xcode project and app target, sandbox
   entitlements for dropped files and the output folder (security-scoped
   bookmarks), minimum macOS version (package says 14), signing.
10. **OCR is untested on real frames.** Lowest priority, since labeling is
    optional, but the preprocessing and the two-frame confirmation rule are
    guesses until tried.

## Build order

1. Continuous build on macOS; get the package compiling and tests green.
2. Finish the reliability work (the "consistent again" list above), add blue
   screen and audio, generated test footage, the export-accuracy experiment.
3. Tune against the owner's hand-marked tapes with the command-line tool
   until the acceptance test passes.
4. Build the app: drop queue, review, export, sandboxing.
5. Date labeling in the app.

## Interface

One window, three steps: drop, review, export.

Native behaviour:
- Standard window: sidebar of tapes, detail on the right, unified toolbar,
  system fonts, symbols and accent colour, light and dark.
- Every way in works: drop on the window, drop on the Dock icon, File > Open,
  Open With from Finder.
- Keyboard first: arrows move between cuts, Return accepts, Delete rejects,
  Space previews around a cut, Cmd-Z undoes anything, Cmd-E exports.
- Inline rename as in Finder; drag finished files out to Finder; a normal
  Settings window; window state restored on relaunch.
- VoiceOver labels; honour Reduce Motion.

Review: each tape is a list of proposed cuts, each showing the last frame
before and the first frame after. Suggested (uncertain) cuts are visually
distinct and off until accepted. Set-aside short stretches are listed so they
can be rescued.

Flourishes, kept few:
- The filmstrip fills in left to right as a tape is analysed; it is the
  progress bar.
- Hover to scrub across a segment's thumbnail.
- Accepting a cut eases the two segments apart.
- Dragging a cut marker snaps to the detected edge with a light trackpad tap.
- The cropped timestamp sits beside the date it was read as.
- Export shows progress on the Dock icon, then Show in Finder, plus a
  notification if the app is in the background.

Not doing: custom window chrome, custom colours, sounds, onboarding tours,
celebration animations.

## Things learned along the way

- **Tape labels are spans, not dates.** `7-6-90 - 12-12-90` bounds what can be
  on the cassette; it is used to reject misread dates, nothing more.
- **FFmpeg and the App Store.** GPL builds are out. LGPL is a grey area, not a
  hard no (a statically linked LGPL build has passed Mac App Store review),
  but the owner has chosen Apple-only regardless.
- **Format coverage, Apple-only.** MP4/MOV with H.264, HEVC, MPEG-4, ProRes,
  DV or Motion JPEG is safe. AVI, raw DV, MPEG-2 and transport streams are
  unverified — test a sample. MKV, WMV and lossless capture codecs are not
  readable. If QuickTime Player opens a file, this will.
- **Apple's MediaExtension framework** could add formats but needs users to
  enable it in System Settings; not worth it here.

## Needed from the owner

- A Mac with Xcode (until the continuous build exists).
- True split points for two or three tapes, as timestamps.
- A sample frame or two of a blue-screen gap, if the tapes have them.
