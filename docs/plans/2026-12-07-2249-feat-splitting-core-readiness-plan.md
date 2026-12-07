---
title: Splitting Core Readiness - Plan
type: feat
date: 2026-12-07
origin: docs/PLAN.md
artifact_contract: ce-unified-plan/v1
product_contract_source: legacy-requirements
execution: code
---

# Splitting Core Readiness - Plan

## Goal Capsule

- **Objective:** The owner can give the command-line tool a digitised tape and get one file per recording, with every moment of the source accounted for and the result proven against tapes they marked by hand. The Mac app can then be built without re-deciding how splitting, review state or export behave.
- **Means:** Close origin gaps 1–7 and the gaps research found, in the origin's build order steps 1–3, verified through a hosted macOS build (KTD1, KTD4, KTD9). Origin gaps 8 and 9 are handled for export and otherwise recorded as decisions for the app plan (R22). Origin gap 10 is deferred.
- **Authority:** The owner's seven decisions in `docs/PLAN.md` and the Key Decisions below win over this plan's technical choices. `README.md` loses to `docs/PLAN.md` wherever they disagree.
- **Execution profile:** One pull request on `claude/jolly-keller-0lttjc`, one commit per unit in the listed order. No Swift toolchain exists in the cloud session, so every unit is verified by pushing and reading the CI result.
- **Stop conditions:** Stop and report if U7 shows no Apple-only method can cut without losing frames, or if the hosted runner cannot encode test video and no workaround is found. Stop before U12 until the owner supplies marked tapes.
- **Who finishes:** The implementing agent lands U1–U11 and U13. U12 needs the owner's tapes and, for real-file confirmation in U7, a Mac.

---

## Product Contract

### Summary

Make the Swift package compile and pass tests on a hosted macOS runner, finish the half-done detection redesign, and add what "rock solid" needs: a full accounting of the source, blue-screen and audio evidence, verified lossless export, and an acceptance test on hand-marked tapes. Define the review-decision model and its saved form in the core library so the app has something to build on. The SwiftUI app and in-app date labelling are a follow-up plan.

### Problem Frame

Nothing in the repository has ever been compiled. HEAD is mid-change: detection, naming and models follow a new design while the pipeline, the command-line tool, date resolution and several tests follow the old one.

The origin lists ten known gaps. Research for this plan found more, and three of them undercut the owner's first priority:

- The partitioning code does not export picture stretches under 20 seconds, drops stretches under about 1.1 seconds with no record, and never records the blank tape it discards (`Sources/VHSCore/GapDetector.swift`).
- Review decisions have nowhere to live. Segments and suggested cuts get new identifiers on every detection run, and the only saved state is a purgeable sample cache.
- Apple does not document how a passthrough export cuts. Secondary reports say it starts at the previous keyframe and hides the lead-in with an edit list. The origin's claim that cutting inside a gap makes snapping harmless holds only if a keyframe falls inside the gap.

### Key Decisions

- **Every moment of the source is accounted for.** (session-settled: user-approved — chosen over leaving discarded and set-aside ranges unrecorded: the first priority is no lost footage, and it must be checkable.) Governs R4, R9.
- **Short clips export by default.** (session-settled: user-approved — chosen over setting stretches under 20 seconds aside: a short camcorder clip is still footage.) Governs R5.
- **A cut with no blank between recordings may repeat frames, never drop them.** (session-settled: user-approved — chosen over snapping forward to the next keyframe: repeated seconds are harmless, lost ones are not.) Governs R7.
- **A dark stretch alone is only a suggestion.** (session-settled: user-approved — chosen over cutting automatically on 1.5 seconds of black: a lens cap or dark room is not a recording boundary.) Governs R6.
- **Re-export never overwrites or deletes earlier output.** (session-settled: user-approved — chosen over replacing files in place.) Governs R13.
- **The app is a separate plan.** (session-settled: user-approved — chosen over planning the SwiftUI app here: the core must pass acceptance first.) Governs the Scope Boundaries.
- **Carried from the origin:** splitting is the product, labelling is optional and never guessed, Apple frameworks only, no re-encoding, clock jumps are suggestions only (see origin: `docs/PLAN.md`). Governs R6, R10, R11, R15.

### Requirements

**Build and consistency**

- R1. The package builds and its tests pass on a hosted macOS runner on every push.
- R2. The pipeline, the command-line tool and date resolution follow the current design, with no reference to removed names or the old date fallbacks.
- R3. `README.md` describes the current design and agrees with `docs/PLAN.md`.

**Splitting integrity**

- R4. For every analysed tape, each instant of the source falls in exactly one ledger category: exported segment, excluded by the user, or discarded blank. The only permitted overlap is the declared repeat in R7. The tool exits non-zero when the ledger has a hole.
- R5. Every stretch that contains picture becomes a segment and exports by default; stretches under the short-clip threshold are flagged short in the manifest.
- R6. A gap becomes an automatic cut only when it is snow, solid blue, or black with silent audio, and lasts at least the automatic-cut duration. Any other candidate is a suggested cut and is off until accepted.
- R7. Where a cut has no blank tape to land in, the later file starts on the keyframe at or before the cut and the earlier file ends at the cut. The repeated duration is recorded in the ledger and the manifest.
- R8. A solid blue "no signal" screen is detected as blank.
- R9. Stretches where frames could not be decoded, or where samples are further apart than the shortest detectable gap, are reported, are never treated as blank, and mark the tape as incompletely analysed.
- R10. A clock jump only ever produces a suggested cut.

**Export**

- R11. Segments are copied out of the source without re-encoding, by the method U7 selects.
- R12. After each export the file is reopened and checked: video present, audio present when the source has it, and start and duration within the tolerance U7 records. The result is a column in the manifest.
- R13. Export never overwrites or deletes an existing file, and a failed or cancelled export leaves no partial file behind.
- R14. A dry run prints exactly the names a real run would write.

**Naming and dates**

- R15. A segment is named with a date only when the date was confirmed from a burned-in reading that falls inside the filename's span, allowing the existing 45 days of slack at each end. Otherwise it is named from the source file and its position on the tape.

**Review state**

- R16. Review edits are operations on a tape's ordered list of cuts: accept a suggestion, reject a cut, add a cut, move a cut, exclude or include a segment, rename a segment. Each is undoable and can be replayed by the command-line tool.
- R17. A tape's edits are saved separately from the sample cache and survive re-analysis. An edit that no longer matches a detected cut stays visible as orphaned.
- R18. A cached analysis is reused only when everything that shaped it is unchanged, including the cache's own format version.

**Acceptance**

- R19. A truth file records a tape's real boundaries, and an evaluation command compares a run against it and exits non-zero on failure.
- R20. On the owner's held-out tapes: no boundary is missed, no automatic cut is false, no frame of picture is lost, and no exported file has more than half a second of blank at either end.
- R21. The test suite generates small clips with black, snow and blue gaps and an audio track, and uses them to test reading, detection and export.

**App readiness**

- R22. `docs/PLAN.md` records the failure-state behaviour and the app project decisions the follow-up plan starts from.

### Acceptance Examples

- AE1. Covers R5. **Given** a tape with a 12-second clip between two snow gaps, **when** it is split, **then** the clip is exported as its own file and flagged short in the manifest.
- AE2. Covers R6. **Given** three seconds of black with speech continuing underneath, **when** the tape is analysed, **then** no file boundary is created and a suggested cut is listed.
- AE3. Covers R6. **Given** three seconds of black with silent audio, **when** the tape is analysed, **then** an automatic cut is created.
- AE4. Covers R7. **Given** two recordings back to back and a keyframe 2.3 seconds before the accepted cut, **when** the tape is exported, **then** the second file starts 2.3 seconds before the cut, the first file ends at the cut, and the manifest records 2.3 seconds repeated.
- AE5. Covers R4. **Given** a ledger whose entries leave 0.4 seconds uncovered, **when** the tool finishes, **then** it reports the uncovered range and exits non-zero.
- AE6. Covers R13. **Given** an output folder that already holds `Tape 08 - 01.mp4`, **when** the same tape is exported again, **then** the new file takes a non-colliding name and the old file is untouched.
- AE7. Covers R17. **Given** a rejected cut at 12:30.0 and a re-analysis that detects that cut at 12:30.4, **when** the session is loaded, **then** the cut is still rejected.

### Success Criteria

- The owner runs `vhssplit eval` on a tape they did not use for tuning and it passes R20.
- The follow-up app plan can cite this plan's edit model, session file and export results without reopening them.

### Scope Boundaries

Non-goals, considered and not built:

- A Linux build of the pure-logic files. All of `VHSCore` is one target that imports Apple frameworks, and hosted macOS minutes are free for this public repository. A private repository or a slow macOS queue would change the call.
- Spreading dates across a filename span, or dating from year-only filenames. Both guess dates, which the origin forbids.
- A refinement pass for clock-jump times. A clock jump is only a suggestion (R10), and the reviewer places the cut.
- Exposing detection thresholds in the app. Tuning is a command-line concern.

#### Deferred to Follow-Up Work

- The SwiftUI app: drop queue, review screen, export, sandboxing, signing (origin build step 4).
- Date labelling in the app, and trying text recognition on real frames (origin gap 10, build step 5).
- Thumbnails, per-chunk progress for the filmstrip, and a job scheduler for a queue of tapes.
- Sources Apple frameworks cannot read (AVI, MPEG-2, MKV).

### Dependencies

- From the owner: true split points for two or three tapes in the U11 truth format, marked to the frame and including dark scenes that are not boundaries.
- From the owner: one frame of a blue-screen gap, to set the blue thresholds on real material.
- A Mac, to confirm U7's findings on a real multi-gigabyte capture.

### Outstanding Questions

Blocking U12 only:

- The owner's marked tapes do not exist yet.

Deferred, with the default this plan uses:

- Should a short clip's filename carry a marker, or is the manifest flag enough? Default: manifest only.
- Is half a second of blank at each end (R20) reachable once starts snap back to a keyframe? U7 measures it; if not, the owner sets the tolerance.
- Licence for the repository. None exists; the owner chooses.

### Sources

- Origin: `docs/PLAN.md`. Out-of-date companion: `README.md`.
- GitHub retired the `macos-14` runner image on 2026-11-02: https://blog.github.com/changelog/2026-10-01-github-actions-macos-14-runner-image-retirement/
- Passthrough export starts at the previous sync sample and adds an edit list (secondary, unverified by Apple): https://github.com/nsgo-dev/nsgo-media/issues/69
- Players that ignore edit lists show the lead-in: https://github.com/mifi/lossless-cut/issues/3057
- Passthrough audio trims and AAC packet boundaries: https://developer.apple.com/forums/thread/130409
- Reader-to-writer sample passthrough and leading B-frames: https://developer.apple.com/forums/thread/729382
- `AVSampleCursor` sync-sample information: https://developer.apple.com/documentation/avfoundation/avsamplecursor
- `customWords` is ignored when language correction is off; `RecognizeTextRequest` needs macOS 15: https://developer.apple.com/documentation/vision/recognizetextrequest

---

## Planning Contract

### Key Technical Decisions

- KTD1. **CI runs on `macos-15` (arm64) with the image's default Xcode.** `macos-14` no longer exists. The deployment target stays macOS 14 and the tools version stays 5.9, so tests run on a newer OS than the minimum. Confirm the label against `actions/runner-images` when writing the workflow. Commit `Package.resolved` so the first build does not float the argument-parser version.
- KTD2. **The first CI run probes what the runner can do.** Nothing confirms that H.264 encoding or text recognition work on the hosted virtual machines. A probe test records whether a tiny clip can be written and whether Vision returns text, and tests that need either skip with a visible reason when it is absent. Fixtures never require a hardware encoder.
- KTD3. **One sample-statistics path serves both passes.** The coarse pass redraws a `CGImage` to grey; the dense pass point-samples luma from pixel buffers with a different frame spacing. Thresholds tuned on one may not hold on the other. Both passes produce their statistics through the same downscale and the same definition of frame-to-frame change.
- KTD4. **The export method is chosen by experiment, by a fixed rule.** Candidates, in order of preference: passthrough export session with a time range, `AVMutableMovie` range insertion, reader-to-writer sample passthrough. The first that loses no frame, keeps audio within one frame of video at the start, and plays correctly in QuickTime Player wins. U7 records the measurements.
- KTD5. **A segment starts on the latest keyframe at or before its wanted start, and ends at its wanted end.** This instantiates the repeat-never-drop decision (R7) and covers gap cuts too: when no keyframe falls inside the gap, the lead-in comes from the previous recording's tail and is recorded as a repeat. Keyframe times come from the source's sample table.
- KTD6. **Partition keeps everything that is not blank.** `setAside` and the 1.1-second sliver rule go. Each non-blank stretch is a segment with a short flag (R5). Gaps are stored on the analysis so discarded blank can be reported and suggestions can be applied without re-detection. Coverage runs to the file's duration, not the last sample.
- KTD7. **Audio evidence is a per-window level stored beside the frame samples.** A second reader decodes the audio track to linear PCM and records the level for each sampling window. A black gap counts as silent when every window in it is under the silence threshold (R6). A source with no audio track yields no evidence, so its black gaps are suggestions.
- KTD8. **Blue is detected from mean chroma.** Each sample gains mean colour-difference values taken before the grey conversion. A flat-colour class is low spatial deviation and low frame-to-frame change with strong blue chroma (R8). Thresholds start from synthetic footage and are set from the owner's sample frame.
- KTD9. **The edit model is cut-centred and lives in `VHSCore`.** A tape is an ordered list of cuts over its duration; segments are derived. Each edit is a value applied by a pure function, so merge is "reject a cut" and split is "add a cut". Rejecting a gap cut puts the whole gap inside the merged segment. A rename is stored on the segment and survives renumbering.
- KTD10. **A session file per tape holds the edit log.** It is versioned JSON, separate from the sample cache, keyed by a content fingerprint: size, duration, and a hash of the first, middle and last megabyte. Edits anchor to source time and re-match detected cuts within one second (R17). The command-line tool takes the path as an option; the app's location is the follow-up plan's choice.
- KTD11. **The cache splits into samples and readings, each versioned.** Frame and audio samples are one entry; timestamp readings are another, keyed additionally by sweep interval, strip fraction and numeric order. `plot` then cannot store an entry that hides the readings from `analyze` (R18). Writes are atomic.
- KTD12. **Export writes to a hidden temporary name in the destination, verifies, then renames.** Output goes to a per-tape subfolder named from the source. Free space is checked before the first segment. Cancelling stops the export and removes the temporary file (R12, R13).
- KTD13. **App project inputs for the follow-up plan, not built here.** An Xcode project in the repository with `VHSCore` as a local package; App Sandbox with user-selected read-write access and security-scoped bookmarks for sources and the output folder; caches in the container's Caches directory. The sandbox details are unverified against Apple's current documentation.

### High-Level Technical Design

How a tape moves from file to verified output:

```mermaid
flowchart TB
  SRC[Source file] --> COARSE[Coarse pass: luma, chroma, audio level]
  COARSE --> CACHE[(Sample cache)]
  COARSE --> GAPS[Find candidate gaps]
  GAPS --> DENSE[Dense pass at each gap edge]
  DENSE --> CLASS[Classify each candidate]
  OCR[Timestamp readings] --> CLASS
  CLASS --> CUTS[Ordered cut list: automatic and suggested]
  SESSION[(Session file: edit log)] --> APPLY[Apply edits]
  CUTS --> APPLY
  APPLY --> SEGS[Segments]
  SEGS --> KEY[Resolve starts to keyframes]
  KEY --> LEDGER[Coverage ledger]
  LEDGER --> EXPORT[Export, verify, rename]
  EXPORT --> MANIFEST[Manifest]
```

How a candidate becomes an automatic cut, a suggestion, or nothing:

```mermaid
flowchart TB
  C[Candidate] --> J{Clock jump?}
  J -->|yes| S[Suggested cut]
  J -->|no| H{Touches an analysis hole?}
  H -->|yes| S
  H -->|no| D{Blank at least the automatic duration?}
  D -->|no| T{At least the suggest duration?}
  T -->|yes| S
  T -->|no| N[Ignored]
  D -->|yes| K{Kind of blank}
  K -->|snow or blue| A[Automatic cut]
  K -->|black| Q{Audio silent throughout?}
  Q -->|yes| A
  Q -->|no or no audio track| S
```

Ledger categories:

| Category | Source | Exported |
|---|---|---|
| Segment | Non-blank stretch between enabled cuts | Yes |
| Short segment | Segment under the short-clip threshold | Yes, flagged |
| Excluded by user | Segment disabled by an edit | No |
| Discarded blank | Gap interior, head and tail blank, confirmed blank by the dense pass | No |
| Repeat | Lead-in before a wanted start, back to its keyframe | Yes, in the later file |

### Assumptions

- The real tapes have an audio track. Without one, every black gap needs review (KTD7).
- Synthetic H.264 written in CI is close enough to real captures to choose an export method; U7's real-file check on a Mac confirms it.
- `AVSampleCursor` reads keyframe positions from the sample table without decoding. Inferred from the API's shape, not measured.

### Risks

| Risk | Effect | Response |
|---|---|---|
| Hosted runner cannot encode video | U6–U8 tests cannot run | KTD2 probe; fall back to tiny clips committed to the repository |
| No candidate export method meets KTD4's rule | "No re-encoding" and "no lost frames" conflict | Stop condition; report measurements to the owner |
| First compile surfaces many errors in never-built files | U2 grows | Fix to green before any behaviour change; keep U2 to compile and rule fixes |
| Snow carries loud static, blue is silent | Audio rule would block real cuts if applied to all gaps | R6 applies the audio test to black gaps only |
| Keyframes several seconds apart | Coarse samples collapse onto the same frame; short gaps are missed | R9 reports sparse stretches; dense pass covers candidate edges |
| Real captures cut differently from generated clips | U8's repeat and verification logic needs rework | Run `cut-probe` on a real tape as soon as U7 lands; treat U8 as provisional until that result is appended |
| Half-second end tolerance unreachable | R20 fails by construction | Outstanding question; U7 measures before U12 |

### Sequencing

U1 comes first because nothing can be checked without it. U2 gets the build green before behaviour changes. U6 and U7 produce evidence that U8 and U9 depend on. U12 waits on the owner.

---

## Implementation Units

| U-ID | Title | Key files | Depends on |
|---|---|---|---|
| U1 | Continuous build and runner probe | `.github/workflows/ci.yml` | — |
| U2 | Compile, read-date-only rule, one naming path | `Sources/VHSCore/Pipeline.swift`, `DateResolution.swift` | U1 |
| U3 | Partition and coverage ledger | `Sources/VHSCore/GapDetector.swift`, `CoverageLedger.swift` | U2 |
| U4 | Pipeline wiring and command-line output | `Sources/VHSCore/Pipeline.swift`, `Sources/vhssplit/VHSSplit.swift` | U3 |
| U5 | Cache correctness | `Sources/VHSCore/AnalysisCache.swift` | U2 |
| U6 | Generated test footage | `Tests/VHSCoreTests/Support/SyntheticTape.swift` | U1 |
| U7 | Lossless-cut experiment | `Sources/vhssplit/VHSSplit.swift`, `docs/export-accuracy.md` | U6 |
| U8 | Export mechanics and verification | `Sources/VHSCore/AVFoundationBackend.swift` | U3, U7 |
| U9 | Blue screen, audio evidence, cut rule | `Sources/VHSCore/GapDetector.swift`, `AVFoundationBackend.swift` | U4, U5, U6 |
| U10 | Edit model and session file | `Sources/VHSCore/TapeEdits.swift`, `TapeSession.swift` | U4 |
| U11 | Truth file and evaluation command | `Sources/VHSCore/Evaluation.swift` | U8, U9 |
| U12 | Tune on the owner's tapes | `Sources/VHSCore/GapDetector.swift` | U10, U11, owner input |
| U13 | Documents | `README.md`, `docs/PLAN.md` | U11 |

### U1. Continuous build and runner probe

- **Goal:** Every push builds the package and runs its tests on a hosted macOS runner, and the first run records what the runner can do.
- **Requirements:** R1
- **Dependencies:** none
- **Files:** `.github/workflows/ci.yml`, `.gitignore`, `Package.resolved`, `Tests/VHSCoreTests/RunnerCapabilityTests.swift`
- **Approach:**
  1. Add a workflow per KTD1 that builds and tests on push and pull request, caching the build directory.
  2. Stop ignoring `Package.resolved` and commit the one CI produces.
  3. Add the probe tests per KTD2 and a shared skip helper the later tests use.
- **Execution note:** This is configuration. The proof is a CI run that reaches the compile step and reports real errors.
- **Test scenarios:**
  - Writing a 16-frame 320×240 clip succeeds, or the test skips and the log names the encoder error.
  - Recognising text in a generated image of `APR. 5 1992` returns a non-empty string, or the test skips with the Vision error.
- **Verification:** A run appears for the pushed commit and its log shows compiler output for `VHSCore`. Red is expected until U2.

### U2. Compile, read-date-only rule, one naming path

- **Goal:** The package compiles and the old date and naming rules are gone.
- **Requirements:** R2, R14, R15
- **Dependencies:** U1
- **Files:** `Sources/VHSCore/Pipeline.swift`, `Sources/VHSCore/DateResolution.swift`, `Sources/VHSCore/Models.swift`, `Sources/VHSCore/FilenameParser.swift`, `Sources/vhssplit/VHSSplit.swift`, `Tests/VHSCoreTests/SegmentNamingTests.swift`, `Tests/VHSCoreTests/DateResolutionTests.swift`, `Tests/VHSCoreTests/FilenameParserTests.swift`
- **Approach:**
  1. Fix the four known compile sites: the `fallbackDate:` calls in `Pipeline.swift` and `VHSSplit.swift`, `fallbackStamp` in `DateResolution.swift`, and the `DetectionSettings` construction in `VHSSplit.swift`, which becomes a mutation of `.default`.
  2. Make `DateResolver.resolve` return a date only per R15, and delete the filename and file-date sources with their markers.
  3. Move filename computation into one function in `VHSCore` that both dry run and export call, scanning the output folder once for names to avoid.
  4. Remove the dead event-name fields from naming.
  5. Fix whatever else the first real compile reports, without changing behaviour.
- **Patterns to follow:** `SegmentNamer.filenames(for:fileExtension:sourceName:avoiding:)` in `Sources/VHSCore/SegmentNaming.swift` is the current naming rule.
- **Test scenarios:**
  - A segment with a confirmed reading of 1992-04-05 on `08. Home Movies 7-6-90 - 12-12-92.mp4` is named `1992-04-05 - 01.mp4`.
  - A segment with no reading on that tape is named from the source name and its position.
  - A single-day filename label with no reading yields no date.
  - A reading outside the filename span plus 45 days is discarded and yields no date.
  - Two readings that disagree on the date yield no date.
  - A name already present in the avoid list, compared case-insensitively, gets a non-colliding name.
  - Covers R14. The dry-run name list equals the names export would write for the same input.
- **Verification:** CI is green, and no test asserts `_est`, `_undated`, or a filename-derived date.

### U3. Partition and coverage ledger

- **Goal:** Nothing with picture is dropped, and every instant of the source is in the ledger.
- **Requirements:** R4, R5, R9
- **Dependencies:** U2
- **Files:** `Sources/VHSCore/GapDetector.swift`, `Sources/VHSCore/Models.swift`, `Sources/VHSCore/CoverageLedger.swift`, `Tests/VHSCoreTests/GapDetectorTests.swift`, `Tests/VHSCoreTests/CoverageLedgerTests.swift`
- **Approach:**
  1. Rewrite `partition` per KTD6 and store gaps on `TapeAnalysis`.
  2. Record analysis holes as their own ranges so `findGaps` cannot count them as blank (R9).
  3. Build the ledger from cuts, segments, gaps and holes, and expose a check that returns the uncovered and doubly covered ranges.
- **Test scenarios:**
  - Covers AE1. A 12-second stretch between two gaps is a segment flagged short.
  - A 0.8-second stretch of picture between two gaps is a segment, not dropped.
  - A tape whose last sample is 2 seconds before the file's end has ledger coverage to the file's end.
  - Leading and trailing blank appear as discarded blank, not as segments.
  - A gap of 4 seconds yields two segments reaching into it by the boundary margin and a discarded-blank entry for the interior.
  - A 30-second run with no samples between two content samples is a hole, both neighbours stay one segment, and the tape is marked incomplete.
  - Covers AE5. A ledger built with a deliberately missing range reports that range.
  - A disabled segment appears as excluded by the user.
- **Verification:** For every partition test, the ledger check returns no uncovered and no doubly covered range.

### U4. Pipeline wiring and command-line output

- **Goal:** The pipeline uses the new detection design end to end and the tool shows what it decided.
- **Requirements:** R2, R4, R6, R10
- **Dependencies:** U3
- **Files:** `Sources/VHSCore/Pipeline.swift`, `Sources/VHSCore/DateResolution.swift`, `Sources/vhssplit/VHSSplit.swift`, `Tests/VHSCoreTests/Support/FakeMediaBackend.swift`, `Tests/VHSCoreTests/PipelineTests.swift`
- **Approach:**
  1. Find gaps at the suggest duration, refine each edge with `denseSamples` and `GapRefiner`, and classify candidates by duration only for now; U9 adds the kind and audio tests.
  2. Convert clock jumps to suggested cuts with a reason and detail (R10).
  3. Re-run date assignment after any change to the cut list.
  4. Print automatic cuts, suggested cuts, short segments and the ledger; exit non-zero on a ledger hole; add an option that applies all suggestions.
  5. Add options for the suggest duration and boundary margin.
- **Patterns to follow:** `SplitterPipeline` already takes its backend by injection in `Sources/VHSCore/Pipeline.swift`; the fake backend uses that seam.
- **Test scenarios:**
  - With a fake backend, a 4-second gap yields one automatic cut and two segments.
  - A 1-second gap yields one suggested cut and one segment.
  - A clock jump with no gap yields one suggested cut and one segment.
  - Applying suggestions turns that tape into two segments and dates are reassigned per segment.
  - A refined edge moves a cut from the coarse sample time to the dense edge time.
  - When the dense window is entirely blank, the coarse edge is kept.
  - A ledger hole makes the command exit non-zero.
- **Verification:** `vhssplit analyze` on a fake-backed tape prints all four lists, and the pipeline tests pass in CI.

### U5. Cache correctness

- **Goal:** A cached analysis is never reused when it should not be.
- **Requirements:** R18
- **Dependencies:** U2
- **Files:** `Sources/VHSCore/AnalysisCache.swift`, `Sources/VHSCore/Pipeline.swift`, `Sources/vhssplit/VHSSplit.swift`, `Tests/VHSCoreTests/AnalysisCacheTests.swift`
- **Approach:** Split and version the cache per KTD11, and make `plot` read and write the samples entry only.
- **Test scenarios:**
  - Storing samples from `plot` and then loading readings for the same file returns nothing, so the sweep runs.
  - Changing numeric order, sweep interval or strip fraction misses the readings entry and hits the samples entry.
  - An entry written with a lower format version is not loaded.
  - A truncated entry file loads as nothing and does not throw.
  - Changing the file's size or modification time misses both entries.
- **Verification:** The cache tests pass in CI against a temporary directory.

### U6. Generated test footage

- **Goal:** Tests can read, detect and export real video without committed media.
- **Requirements:** R21
- **Dependencies:** U1
- **Files:** `Tests/VHSCoreTests/Support/SyntheticTape.swift`, `Tests/VHSCoreTests/AVFoundationBackendTests.swift`
- **Approach:**
  1. Write a helper that produces a short clip from a script of stretches: picture, black, snow, blue, each with or without tone on the audio track.
  2. Let the caller set the keyframe interval, so tests can place keyframes inside and outside gaps.
  3. Skip through the U1 helper when the runner cannot encode.
- **Test scenarios:**
  - Probing a generated clip reports its duration, video codec and audio presence.
  - Coarse sampling a picture–black–picture clip returns samples whose classes match the script.
  - Dense sampling over the black stretch finds both edges within one frame.
  - A clip generated with no audio track probes as having no audio.
  - A clip with a 4-second keyframe interval reports keyframes at 0, 4 and 8 seconds.
- **Verification:** The backend tests run, not skip, in CI; if they skip, the probe log says why and the fallback in the Risks table applies.

### U7. Lossless-cut experiment

- **Goal:** Know exactly what each Apple-only cutting method does, and pick one.
- **Requirements:** R7, R11
- **Dependencies:** U6
- **Files:** `Sources/VHSCore/AVFoundationBackend.swift`, `Sources/VHSCore/MediaBackend.swift`, `Sources/vhssplit/VHSSplit.swift`, `Tests/VHSCoreTests/ExportAccuracyTests.swift`, `docs/export-accuracy.md`
- **Approach:**
  1. Add keyframe enumeration to the backend.
  2. Add a `cut-probe` subcommand that cuts a range with each candidate method and prints, per method: first and last frame times against the request, audio start against video start, whether an edit list is present, and output duration.
  3. Run it in tests over generated clips: wanted start on a keyframe, mid-group, with B-frames, with AAC and with PCM audio, in MP4 and MOV.
  4. Write the table and the method chosen by KTD4's rule to `docs/export-accuracy.md`, with the tolerance R12 will use.
- **Execution note:** This is a measurement. Report what each method does even where it fails the rule; do not tune the test until something passes.
- **Test scenarios:**
  - For each method, a cut starting on a keyframe yields a file whose first decoded frame matches the source frame at that time.
  - For each method, a cut starting mid-group records where the file actually starts and whether frames before the wanted start are visible when the file is decoded ignoring edit lists.
  - For each method, decoding source and output shows no source frame inside the wanted range missing from the output.
  - For each method, the audio start is within one video frame of the video start.
  - A MOV source with PCM audio exported to MP4 records success or the error.
- **Verification:** `docs/export-accuracy.md` names one method or triggers the stop condition, and the owner's `cut-probe` run on one real tape is appended when available.

### U8. Export mechanics and verification

- **Goal:** Exports are lossless, verified, and never damage existing files.
- **Requirements:** R7, R11, R12, R13
- **Dependencies:** U3, U7
- **Files:** `Sources/VHSCore/AVFoundationBackend.swift`, `Sources/VHSCore/Pipeline.swift`, `Sources/VHSCore/CoverageLedger.swift`, `Sources/vhssplit/VHSSplit.swift`, `Tests/VHSCoreTests/ExportTests.swift`
- **Approach:**
  1. Export with the method U7 chose, resolving starts per KTD5 and adding repeat entries to the ledger.
  2. Write, verify and rename per KTD12, with the manifest gaining verification, short, repeat and ledger-category columns.
  3. Choose the output container from both the video and audio formats, and raise the existing unsupported-passthrough error before starting.
  4. Wire task cancellation to the export.
- **Test scenarios:**
  - Covers AE4. A cut with no gap and a keyframe 2 seconds earlier yields a second file starting 2 seconds early and a 2-second repeat entry.
  - A cut whose gap contains a keyframe yields no repeat entry.
  - Covers AE6. Exporting twice into the same folder leaves the first run's files byte-identical and writes new names.
  - A cancelled export leaves no file, temporary or final, for the cancelled segment.
  - A destination with less free space than the source size stops before writing anything.
  - An output with no audio from a source that has audio fails verification and is reported in the manifest.
  - Decoding every exported file and the source shows every non-blank source frame present in some output.
  - A manifest row exists for every ledger entry.
- **Verification:** The export tests pass in CI on generated clips, and the ledger check passes on exported output.

### U9. Blue screen, audio evidence, cut rule

- **Goal:** Blue gaps are seen, and black gaps cut automatically only when the audio agrees.
- **Requirements:** R6, R8
- **Dependencies:** U4, U5, U6
- **Files:** `Sources/VHSCore/Models.swift`, `Sources/VHSCore/MediaBackend.swift`, `Sources/VHSCore/AVFoundationBackend.swift`, `Sources/VHSCore/GapDetector.swift`, `Sources/VHSCore/AnalysisCache.swift`, `Sources/vhssplit/VHSSplit.swift`, `Tests/VHSCoreTests/GapDetectorTests.swift`, `Tests/VHSCoreTests/AVFoundationBackendTests.swift`
- **Approach:**
  1. Unify the two statistics paths per KTD3.
  2. Add chroma and the flat-colour class per KTD8, and the audio level per KTD7; raise the cache's samples version.
  3. Apply R6 in candidate classification, recording the blank kind and the audio verdict on each cut.
  4. Show blue and audio level in `plot` and its CSV.
- **Test scenarios:**
  - A solid blue stretch of 3 seconds classifies as flat colour and yields an automatic cut.
  - A bright, flat, non-blue stretch (a white wall) does not classify as blank.
  - Covers AE2. Black for 3 seconds with tone on the audio yields a suggested cut.
  - Covers AE3. Black for 3 seconds with silence yields an automatic cut.
  - Snow for 3 seconds with loud noise on the audio yields an automatic cut.
  - Black for 3 seconds in a clip with no audio track yields a suggested cut.
  - The same frames produce the same class through the coarse and dense paths.
- **Verification:** The tests pass on generated clips in CI, and `plot` shows a distinct mark for blue.

### U10. Edit model and session file

- **Goal:** Review decisions are data in the core library, saved per tape, and replayable.
- **Requirements:** R16, R17
- **Dependencies:** U4
- **Files:** `Sources/VHSCore/TapeEdits.swift`, `Sources/VHSCore/TapeSession.swift`, `Sources/VHSCore/Pipeline.swift`, `Sources/vhssplit/VHSSplit.swift`, `Tests/VHSCoreTests/TapeEditsTests.swift`, `Tests/VHSCoreTests/TapeSessionTests.swift`
- **Approach:**
  1. Define the edit values and the apply function per KTD9, with undo as removal of the last log entry.
  2. Define the session file per KTD10.
  3. Add a `--session` option so `analyze` and `split` apply a tape's saved edits, and the apply-suggestions option writes them.
- **Test scenarios:**
  - Accepting a suggested cut splits one segment into two.
  - Rejecting a gap cut merges its neighbours into one segment that contains the whole gap, and the ledger has no discarded-blank entry for it.
  - Adding a cut mid-segment creates two segments; moving it changes both.
  - Excluding a segment moves it to excluded by the user in the ledger.
  - A renamed segment keeps its name when an earlier cut is rejected and positions renumber.
  - Undo after three edits restores the state after two.
  - Covers AE7. A rejection at 12:30.0 still applies when re-analysis reports the cut at 12:30.4.
  - A rejection with no cut within one second is reported as orphaned and changes nothing.
  - A session file with an unknown version is refused with a message, not silently ignored.
  - The fingerprint is unchanged when the file is renamed and differs when its content differs.
- **Verification:** The ledger check passes after every edit in every test.

### U11. Truth file and evaluation command

- **Goal:** "Rock solid" is a number the tool computes.
- **Requirements:** R19, R20
- **Dependencies:** U8, U9
- **Files:** `Sources/VHSCore/Evaluation.swift`, `Sources/vhssplit/VHSSplit.swift`, `Tests/VHSCoreTests/EvaluationTests.swift`, `docs/truth-file-format.md`
- **Approach:**
  1. Define a JSON truth file: gaps as intervals with a kind, no-gap boundaries as instants, and marked non-boundaries such as dark scenes.
  2. A true boundary is found when an automatic or suggested cut falls inside its interval or within one second of its instant; report the two counts separately.
  3. An automatic cut matching no true boundary is false.
  4. With an export folder, decode the outputs to count lost picture frames and measure blank at each end.
  5. Add `vhssplit eval`, exiting non-zero when R20 fails.
- **Test scenarios:**
  - A run matching the truth exactly passes with all four measures at zero.
  - A true gap with no cut near it is counted missed.
  - A true gap matched only by a suggested cut is counted found and listed under suggested.
  - An automatic cut inside a marked dark scene is counted false.
  - An export missing 10 frames of picture reports 10 lost frames.
  - An export with 0.8 seconds of leading blank fails the end tolerance.
  - A malformed truth file is rejected with the offending field named.
- **Verification:** `vhssplit eval` on a generated clip and its script-derived truth file passes in CI.

### U12. Tune on the owner's tapes

- **Goal:** The defaults pass R20 on tapes they were not tuned on.
- **Requirements:** R20
- **Dependencies:** U10, U11, and the owner's marked tapes
- **Files:** `Sources/VHSCore/GapDetector.swift`, `docs/export-accuracy.md`, `docs/PLAN.md`
- **Approach:** Tune thresholds on one tape with `plot` and `eval`, then run `eval` unchanged on the others. Record the thresholds, the tapes used for each role, and the results.
- **Test expectation:** none — this unit changes default values and records measurements; U9's and U11's tests guard the behaviour.
- **Verification:** `vhssplit eval` passes on every held-out tape, or the failing measure is reported to the owner with its numbers.

### U13. Documents

- **Goal:** The repository's documents describe what exists and what the app plan starts from.
- **Requirements:** R3, R22
- **Dependencies:** U11
- **Files:** `README.md`, `docs/PLAN.md`, `Sources/VHSCore/AVFoundationBackend.swift`
- **Approach:**
  1. Rewrite `README.md`'s status, output, labels, clock-jump and roadmap sections to match the origin's decisions and this plan's behaviour.
  2. Update `docs/PLAN.md`: state table, closed gaps, the failure-state table, and KTD13's app inputs.
  3. Correct the comments that say finer cut precision is useless.
- **Test expectation:** none — documentation only.
- **Verification:** No sentence in `README.md` describes a guessed date, an `_est` or `_undated` name, or an automatic clock-jump cut.

---

## Verification Contract

| Gate | Command or check | Applies to |
|---|---|---|
| Build | `swift build` on the CI runner | every unit |
| Tests | `swift test` on the CI runner | every unit |
| Tests ran, not skipped | CI log shows U6–U9 media tests executed | U6–U9 |
| Ledger | `swift run vhssplit analyze <file>` exits zero and prints a complete ledger | U3, U4, U8, U10 |
| Export accuracy | `swift run vhssplit cut-probe <file>` output recorded in `docs/export-accuracy.md` | U7 |
| Acceptance | `swift run vhssplit eval <truth.json> --export-dir <dir>` exits zero | U11, U12 |

No local toolchain exists in the cloud session. Read results with the GitHub REST API for the pushed commit's workflow run.

---

## Definition of Done

- R1–R19, R21 and R22 hold on the branch, with CI green on the final commit.
- R20 holds on the owner's held-out tapes, or U12 is reported as waiting on the owner with everything else complete.
- `docs/export-accuracy.md` names the export method and its measured tolerance.
- No media test is silently skipped; any skip is explained in the pull request.
- No code from abandoned attempts remains: unused export methods tried in U7 are removed from the library once one is chosen, and `setAside` and the old date sources are gone.
- `README.md` and `docs/PLAN.md` agree with each other and with the code.
