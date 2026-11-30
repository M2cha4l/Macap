#!/bin/bash
# Summarizes Macap's log of the current run (default ~/Library/Logs/Macap/stats.log) for tuning:
# events, then 5-minute bins of picture rates, engine time and late or dropped pictures, then a verdict.
# BLACK PICTURE: most pictures of the bin are flat grey-black, i.e. no game picture reaches the card.
# Uses only awk, so it runs on any Mac.
log=${1:-$HOME/Library/Logs/Macap/stats.log}
[[ -f "$log" ]] || { echo "no log at $log (has Macap run yet?)"; exit 1; }
awk '
function flush(   n) {
  if (bn == 0) return
  printf "  ~%3d min  in %5.1f  out %5.1f  engine p50 %5.1f p95 %5.1f ms  late %d  dropped %d  skipped %d%s\n",
    bstart / 60, bin / bn, bout / bn, (be ? be50 / be : 0), (be ? be95 / be : 0), blate, bdrop, bskip, (bchk && bblack > 0.8 * bchk ? "  BLACK PICTURE" : "")
  skipTotal += bskip
  allE += (be ? be50 / be : 0); nE++
  if (be && be50 / be > worst) worst = be50 / be
  if (first == 0 && be) first = be50 / be
  last = (be ? be50 / be : last)
  bn = bin = bout = be = be50 = be95 = blate = bdrop = bblack = bchk = bskip = 0
}
/^started:/ { print $0; next }
/^(tile mode|interp size)/ { sysmode = 1 }
/^(device|rife mode|tile mode|interp size|upscale|mode|screen|audio|hardware benchmark|reconnected|capture device lost|window source|no matching|sample saved|game content)/ {
  ev[++nev] = sprintf("  [~%d min] %s", rows / 60, substr($0, 1, 150)); next }
/^src / {
  rows++
  if ($0 ~ /pass-through/) { passRows++; next }
  match($0, /in [0-9.]+ fps/); i = substr($0, RSTART + 3, RLENGTH - 7) + 0
  match($0, /out [0-9.]+ fps/); o = substr($0, RSTART + 4, RLENGTH - 8) + 0
  match($0, /late [0-9]+/); l = substr($0, RSTART + 5, RLENGTH - 5) + 0
  match($0, /dropped [0-9]+/); d = substr($0, RSTART + 8, RLENGTH - 8) + 0
  if (i < 15) next
  if (bn == 0) bstart = rows
  bn++; bin += i; bout += o; blate += l; bdrop += d
  if (bn >= 300) flush()
  next
}
/^   stages all pictures/ && bn > 0 {
  match($0, /engine p50 [0-9.]+ p95 [0-9.]+/); split(substr($0, RSTART, RLENGTH), a, " ")
  be++; be50 += a[3]; be95 += a[5]; next
}
/^   stages: scale/ && bn > 0 {
  match($0, /engine [0-9.]+/); v = substr($0, RSTART + 7, RLENGTH - 7) + 0
  be++; be50 += v; be95 += v; next
}
/^   skipped while busy so far/ {
  v = $6 + 0; if (v >= lastSkip) bskip += v - lastSkip; lastSkip = v; next
}
/^   rife check: orig BGRA/ {
  split($0, c, " "); bchk++; if (c[5] + 0 == c[6] + 0 && c[6] + 0 == c[7] + 0 && c[5] + 0 < 20) bblack++; next
}
END {
  flush()
  print "events:"; for (k = 1; k <= nev && k <= 40; k++) print ev[k]
  if (nev > 40) print "  ... " nev - 40 " more"
  if (passRows) printf "passthrough: %d s\n", passRows
  if (nE == 0) { print "verdict: no interpolated stream in this log"; exit }
  if (sysmode) {
    printf "verdict (system interpolation): engine first %.1f ms, last %.1f ms, worst bin %.1f ms; pictures skipped while busy: %d\n", first, last, worst, skipTotal
    if (skipTotal > 30) print "  interpolation too slow for this mode: pick a faster mode (Quality -> Sharp -> Balanced -> Fast)"
    else print "  the mode holds; where in is under 30, the game itself dropped frames"
    exit
  }
  printf "verdict: engine p50 first %.1f ms, last %.1f ms, worst %.1f ms (budget 25.5 ms for 60 fps)\n", first, last, worst
  if (worst > 25.5) print "  engine over budget: pick a faster mode or a lower resolution"
  if (last > first + 4) print "  engine time climbed during the run: see REFERENCE.md, Slowdown over time"
}' "$log"
