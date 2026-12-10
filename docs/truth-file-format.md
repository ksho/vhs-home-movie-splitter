# Truth file

A truth file says where one tape's recordings really begin and end. You write
it by hand, once, by watching the tape. `vhssplit eval` then runs the splitter
on that tape and tells you whether it agreed with you.

It is a JSON file. Times are seconds from the start of the digitised file.

## Fields

| Field | Required | Meaning |
| --- | --- | --- |
| `duration` | yes | Length of the whole tape file, in seconds. |
| `source` | no | The tape's file name, looked up beside the truth file. You can give `--tape` instead. |
| `gaps` | no | Blank stretches between recordings, in tape order and not overlapping. Each has `start`, `end` and `kind`: `"black"`, `"snow"` or `"blue"`. Mark blank at the very start or end of the tape too. |
| `boundaries` | no | Places where one recording follows another with no blank at all. One time each. |
| `notBoundaries` | no | Stretches that look like a gap but are not, such as a dark scene. Each has `start`, `end` and an optional `note`. An automatic cut inside one is a false cut. |

Anything not in a gap is counted as picture. Anything else in the file is
rejected, and the error names the field to fix.

## Example

```json
{
  "source": "Tape 08.mp4",
  "duration": 3600,
  "gaps": [
    { "start": 0,      "end": 6.5,    "kind": "black" },
    { "start": 612.4,  "end": 616.9,  "kind": "snow" },
    { "start": 1500.0, "end": 1503.2, "kind": "blue" },
    { "start": 3595.0, "end": 3600,   "kind": "snow" }
  ],
  "boundaries": [2210.5],
  "notBoundaries": [
    { "start": 1810.0, "end": 1816.0, "note": "birthday candles, lights off" }
  ]
}
```

## How a run is scored

- A gap is found when a cut falls inside it. A boundary is found when a cut
  falls within one second of it.
- A boundary found by an automatic cut and one found only by a suggested cut
  are counted separately. Both count as found, and the suggested ones are
  listed so you can see what still needs a person.
- An automatic cut that matches no gap and no boundary is false.
- With `--export-dir`, the exported files are decoded. The picture frames in
  them are compared with the picture the truth file says the tape holds, and
  any shortfall is lost frames. Blank at the start and end of each file must
  be no more than half a second (change it with `--end-tolerance`).

The run passes only when no boundary is missed, no automatic cut is false, no
frame is lost and no file has too much blank at either end. Otherwise
`vhssplit eval` prints what failed and exits with an error.

```
vhssplit eval "Tape 08 truth.json" --export-dir "Tape 08-split"
```

A dark opening or closing scene counts as blank when measuring the ends of an
export, so keep it out of the very first and last frames of a truth tape.
