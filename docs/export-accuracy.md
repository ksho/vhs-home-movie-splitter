# Export accuracy

Segments are copied out of the source without re-encoding. This note records
what each Apple-only way of doing that really produces, so the export can use
the one that loses no frame.

## Methods measured

All four copy compressed samples. None decodes or re-encodes video.

| Name | What it does |
| --- | --- |
| `export-session` | `AVAssetExportSession` with the passthrough preset and a `timeRange`. |
| `movie-insert` | `AVMutableMovie.insertTimeRange(_:of:at:copySampleData:)` with the sample data copied, then `writeHeader`. QuickTime movie container. |
| `reader-writer-at-start` | `AVAssetReader` with no output settings feeding `AVAssetWriter` inputs with no output settings. The reader's `timeRange` is the request and the writer session starts at the requested start. |
| `reader-writer-from-keyframe` | The same, but the writer session starts at the first sample the reader delivers. |

## What is measured

For each cut the probe writes the output, reopens it, and reports:

- where the output really starts and ends in source time, against the request
  (`start_error` and `end_error`: negative `start_error` means it starts early);
- frames shown before the requested start (`repeated_before_start`), requested
  frames that are not shown (`missing_in_range`) and frames shown past the end
  (`past_end`), from the frames a decoder presents;
- where the file physically starts (`physical_start_src`) and how many stored
  frames a player never shows (`hidden_frames`), which are the frames that
  would appear if the edit list were ignored;
- whether the track has an edit list, and its entries (`edit_list`, `edit_detail`);
- whether the video was copied: the byte size of every stored video sample is
  matched against the source's (`passthrough`, `samples_matched`), plus the
  codec fourcc (`codec`, `codec_same`);
- audio: first audio time in the output, its difference from the first
  presented video frame in milliseconds (`audio_minus_video_ms`), and codec.

Source frame times in these columns are matched to output frames by position
in the stream, not by picture content, so they can be produced for real
footage. That matching proved unreliable for cuts that start between keyframes
(see Results): for those, trust `hidden_frames`, `edit_list`, the codec columns
and the audio offset, and not the visible-range columns.

On generated clips the test adds a second, independent measurement. Every
generated frame carries its own number drawn across its top edge; the test
decodes each cut file the way a player would and reads the numbers back. These
are the `CUTPROBE|shown|` lines, and they are the authority on which frames a
cut shows.

## How to run it

On generated clips (needs a machine that can encode H.264):

    swift test --filter CutProbeTests 2>&1 | grep '^CUTPROBE|'

The clips are 12 seconds at 320x240, 30 fps, covering a one-second and a
four-second keyframe interval, frame reordering on, and a QuickTime file with
uncompressed audio cut into both MOV and MP4.

On a real file:

    vhssplit cut-probe tape.mp4 --start-after 600 --length 10 --keep-in ./cuts

`--keep-in` keeps the cut files so they can be played in QuickTime Player.
Each file is cut twice, once starting on a keyframe and once starting half way
to the next, with every method.

## Output format

Every line starts with `CUTPROBE|`. Three kinds:

    CUTPROBE|columns|clip|cut|method|container|req_start|req_end|status|...
    CUTPROBE|source|clip=...|duration=...|keyframes=...|largest_keyframe_gap=...
    CUTPROBE|row|<one value per column, in the order of the columns line>
    CUTPROBE|shown|clip|cut|method|container|wanted=a...b|shown=c...d|count=n|extra_before=n|missing=n|extra_after=n|...

`shown` lines appear only for generated clips. `wanted` and `shown` are frame
numbers in the source.

Times are seconds with three decimals. `n/a` means the value could not be
determined, for example frame counts when the stream does not match the
source and so was not copied. `status` is `ok`, `error` (the cut failed; the
reason is in `detail`) or `unreadable` (a file was written but could not be
measured).

## Results

Measured on a hosted Apple-silicon build machine: macOS 15.8, Xcode 16.4,
Swift 6.1, 7 December 2026. Five generated clips, two cuts each (one starting
on a keyframe, one starting between keyframes), four methods, 48 cut files.

### Which frames a cut shows

Read from the pictures (`CUTPROBE|shown|` lines), decoded as a player decodes.

| Clip | Cut starts | `export-session`, `movie-insert`, `reader-writer-at-start` | `reader-writer-from-keyframe` |
| --- | --- | --- | --- |
| 1 s keyframes, MP4 | on keyframe | exact | exact |
| 1 s keyframes, MP4 | between | exact | exact |
| 4 s keyframes, MP4 | on keyframe | exact | exact |
| 4 s keyframes, MP4 | between (2 s after keyframe) | exact | exact |
| reordering, 1 s keyframes, MP4 | on keyframe | exact | 2 frames missing at the start |
| reordering, 1 s keyframes, MP4 | between | 1 extra frame before the start, none missing | 1 frame missing at the start |
| reordering, 4 s keyframes, MOV | on keyframe | exact | exact |
| reordering, 4 s keyframes, MOV | between | exact | exact |
| PCM audio, MOV into MOV | both | exact | exact |
| PCM audio, MOV into MP4 | both | exact | exact |

"Exact" means every requested frame is shown, in order, with nothing before
the first or after the last.

- The first three methods behaved identically in every case. None ever lost a
  requested frame. The worst case was one extra frame (33 ms) before the start.
- `reader-writer-from-keyframe` lost one or two frames at the start of a clip
  with frame reordering. It is rejected.

### What is stored in the file

- A cut that starts on a keyframe stores exactly the requested frames and has
  no edit list.
- A cut that starts between keyframes stores everything from the previous
  keyframe and hides the lead-in with an edit list. With keyframes every
  second and a start half a second in, 15 frames are stored but not shown;
  with keyframes every four seconds and a start two seconds in, 60 frames.
  A player that honours edit lists (QuickTime Player, Photos, Safari, the
  decoder used here) shows the exact range. A player that ignores them would
  show the lead-in: up to one keyframe interval of earlier footage, repeated
  from the previous clip. Nothing is ever dropped in either case.
- The video codec was unchanged in all 48 files and the audio codec was
  unchanged in all 48. Without frame reordering, every stored sample matched
  the source byte for byte.
- Sound started with the first shown frame in every file from the first three
  methods (0.0 ms difference).
- Uncompressed audio from a QuickTime file was accepted into MP4 by every
  method.

### What did not work in the measurement

The position-based columns were wrong for cuts starting between keyframes:
they reported the stored range as the shown range (for example 2.0–6.0 s for
a file that shows 2.5–6.5 s), and with frame reordering they failed to match
stored samples to the source at all. The picture-based lines above replaced
them as the evidence. On a real file, `cut-probe` therefore tells you whether
there is an edit list, how many frames are hidden, and whether codecs are
unchanged, but its visible-range columns for between-keyframe cuts should not
be trusted; play the kept files to check a real tape's cuts.

## Decision

The export keeps using `AVAssetExportSession` with the passthrough preset and
a time range. It is the simplest of the three methods that never lost a frame,
and it is the method already in use.

Tolerance to hold the export to, from these measurements: no requested frame
missing; at most one frame extra at either edge as shown by a player; and the
stored lead-in before a cut never longer than the source's largest keyframe
interval.

Not yet measured: the owner's real captures (their keyframe spacing, and
whether the capture device's files behave like these generated ones). Run
`vhssplit cut-probe` on one real tape and play the kept files before relying
on this for the whole collection.
