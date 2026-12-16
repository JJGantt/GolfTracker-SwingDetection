# The stroke auditing pipeline

**Status: designed 2026-12-16, not built.** This is the whole design as Jared decided it. When
something here is built, change this file to say what is now true, part by part.

"The stroke auditing pipeline" (or "stroke audits") is what Jared means by this name in any
session. It is how StrokeSaver gets a round's strokes right without him checking each one: the
watch decides live, and a model checks the watch's work afterwards by LOOKING AT PLOTS of the
motion, the way a person can tell a stroke from noise at a glance.

## Why

On the watch, detection is a set of numeric gates (`StrokeSaverAlgorithms`, `PostPairingGates`,
thresholds in `detector_config`). On the 2026-10-25 Wedgefield round it caught roughly 90% of
strokes, kept at least one non-stroke (hole 4's stroke 4), and real strokes sit right at several
gate limits (`docs/V1_PUNCHLIST.md` Part 7). Read as images, the classes separate cleanly; read as
numbers, they do not.

What a stroke looks like in the three-panel plot (rotation rate x/y/z, wrist acceleration x/y/z,
800 Hz acceleration high-passed above 30 Hz):

- **Putt**: the wrist still at address; one smooth hump on a single rotation axis (the
  backstroke); a clean crossing through zero at the top; a smooth swing the other way; at impact a
  sharp spike on all three acceleration axes and an 800 Hz burst at the same instant. Rotation
  peaks around 1-3.6 rad/s.
- **Full swing**: still; a slow backswing hump (~4-5 rad/s); a near-zero pause at the top; a
  25-50 rad/s spike with a 10-20 g acceleration spike; a decaying follow-through.
- **Not a stroke**: no still setup, jittery motion on every axis, no single smooth hump, no impact
  burst.

## Labels: what the data says versus what is true

`swing_events.classification` is the detector's own verdict and `club_type` is the club selected
on the watch. Neither is ground truth. `label` / `not_a_stroke_reason` record what happened to a
detection (kept, undone, replaced as practice), which can also be wrong (2026-09-07 has two "false
positives" that are textbook putts). A verdict from this pipeline says **stroke** or **not a
stroke**, and calls it a putt or a full swing only when the shape makes that certain. Where on the
course it happened (on a green polygon, on a tee) is supporting evidence for which kind.

## The parts

### 1. Live detection stays as it is

The watch's gates and thresholds are unchanged by this pipeline. Only what passes them becomes a
stroke on the watch, live, with no network involved.

### 2. A looser net decides what the model sees (two tiers)

The same post-pairing gates are evaluated a second time with looser limits, new
`detector_config` keys of their own (the live keys are untouched):

| live key | live | review limit |
|---|---|---|
| `unifBaselineTVMax` | 0.4 | 0.6 |
| `unifContactMinExtrema` | 3 | 2 |
| `unifContactTVSumMin` | 0.1 | 0.04 |
| `unifBsToFsMin` | 0.3 | 0.2 |
| `unifExtremaSpreadMax` | 0.75 | 0.9 |
| `unifMaxReversals` | 5 | unchanged |

The basis for each value is the gate-headroom table in `docs/V1_PUNCHLIST.md` Part 7.

- **Passes the live gates**: a stroke, uploaded as now. The model may reject it.
- **Fails live, passes the review limits**: a **candidate**, uploaded at once with its motion and
  NOT added as a stroke. The model may accept it, which adds the stroke at the candidate's time and
  position.

A candidate exists only when the detector reached the gates (setup found, backswing and
downswing paired). A miss before that leaves no candidate; part 5 covers it.

Today rejections are uploaded only when a manual stroke claims them
(`claimAllRejectionsSinceLastStroke` → `false_negative_groups`); the review tier uploads every
rejection that passes the review limits as it happens.

### 3. The reviewer: one model call per upload

Each uploaded detection or candidate, once its motion files have landed, gets ONE model call (the
API, not a Claude Code session, so nothing clutters his session list). It is triggered by the
database, never by a poll: the row landing (a trigger or realtime) starts it. It runs server-side,
on Fly first, per the three-machines rule in `~/CLAUDE.md`.

The call gets:

- the three-panel plot of this upload (rendered server-side from the stored CSVs);
- **a reviewer brief**: a focused document written for the reviewer alone, not the project docs.
  It says what a stroke is and how each kind shows in the three panels (the shapes above, and
  their variants: long and short putts, chips, pitches, punch shots, full swings with each club,
  practice swings and waggles, and the kinds of non-strokes), what each context field means and
  how far to trust it (the labels section above), and that a doubtful shape is a stroke: the
  reviewer removes a stroke only when it is clearly not one;
- **many reference plots**, labelled by what they really are (judged from the plot, not taken from
  `classification`), chosen from the archive of recorded strokes to cover the whole range of
  shapes, speeds and magnitudes, plus the non-strokes; prompt-cached so they cost little per call;
- **the archive in numbers, as background only**: for every recorded stroke kind, the measured
  ranges (peak rotation, impact strength, durations). **The shape decides; the numbers never do.**
  A value outside the archive's ranges is never a reason to call something not a stroke: a shape
  that looks like a stroke is a stroke at any magnitude, and finding the real strokes the numbers
  (and the watch's numeric gates) would miss is the point of the reviewer. The ranges only help it
  read a plot's scale;
- context: club selected, hole, distance to the green polygon, steps since the last stroke, the
  detector's own classification (marked as the detector's).

**Tested before it acts.** Its verdicts do not touch a round until it passes an evaluation on
the archive, reported to Jared with every disagreement shown as a plot:

- every recorded real stroke not used as a reference (all shapes, clubs, speeds and magnitudes),
  to measure how often it calls a real stroke "not a stroke"; the point is that it is not too
  picky, and the target is that it never does;
- the real strokes at the edges: the strongest and the weakest recorded (highest and lowest peak
  rotation and impact, longest and shortest), which must all be accepted, to show it accepts a
  stroke outside the archive's ranges by its shape;
- the known non-strokes (undone detections, farmed false positives from Swing Test sessions), to
  measure what it catches;
- the rows whose stored label is wrong (the 2026-09-07 putts stored as false positives), to check
  it judges the shape and not the label.

The evaluation is a script that can be re-run whenever the brief, the references or the model
change, and its latest result is written here.

Its verdict **stands on its own**; Jared does not confirm it:

- a stroke judged not a stroke is removed (the same path as undo: delete the stroke, flip the
  event to `false_positive`, record that the reviewer did it);
- a candidate judged a stroke is added;
- every verdict is stored with its reasoning, so it is both an audit trail and a training label.

A verdict that **changes** the round starts a **session** (one per change), so the change is
visible to him and can be questioned. A verdict that agrees with the watch starts nothing.

Image budget (Opus 5.5, from the vision docs): at most 2,576 px on the long edge and 4,784 visual
tokens, about $0.02 an image. A three-second plot needs far less than that.

### 4. A manual stroke starts a session that finds the real swing

When Jared adds a stroke by hand, the watch missed one. That starts a **session** (visible in his
list), which:

1. looks back from the moment of the manual add through the saved motion (part 5) and the
   candidates, plotting a wide window, then zooming in on what looks like a stroke;
2. uses where he was (the round's path samples), steps, the hole and the green polygon to judge
   what kind of stroke it was and where it was hit;
3. moves the manual stroke to the swing's actual time and GPS position, records what it found,
   and labels the matching motion as a missed stroke for training.

### 5. The whole round's motion is saved

The watch uploads its rolling motion buffer in chunks (it already keeps 180 s of 100 Hz motion in
memory; chunks of 3-5 minutes), so any later audit can read everything. The model does not watch
this stream continuously. It is there so that any session can be asked "go back through hole 7 and
count the strokes" and plot the whole hole.

Volume, measured 2026-10-25: detections alone already upload ~290 KB each (~50 MB a round).
Continuous 100 Hz motion is ~12 KB/s as CSV (~190 MB a round), and 3 KB/s as 16-bit binary
(~50 MB a round before compression), so it is sent as binary. Its battery cost is measured from
the per-hole battery rows (`battery.holeChange`) on the first round with it on, and written here.

## Defects fixed alongside (traced in `docs/V1_PUNCHLIST.md` Part 7)

- **D1**: a practice-replaced stroke deleted while offline came back on the server, which
  showed up as duplicate stroke numbers and 4 extra strokes at Wedgefield. A deleted stroke id
  must be impossible to re-insert.
- **D2**: a putt can be replaced by the next full swing. The exemption covers only the new swing.
- **D3**: walking off the last green of a course whose holes are hand-placed adds a hole 19.

## Doing this from a new session

Read this file, then `docs/V1_PUNCHLIST.md` Part 7 for the measurements. The plotting code used
to read the shapes lives in the algorithms repo's `swing_detection/` (`sb.py` downloads motion
files; `shape_plot.py` is the 800 Hz contact plot). Motion files are in the `swing-motion`
storage bucket: `<user>/<event>.csv` (100 Hz) and `<user>/<event>_raw.csv` (800 Hz).
