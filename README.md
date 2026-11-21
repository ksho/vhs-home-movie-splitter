# vhs-home-movie-splitter

Splits a digitised VHS tape — one long file covering a whole cassette — into
one file per recording, named by the date the recording was made.

Boundaries come from the blank tape between recordings (cuts to black, analog
snow) and, where the camcorder burned a timestamp into the picture, from the
clock itself. Dates come from that burned-in stamp, from the source filename,
or failing both from the file's own date, clearly marked as a guess.

## Status

**Step 1 of 2.** This is the core library plus a command-line tool. The SwiftUI
app comes next and will sit on top of the same `VHSCore` package.

> **Not yet compiled.** This was written in a Linux container with no Swift
> toolchain, so nothing here has been built or run. The deterministic layers —
> gap detection, date parsing, filename parsing, naming — have thorough unit
> tests that run without any media files, and those are the parts to trust
> first. The AVFoundation and Vision layers are written carefully against the
> documented APIs but are unverified. Expect to fix compile errors on the first
> `swift build`.

```sh
swift build
swift test          # detection, parsing, naming — no media files needed
```

## Using it

```sh
# What is this file, and can macOS read it natively?
swift run vhssplit probe tape01.mp4

# Look at the detection signals before trusting any thresholds
swift run vhssplit plot tape01.mp4

# Detect segments and dates, write nothing
swift run vhssplit analyze tape01.mp4

# Split for real
swift run vhssplit split tape01.mp4 -o ~/Movies/tape01
swift run vhssplit split tape01.mp4 --dry-run   # names only
```

### Calibrate first

Run `plot` on one tape you know well before anything else. It prints a strip
showing how every sampled instant was classified, plus histograms of the
underlying values:

```
Timeline   # content   . black   ~ snow   (blank = no samples)
  ####################......########################~~~~~~###############
```

Set `--black-luma` just above where the black cluster ends and
`--noise-deviation` just below where the snow cluster begins. Defaults are
starting points, not measurements of your tapes.

Re-running detection is instant — analysis is cached per file, so changing a
threshold replays the cached samples instead of decoding the tape again. Use
`--no-cache` to force a fresh pass, `clear-cache` to discard everything.

`plot --csv out.csv` dumps raw per-sample values if you would rather plot them
somewhere real.

## Output

```
1990-09-03_01.mp4                  <- read off the tape
1994-02-19_Alice-Shoulers-60th-Bday_01.mp4   <- single-day label
1990-07-06_02_est.mp4              <- label spans the tape; opening date
2026-08-04_03_undated.mp4          <- nothing known; file date
tape08-manifest.csv
```

Date leads so a folder sorts chronologically. Two markers distinguish the two
kinds of guess: `_est` means the date came from a label covering the whole
cassette, `_undated` means it came from the file's own timestamp — the date of
the *transfer*, not of the recording. Anything unmarked was actually read.

Time of day stays out of filenames and goes in the manifest, alongside source
timecodes, the tape's catalogue number, the label's span, which date source
won, and its confidence.

## Tape labels

Labels in this collection look like:

```
07. Home Movies 2-24-90 -.mp4
08. Home Movies 7-6-90 - 12-12-90.mp4
12. Home Movies 8-17-91 and 9-6-91.mp4
19. Home Movies 8-93 - 12-25-93.mp4
20A. Home Movies 2-19-94 only Alice Shouler's 60th Bday.mp4
35. Home Movies St. Patrick's Christmas Show 12-2001.mp4
```

**These are spans, not dates.** `7-6-90 - 12-12-90` covers five months of
cassette, so it cannot date any one recording on it. Taking the first date and
stamping it on every segment would mislabel all of them but the first.

What a span *is* good for is bounding. Any timestamp OCR reads outside the
labelled window is a misread, and gets dropped before it can win a vote — or,
worse, manufacture a clock-jump boundary and split the tape at random. Slack is
45 days at each end, because these were written by hand from memory: the job is
to reject a reading wrong by years, not police one wrong by a fortnight.

Precision is preserved rather than invented. `8-93` stays August 1993, not
August 1st. A label that names one day (`2-19-94 only ...`) does date its
recordings; one that trails off (`2-24-90 -`) does not.

The leading catalogue number is parsed out before date matching, so `07.` can
never be mistaken for part of a date. `Home Movies` appears on every file and
carries no information, so it is stripped — configurable via
`ignoredFilenamePhrases`, since the phrase is whatever the person doing the
transfer happened to type.

## How it works

**Analysis** samples a few frames per second at 64×48 greyscale and records
three numbers per frame: mean luma, luma standard deviation, and the change
from the previous frame. Black gaps are dark *and* flat *and* still; analog
snow has extreme spatial deviation *and* changes completely frame to frame.
Requiring both conditions is what keeps a night shot from reading as black and
a busy picture from reading as snow.

Sampling uses a wide time tolerance so the decoder can return the nearest
keyframe instead of decoding forward to an exact frame — on typical captures
that keeps the pass close to I-frame-only. Since export snaps to keyframes
anyway, nothing downstream could use finer precision. The timeline is split
across concurrent readers, scaled to the hardware; this is the only expensive
stage, so it is the only one worth parallelising.

**Dates** are read with Vision from the bottom strip of the frame, upscaled and
hard-contrasted first. The parser is built around real captures:

```
PM12:17          AM 1:34
APR. 5 1992      DEC.26 1991
```

Note the AM/PM prefix, the trailing period on the month, and that the space
after it is optional. Over bright footage the stamp picks up speckle between
the day and the year, so the day/year split is recovered from digit runs rather
than a fixed separator — `APR. 5<noise>1992` still parses. A date must be
confirmed by at least two frames before it is believed; a wrong date is worse
than no date because it looks authoritative.

**Clock jumps** are a boundary signal in their own right. Two recordings made
back to back — camera stopped, restarted the next day, no blank tape between —
are invisible to black and snow detection. A date change or a backwards clock
splits the tape even where the picture runs straight through.

**Export** copies byte ranges without re-encoding, so it is fast and lossless,
and cuts land on the nearest keyframe.

## Architecture

```
Sources/VHSCore/
  Models.swift              Shared types
  GapDetector.swift         Samples -> segments          (pure, tested)
  BurnInDateParser.swift    OCR text -> date and clock   (pure, tested)
  FilenameParser.swift      Filename -> date and event   (pure, tested)
  DateResolution.swift      Voting, clock jumps          (pure, tested)
  SegmentNaming.swift       Segment -> filename          (pure, tested)
  MediaBackend.swift        Protocol: the container seam
  AVFoundationBackend.swift The only conformer today
  BurnInReader.swift        Vision wrapper
  AnalysisCache.swift       Cached samples per file
  Pipeline.swift            Orchestration
Sources/vhssplit/           CLI
Tests/VHSCoreTests/         Runs without media files
```

Everything above `MediaBackend` is pure logic with no media dependency, which
is why it can be tested properly and why the GUI can reuse all of it.

## Why no FFmpeg

The Mac App Store is a requirement. GPL builds of FFmpeg are out — that is
what got VLC pulled in 2011. LGPL builds are a grey area rather than a hard
no: LGPL asks that users be able to relink against a modified library, which a
signed store bundle cannot offer directly, but at least one developer has
publicly documented passing Mac App Store review in 2026 with statically
linked LGPL libmpv/FFmpeg, a written source offer, and object files on
request. FFmpeg's own compliance checklist asks for dynamic linking, so that
route rests on one reading of the licence and wants a lawyer's opinion before
anything is sold on it.

So version 1 is AVFoundation, VideoToolbox and Vision only: no licence
question at all, and H.264 decodes through a decoder Apple has already
licensed. An LGPL FFmpeg `MediaBackend` remains a real option later for
formats Apple cannot read.

The cost is format coverage. MP4/MOV with H.264, HEVC, MPEG-4, ProRes, DV or
Motion JPEG is safe. AVI, raw DV, MPEG-2 and transport streams are
"test, don't assume". MKV, WMV, and lossless capture codecs (HuffYUV,
Lagarith, FFV1) are not readable natively at all. **Quick test:** `vhssplit
probe <file>`, or drag the file into QuickTime Player — if QuickTime opens it,
this will too.

## Roadmap

- **SwiftUI app** — drag-and-drop queue, timeline with thumbnails, editable
  dates and boundaries, signal graph overlay, batch export.
- **Refinement pass** — dense decode in narrow windows around candidate gaps,
  for tapes where keyframe-granularity sampling proves too coarse.
- **Legacy containers** — own demuxers for AVI and MPEG-2 program stream,
  feeding VideoToolbox, slicing at GOP boundaries on export. Tractable
  precisely because nothing is being transcoded, and App Store clean since no
  third-party code is involved. These arrive as `MediaBackend` conformers;
  nothing else changes.
- **Year-only filenames** — `Christmas 1991` currently yields an event name but
  no date.
- **Interpolating within a span** — segments on a tape labelled across five
  months currently all take the opening date plus an index. Spreading them
  across the span would sort better but fabricates precision, so it is off by
  default and wants to be a deliberate choice.
