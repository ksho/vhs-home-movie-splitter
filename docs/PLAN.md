# Plan

> **Status: the splitting core is built and passes its automated tests; it has
> not been tried on a real tape.** Everything verified so far is verified by
> tests on small clips generated for the purpose, on a hosted Mac in CI. The
> app does not exist yet. This document is the handoff for whoever picks the
> work up next. For how to use the command-line tool, see the
> [README](../README.md).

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
| --- | --- | --- |
| Finding blank stretches (black, snow, blue screen), silence check, automatic and suggested cuts, splitting | `GapDetector.swift` | Built, tested on generated clips |
| Accounting for every second of the tape | `CoverageLedger.swift` | Built, tested; `analyze` and `split` fail when it has a hole |
| Date voting, clock jumps | `DateResolution.swift` | Built. Dates only from burned-in readings; clock jumps are suggestions only |
| Segment naming | `SegmentNaming.swift` | Built. Date name when read, else source name plus position, or a name you typed; never overwrites |
| Review edits and the session file | `TapeEdits.swift`, `TapeSession.swift` | Built, tested. The command line can only accept suggestions; other edits are for the app |
| Video reading, dense frames, audio level, export, export check | `AVFoundationBackend.swift`, `MediaBackend.swift` | Built, tested on generated clips |
| Orchestration, export, manifest | `Pipeline.swift` | Built. Temporary name, check, move into place; manifest with one row per stretch |
| Analysis cache | `AnalysisCache.swift` | Built, tested |
| Command-line tool | `Sources/vhssplit/` | `probe`, `plot`, `analyze`, `split`, `clear-cache`, `cut-probe`, `eval` |
| Export measurement | `CutExperiment.swift`, `docs/export-accuracy.md` | Measured on generated clips; export keeps `AVAssetExportSession` passthrough |
| Scoring against a hand-marked tape | `Evaluation.swift`, `docs/truth-file-format.md` | Built, tested; has never been run on a real tape |
| Date parsing from OCR text, filename parsing | `BurnInDateParser.swift`, `FilenameParser.swift` | Built, unit tests |
| OCR | `BurnInReader.swift` | Built; never run on a real frame |
| Build and tests | `.github/workflows/ci.yml` | Builds and tests on a hosted Mac (`macos-15`) on every push |

## Gaps from the earlier plan that are now closed

- The package builds and the tests run on every push.
- Blue screen is detected, from chroma as well as brightness.
- Audio is used: black is cut automatically only when the sound is silent.
- Test footage is generated in the test suite, so reading and export are
  tested without real tapes.
- Export accuracy was measured on generated clips and a method chosen.
- The editing model exists: accept, reject, add, move, exclude, rename, undo,
  saved in a session file that survives re-analysis.
- Export failure handling exists: unreadable files, a destination without
  room, cancelling mid-export, never overwriting, and a check of every
  written file.
- "Rock solid" has a measurable test: `vhssplit eval` scores a run against a
  hand-marked tape (no missed boundary, no false automatic cut, no lost
  frame, at most half a second of blank at each end of an exported file).

## Still open

1. **Tune the detection defaults on the owner's real tapes.** This needs a few
   tapes whose true split points the owner has marked by hand (a truth file
   per tape), and at least one real frame of a blue-screen gap. Until then:
   - The blue-screen threshold (`--blue-chroma`) and the silence threshold
     (`--silence-level`) are untuned guesses. A real blue-screen gap may not
     be recognised, and a real silent gap may not read as silent. A black
     gap whose sound is not judged silent is only a suggestion, never an
     automatic cut.
   - The black and snow thresholds, the gap lengths and the margins are
     starting points, not measurements.
   - The acceptance test above has not been passed on a real tape.
2. **Run `cut-probe` on one real capture on a Mac** and play the kept files.
   The export-accuracy measurements are on generated clips only; the real
   captures' keyframe spacing, and whether they behave like the generated
   ones, is not known.
3. **The SwiftUI app.** Not started. It is a separate follow-up plan; see
   "What the app starts from" below. Still undecided for it: the Xcode
   project and app target, sandbox entitlements for dropped files and the
   output folder (security-scoped bookmarks), minimum macOS version (the
   package says 14), signing.
4. **OCR on real frames.** Lowest priority, since labelling is optional. The
   preprocessing and the two-frame confirmation rule are untried on real
   frames.
5. **Failure states in the app.** The core handles unreadable files, a full
   destination, cancelling and an existing output; a queue of many tapes, a
   source on a disconnected drive, and how these are shown are for the app.

## What the app starts from

The app is built on the library, not beside it. What it can use as it stands:

- `SplitterPipeline.analyse` returns every segment, the suggested cuts, the
  gaps, the stretches that could not be analysed and the date readings.
- `TapeSession` and `TapeEditor` hold every review decision (accept a
  suggestion, reject a cut, add, move, exclude, include, rename) with undo,
  keyed to times on the tape and to a fingerprint of the file.
- `CoverageLedger` says where every second went, and fails loudly when it
  does not add up.
- `SplitterPipeline.export` writes verified files and a manifest, never
  overwrites, and can be cancelled.
- The command-line tool shows what each of these looks like in use.

## Build order

1. Done: continuous build on a Mac, package compiling, tests green.
2. Done: the reliability work (suggested cuts, blue screen, audio, ledger,
   generated test footage, the export-accuracy measurement, saved edits).
3. Open: tune against the owner's hand-marked tapes with the command-line tool
   until `vhssplit eval` passes, and run `cut-probe` on a real capture.
4. Open: build the app (a separate plan): drop queue, review, export,
   sandboxing.
5. Open: date labelling in the app.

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
distinct and off until accepted. Short recordings are kept and flagged, so
they can be looked at and excluded if unwanted.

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

- True split points for two or three tapes, written as truth files (see
  `docs/truth-file-format.md`).
- A sample frame or two of a blue-screen gap, if the tapes have them.
- One real capture to run `vhssplit cut-probe` on, on a Mac, and a look at the
  kept files in QuickTime Player.
