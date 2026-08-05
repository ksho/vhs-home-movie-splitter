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
1992-04-05_Marching-Band_01.mp4
1992-04-05_Marching-Band_02.mp4
2026-08-04_03_undated.mp4          <- no date found; file date, marked
tape01-manifest.csv
```

Date leads so a folder sorts chronologically. The event name comes from the
source filename. The `_undated` suffix means the date is the file's own
timestamp — the date of the *transfer*, not of the recording — rather than
anything read off the tape.

Time of day stays out of filenames and goes in the manifest, alongside source
timecodes, which date source won, and its confidence.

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

The Mac App Store is a requirement, and that rules FFmpeg out — not only its
GPL builds. LGPL §6 requires that users be able to relink against a modified
library, which a sealed, signed, sandboxed bundle cannot offer. This is what
got VLC pulled from the store. Everything here is AVFoundation, VideoToolbox
and Vision.

That has a second benefit: decoding H.264 through VideoToolbox uses a decoder
Apple has already licensed for macOS, which keeps codec patent exposure off
this project. Export never decodes at all.

The cost is container support. AVFoundation reads MP4/MOV fine, but macOS lost
MPEG-2 program stream and most AVI support years ago. **Quick test:** drag a
file into QuickTime Player. If QuickTime opens it, this will too.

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
