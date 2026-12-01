# Frame scheduler

`Scheduler` (in `Scheduler.swift`) decides when each picture goes on screen. It is pure: no clock, no global
settings, no GPU. `Pipeline.handle` gives it each source picture and puts the pictures on the display layer at
the times it returns. The same code runs offline on a recorded trace (`--simulate`) and in `--selftest`.

## What it decides

For each 30 fps source picture it returns a `FramePlan`:

- **mid**: when the generated in-between picture is shown.
- **orig**: when this original is shown, half a source interval later.
- **hold**: capture timestamp to the refresh that shows the original. This is the latency it adds.
- **effective offset** and the **audio delay** (the sound keeps to the 95th percentile of the recent holds).

How it gets there:

1. **Cadence.** A gap of 5 to 60 ms to the previous picture is "consecutive": a generated picture goes between
   them. The median of the last 60 gaps gives half a source interval (`nominalHalfMs`).
2. **Offset.** The time from schedule (follow mode, the default) or from capture to "generated picture ready" is
   learnt from the last 180 pictures, after the first 10. The offset is its 98th percentile plus a margin (2 ms,
   8 ms for 4K/BGRA). It goes up at once and comes down slowly. In follow mode each picture's own delivery delay
   is added, because the capture card's delay drifts in a sawtooth (its 60.000 Hz clock against the console's 59.94).
3. **Refresh slot.** With the display's refresh grid known, the generated picture goes on the first refresh at
   least `offset + lead` after capture (lead: 3 ms, 5 ms for 4K/BGRA). If the previous picture's rhythm is still
   reachable and at most one refresh plus the **hold band** (12 ms) later, that slot is kept instead. Without the
   band the hold flips between two levels at each step of the sawtooth, and every flip puts two pictures on one
   refresh or leaves one empty (flicker). The original goes `halfSlots` refreshes after the generated picture.

The dated comments in the code record the on-screen measurements behind each constant.

## Trace format

`--trace <file.csv>` writes one row per source picture. Rows are formatted and written on a background queue, so
it can stay on during play (about 1 MB per minute). The first two lines are comments: a version, and the
scheduler settings of the session (`# config follow_arrival=1 offset_ms=0 ...`). Then:

| column | meaning |
|---|---|
| `kind` | `frame` (scheduled), `pass` (pass-through, only the cadence is learnt), `reset` (start or mode switch) |
| `pts`, `arrival`, `sched`, `ready` | host-clock seconds: capture timestamp, delivery, scheduling, generated picture ready (empty if none) |
| `gap_ms` | `pts` minus the previous picture's, ms (-1 for the first) |
| `vs_target`, `vs_period` | next refresh and refresh period, seconds (0 = not known yet) |
| `big` | 1 for 4K or BGRA frames |
| `mode` | interpolation mode |
| `mid`, `orig`, `hold_ms`, `eff_offset_ms`, `audio_delay_ms`, `lead_ms` | the plan the scheduler returned |

Numbers are written in their shortest exact form, so a replay reads back the very same values.

## Record a session with the capture card

Quit Macap, then start it from Terminal with a trace file and play as usual:

```bash
~/Applications/Macap.app/Contents/MacOS/Macap --trace ~/Desktop/macap-trace.csv
```

The trace is complete when Macap quits. Without the card, `--file <video>` plays a video file in its place
(saved settings are not used).

## Simulate

```bash
Macap --simulate trace.csv [--hold-band ms] [--margin ms] [--lead ms] [--offset-pct p]
```

It replays the trace through a fresh `Scheduler` and prints the hold p50/p95, generated pictures ready after their
time (more than 8 ms late: dropped), refreshes with two pictures, refreshes left empty inside a 60 fps sequence,
and hold level changes per minute. Ready times are taken from the trace: they do not depend on the schedule.

With no option it also compares every replayed plan with the recorded one and exits with 1 on any difference.
That is the check that `Scheduler` still does what ran on screen. With an option it shows what that setting would
have done to the same session, for example:

```bash
for b in 12 6 0; do Macap --simulate trace.csv --hold-band $b; done
```

The picture model is simple: each picture lands on its planned refresh, and a late generated picture on the first
refresh it can still make. The 4 ms minimum spacing of the display layer and the compositor are not modelled.

## Self-test

`--selftest` (also with `MACAP_SELFTEST_NO_GPU=1`, as in CI) runs synthetic sessions: steady 30 fps on a 60 Hz and
a 120 Hz screen, a sawtooth delivery drift with 1 ms jitter, one 45 ms slow picture, and one 50 ms source gap. It
checks the hold bounds, the counts above, and a digest of every planned time. A change to the rule fails it; if
the change is intended, update the expected values in `SchedulerSelfTest.cases` and say why in the commit.
