# vhs-home-movie-splitter

Splits a digitised VHS tape (one long video file covering a whole cassette)
into one file per recording, without re-encoding, so no picture quality is
lost. It never guesses a date: a recording is named by its date only when the
date was read off the camcorder's burned-in stamp.

It is a command-line tool, `vhssplit`, for macOS. A Mac app is planned but
does not exist yet.

## Status

What exists and works in automated tests on small generated clips:

- Finding blank stretches (black, analog snow, blue screen) and splitting at
  them, with every stretch of picture kept.
- A ledger that accounts for every second of the file; the commands fail if
  it does not add up.
- Reading burned-in dates, and naming files from them.
- Lossless export with a check of each written file, and a manifest.
- Review edits saved in a session file.
- A scoring command (`eval`) that compares a run with a tape you have marked
  by hand.

What has not happened: nothing here has been run on a real tape. All
verification so far is automated tests on generated clips. In particular the
thresholds for blue screen and for silence are untuned guesses, and the other
detection defaults are starting points, not measurements of your tapes. See
[docs/PLAN.md](docs/PLAN.md) for what is still open.

## Build and test

Swift package, macOS 14 or later. The tests that read and cut video need a
Mac that can encode H.264, so they cannot run on Linux. CI builds and runs
the tests on a GitHub-hosted Mac (`macos-15`) on every push.

```sh
swift build
swift test
```

## Commands

All commands take the path of one video file. `analyze` is the default if you
name no command.

```sh
swift run vhssplit probe tape01.mp4      # what is this file, can macOS read it
swift run vhssplit plot tape01.mp4       # draw the detection signals
swift run vhssplit analyze tape01.mp4    # decide the cuts, write nothing
swift run vhssplit split tape01.mp4 -o ~/Movies/tape01
swift run vhssplit split tape01.mp4 --dry-run   # show names, write nothing
swift run vhssplit clear-cache
swift run vhssplit cut-probe tape01.mp4  # measure lossless cutting on a real file
swift run vhssplit eval truth.json       # score a run against a hand-marked tape
```

### Options shared by `analyze`, `split`, `plot` and `eval`

| Option | Default | Meaning |
| --- | --- | --- |
| `--black-luma` | 0.12 | Mean brightness below which a frame may be black (0 to 1). |
| `--black-flatness` | 0.06 | Most brightness variation a black frame may have (0 to 1). |
| `--noise-deviation` | 0.22 | Brightness variation above which a frame may be analog snow (0 to 1). |
| `--noise-delta` | 0.18 | Frame-to-frame change above which a frame may be snow (0 to 1). |
| `--blue-chroma` | 0.45 | How blue a flat, still frame must be to count as a blue screen (0 to 1). |
| `--silence-level` | 0.01 | Audio level (0 to 1) below which a black stretch counts as silent. |
| `--min-gap` | 1.5 | Shortest blank stretch cut automatically, in seconds. |
| `--suggest-gap` | 0.75 | Shortest blank stretch offered as a suggested cut, in seconds. |
| `--boundary-margin` | 0.5 | How far each recording reaches into the blank beside it, in seconds. |
| `--min-segment` | 20 | Shortest recording that is not flagged as short, in seconds. |
| `--sample-rate` | 2 | Frames examined per second of footage. |
| `--workers` | 0 | Concurrent readers; 0 picks a number from the hardware. |
| `--day-first` | off | Read ambiguous numeric dates as day first rather than month first. |
| `--no-cache` | off | Ignore cached analysis and read the whole tape again. |
| `--apply-suggestions` | off | Turn every suggested cut into a real cut. |

### Other options

- `split`: `-o` / `--output <folder>` (default: `<name>-split` beside the
  source), `-d` / `--dry-run`, and `--session <file>`.
- `analyze`: `--session <file>`.
- `plot`: `--csv <file>` writes the raw per-frame values as well.
- `cut-probe`: `--start-after <seconds>` (default 30), `--length <seconds>`
  (default 10), `--keep-in <folder>` to keep the cut files.
- `eval`: `--tape <file>`, `--export-dir <folder>`, `--end-tolerance
  <seconds>` (default 0.5).

`analyze`, `split` and `eval` exit with an error when something is wrong, so
a script or you can tell a clean run from a bad one.

## How splitting works

**Every stretch of picture is kept.** Whatever is not blank becomes a
recording, however short. A recording shorter than `--min-segment` is flagged
as short so you can look at it; it is never dropped. Blank at the very start
or end of the tape produces no file.

**Automatic cuts are rare on purpose.** A cut is made without asking only for
a blank stretch of at least `--min-gap` seconds that is one of:

- analog snow,
- a blue screen,
- black with silent sound.

Black with sound, or black on a tape with no readable audio, is not cut
automatically, because it may be a dark scene or a lens cap. When unsure, the
tool does not cut.

**Everything else is a suggestion.** Blank stretches shorter than `--min-gap`
(down to `--suggest-gap`), black that is not silent, and clock jumps (below)
are listed as suggested cuts with the reason. They are applied only when you
ask: with `--apply-suggestions`, or by accepting them in a session file.

**Clock jumps are suggestions, never automatic cuts.** Two recordings made
back to back with no blank tape between them show no gap. When the burned-in
clock changes day, runs backwards, or jumps ahead by more than the footage
that elapsed (plus five minutes), the tool suggests a cut there.

**The ledger accounts for every second.** Each second of the file is either
exported, excluded by you, or discarded as blank. `analyze` and `split` print
the totals and fail if any stretch is unaccounted for or counted twice. In
that case `split` writes nothing. Stretches the analysis could not read are
kept, not discarded, and are listed as a warning.

**Each recording reaches a little into the blank beside it** (`--boundary-margin`,
half a second by default, never past the middle of the blank), so a few frames
of black at the ends of a file are expected and a clipped first second is not.

### Calibrate first

Run `plot` on one tape you know well before trusting any threshold. It prints
a strip showing how every sampled instant was classified, a strip for the
audio, histograms of the underlying values, and the gaps found with the
current settings and whether each would be an automatic cut:

```
Timeline   # content   . black   ~ snow   = blue   (blank = no samples)
  ####################......########################~~~~~~###############
```

Set `--black-luma` just above where the black cluster ends and
`--noise-deviation` just below where the snow cluster begins. The blue-screen
and silence thresholds have never been checked against a real tape; use the
`Blue chroma` and `Audio level` histograms to set `--blue-chroma` and
`--silence-level`.

Analysis is cached per file (in the user's caches folder, under
`VHSSplitter/Analysis`), so changing a threshold replays the saved samples
instead of reading the tape again. `--no-cache` forces a fresh pass and
`clear-cache` discards everything.

## Dates and names

**Dates come only from the burned-in stamp.** The tool reads the bottom strip
of the picture, and a date counts only when at least two frames agree on it.
If a recording has no readable stamp, it has no date. Nothing falls back to
the filename's date or the file's own date, and nothing is estimated.

The stamp formats it is built around look like `PM12:17`, `AM 1:34`,
`APR. 5 1992`, `DEC.26 1991`.

Files are named:

```
1992-04-05 - 03.mp4                       <- date read off the tape
08. Home Movies 7-6-90 - 12-12-90 - 03.mp4   <- no date read: source name
Grandma's birthday - 03.mp4               <- a name you gave it in review
```

The number is the recording's position on the tape, so files from one tape
keep their order whichever form their name takes. A name already taken in the
output folder gets ` (2)`, ` (3)` and so on.

**Tape labels are used only to reject misreads.** Filenames like
`08. Home Movies 7-6-90 - 12-12-90.mp4` give a catalogue number and a date
span. The span is not a date for any one recording, but a stamp read outside
it (plus 45 days of slack at each end) is treated as a misread and dropped
before it can win a vote or create a false clock jump. The catalogue number
and the span are recorded in the manifest. The phrase `Home Movies` is
ignored; it is configurable in code as `ignoredFilenamePhrases`.

## Export

`split` copies each recording out of the source without re-encoding (the
passthrough preset of Apple's `AVAssetExportSession`), so it is fast and the
picture is untouched. What it guarantees:

- **Never overwrites or deletes.** It reads the output folder first and picks
  names that are free. The manifest also gets a new name if one exists.
- **Written to a temporary name, verified, then moved into place.** Each file
  is first written as a hidden `.partial-...` file, reopened, and checked: it
  has video, has audio if the source did, and its length is close to what was
  asked. Only a file that passes is renamed to its real name. A file that
  fails the check is never deleted: it is kept beside the others as
  `UNVERIFIED - <name>` (`UNVERIFIED (2) - <name>` if that is taken), counted
  as not written, and marked failed in the manifest. A copy that fails or is
  cancelled leaves no half-written file under a real name. If a run is
  interrupted, hidden `.partial-...` files may remain; `split` lists them
  before exporting and leaves them for you to delete.
- **Refuses early** if the source cannot be copied without re-encoding, or the
  destination has less free space than the source takes.
- **Failures are reported.** A file that fails or fails its check is printed
  and `split` exits with an error.

**What "repeat" means.** Copying can only start on a keyframe, so a file whose
cut falls between keyframes also stores a little footage from before the cut,
hidden by the file's edit list. Players that honour edit lists (QuickTime
Player, Photos, Safari) show the exact range; a player that ignores them
would show the lead-in. When that lead-in is footage of the previous
recording, it is "repeated" footage: `split` reports it and the manifest lists
it. Nothing is ever dropped. The measurements, and the tolerance the export is
held to, are in [docs/export-accuracy.md](docs/export-accuracy.md). Those
measurements are on generated clips; `cut-probe` has not yet been run on a
real capture.

### Manifest

`<name>-manifest.csv`, written beside the files, has one row for every stretch
of the tape, so nothing goes unmentioned. Columns:

`output`, `source`, `tape_number`, `label_span`, `start_seconds`,
`end_seconds`, `duration_seconds`, `date`, `time`, `date_source`,
`confidence`, `start_reason`, `end_reason`, `status`, `verification`,
`short`, `repeat_seconds`, `ledger_category`

`ledger_category` is `exported` for a file, `export_failed` for a recording
whose file could not be written or failed its check (its `output` is the
`UNVERIFIED - ...` name when a file was kept, and `status` and `verification`
say what failed), `repeat` for footage a file stores
again, `discarded blank` for dead tape between recordings, and `excluded by
user` for a recording you switched off. Rows for the last three have only the
tape position and what became of it. The clock time of day goes in `time`,
not in the filename.

## Review edits and the session file

`analyze` and `split` accept `--session <file>`. The session file is a small
JSON file holding your decisions about one tape. It is created if missing and
is tied to the tape by its size, length and content (not its name), so it
survives renaming or moving the file; a session for a different tape, or of a
newer version, is refused and left untouched.

Edits are anchored to times on the tape, not to positions, so they still
apply after the tape is analysed again with different thresholds. An edit can:

- accept a suggested cut,
- reject a cut (merging the two recordings),
- add a cut,
- move a cut,
- exclude a recording from export, or include it again,
- rename a recording.

With `--session`, `--apply-suggestions` is written into the file as accepted
suggestions rather than applied on the spot, so it is kept. An edit that no
longer matches any cut (within one second) is listed and kept in the file,
changing nothing. Today the command line writes only accepted suggestions;
the other kinds of edit exist in the file format and are meant for the
planned app, which is where they will be made.

## Checking a run against a tape you marked by hand

`vhssplit eval truth.json` runs the splitter on a tape and compares the result
with a truth file you wrote by watching it: where the blanks are, and where
recordings run back to back. It reports boundaries found by an automatic cut,
found only by a suggested cut, or missed; automatic cuts that were false; and,
with `--export-dir`, picture frames lost and blank left at the ends of the
exported files. It exits with an error unless all of that is clean. The file
format and scoring rules are in
[docs/truth-file-format.md](docs/truth-file-format.md).

## Which files it can read

Apple frameworks only (AVFoundation, VideoToolbox, Vision); no FFmpeg. MP4 or
MOV with H.264, HEVC, MPEG-4, ProRes, DV or Motion JPEG is safe. AVI, raw DV,
MPEG-2 and transport streams are "test, don't assume". MKV, WMV and lossless
capture codecs (HuffYUV, Lagarith, FFV1) cannot be read. **Quick test:**
`vhssplit probe <file>`, or open the file in QuickTime Player; if QuickTime
opens it, this will too.

## Architecture

```
Sources/VHSCore/
  Models.swift              Shared types
  GapDetector.swift         Samples -> gaps, cuts, segments   (pure, tested)
  BurnInDateParser.swift    OCR text -> date and clock        (pure, tested)
  FilenameParser.swift      Filename -> tape number and span  (pure, tested)
  DateResolution.swift      Voting, clock jumps               (pure, tested)
  SegmentNaming.swift       Segment -> filename               (pure, tested)
  CoverageLedger.swift      Accounts for every second         (pure, tested)
  TapeEdits.swift           Review edits applied to a tape    (pure, tested)
  TapeSession.swift         The session file
  MediaBackend.swift        Protocol: the container seam
  AVFoundationBackend.swift The only conformer today
  BurnInReader.swift        Vision wrapper
  AnalysisCache.swift       Cached samples per file
  CutExperiment.swift       Behind cut-probe
  Evaluation.swift          Behind eval
  Pipeline.swift            Orchestration, export, manifest
Sources/vhssplit/           Command-line tool
Tests/VHSCoreTests/
```

Everything above `MediaBackend` is plain logic with no media dependency,
which is why it can be tested without video files.

## Roadmap

Open work is listed in [docs/PLAN.md](docs/PLAN.md): tuning on real tapes,
running `cut-probe` on a real capture, and the SwiftUI app.
