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

Source frame times are matched to output frames by position in the stream, not
by picture content, so the measurement also works on real footage.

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

Times are seconds with three decimals. `n/a` means the value could not be
determined, for example frame counts when the stream does not match the
source and so was not copied. `status` is `ok`, `error` (the cut failed; the
reason is in `detail`) or `unreadable` (a file was written but could not be
measured).

## Results

RESULTS PENDING: filled from the first measured run
