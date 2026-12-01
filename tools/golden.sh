#!/bin/zsh
# Replay regression ("golden") test: replays the clips in tests/golden/clips.txt in all four interpolation modes and
# compares every generated picture byte for byte with the approved baseline. Runs locally only (needs VideoToolbox).
#
#   tools/golden.sh baseline   replay and store the result as the baseline
#   tools/golden.sh check      replay and compare; exit 0 when every picture is identical. Otherwise write a page that
#                              shows old and new side by side, print its path and exit 1
#   tools/golden.sh accept     after a person looked at that page and approves, make the checked pictures the baseline
#
# Build first (./build.sh). The baseline lives in ~/Library/Application Support/Macap/golden (MACAP_GOLDEN overrides).
# The clips are read from ~/Library/Application Support/Macap/samples and never changed.
# A changed picture goes to a person: pixel-error numbers did not match what players see. The page also shows a
# decimated ground-truth error (drop picture k, interpolate it from k-1 and k+1, compare with the real one) for
# information only.
set -euo pipefail
cd "$(dirname "$0")/.."
typeset -F SECONDS=0

ROOT=$PWD
APP=$ROOT/Macap.app/Contents/MacOS/Macap
SAMPLES="$HOME/Library/Application Support/Macap/samples"
GOLDEN=${MACAP_GOLDEN:-"$HOME/Library/Application Support/Macap/golden"}
BASE=$GOLDEN/baseline
PENDING=$GOLDEN/pending
WORK=$GOLDEN/.work
FRAMES=6                                  # pictures used per clip; ground truth exists for pictures 1 ... FRAMES-2

MODES=(fast balanced sharp quality)
typeset -A MODE_ARGS=(
    fast     "--tiles 1"
    balanced "--tiles 4"
    sharp    "--grid 3 3 960 540 64 36"
    quality  "--grid 3 3 1120 632 80 48"
)

fail() { print -u2 "golden: $*"; exit 2; }
say() { print "golden: $*"; }

clip_names() { awk '!/^#/ && NF { print $1 }' "$ROOT/tests/golden/clips.txt"; }

# clipcopy <src clip dir> <dst clip dir> <picture index>...: writes a clip that holds only those pictures.
clipcopy() {
    python3 -I - "$@" <<'PY'
import json, os, sys
src, dst, idx = sys.argv[1], sys.argv[2], [int(i) for i in sys.argv[3:]]
m = json.load(open(os.path.join(src, "meta.json")))
if m["frameCount"] <= max(idx):
    sys.exit(f"{src} has {m['frameCount']} pictures, needs {max(idx) + 1}")
os.makedirs(dst, exist_ok=True)
with open(os.path.join(src, "frames.nv12"), "rb") as f, open(os.path.join(dst, "frames.nv12"), "wb") as o:
    for i in idx:
        f.seek(i * m["frameBytes"])
        o.write(f.read(m["frameBytes"]))
m["frameCount"] = len(idx)
if "frames" in m:
    m["frames"] = [m["frames"][i] for i in idx]
json.dump(m, open(os.path.join(dst, "meta.json"), "w"), indent=1)
PY
}

# replay <mode> <out dir> <extra flag or ""> <clip dir>...
replay() {
    local mode=$1 out=$2 flag=$3; shift 3
    mkdir -p "$out"
    local line
    line=$("$APP" --replay "$@" ${=MODE_ARGS[$mode]} --out "$out" ${flag:+$flag} 2>>"$WORK/replay.log" | grep '^engine' || true)
    [[ -n "$line" ]] || fail "replay in mode $mode wrote no pictures (see $WORK/replay.log)"
    print "  $mode: ${line#engine }"
}

# Replays every clip in every mode into $WORK and writes $WORK/hashes.tsv (mode, picture, sha256).
replay_all() {
    rm -rf "$WORK"; mkdir -p "$WORK/in"
    [[ -x "$APP" ]] || fail "build first: $APP is missing"
    local name dirs=()
    for name in $(clip_names); do
        [[ -f "$SAMPLES/$name/meta.json" ]] || fail "clip $name is not in $SAMPLES"
        clipcopy "$SAMPLES/$name" "$WORK/in/$name" $(seq 0 $((FRAMES - 1)))
        dirs+=("$WORK/in/$name")
    done
    clip_names > "$WORK/clips.txt"
    shasum -a 256 "$APP" | cut -d' ' -f1 > "$WORK/app.sha256"
    say "replaying ${#dirs} clips in ${#MODES} modes"
    local mode
    for mode in $MODES; do
        replay $mode "$WORK/mids/$mode" --mid-only $dirs
        (cd "$WORK/mids/$mode" && shasum -a 256 *_mid.png) | awk -v m=$mode '{ print m "\t" $2 "\t" $1 }' >> "$WORK/hashes.tsv"
    done
}

mae_tool() {
    local bin=$GOLDEN/.bin/png_mae src=$ROOT/tools/png_mae.swift
    if [[ ! -x "$bin" || "$src" -nt "$bin" ]]; then
        mkdir -p "${bin:h}"
        swiftc -O -o "$bin" "$src" 2>>"$WORK/replay.log" || fail "could not compile $src"
    fi
    print -r -- "$bin"
}

# ground_truth <mode> <clip>...: appends (mode, clip, picture, mean abs error) to $WORK/gt.tsv. Picture j is
# interpolated from j-1 and j+1 (a copy of the clip with every other picture) and compared with the real picture j.
ground_truth() {
    local mode=$1; shift
    local name j dirs=() decs=() pairs=()
    for name in "$@"; do
        dirs+=("$WORK/in/$name")
        if [[ ! -d "$WORK/dec/$name~even" ]]; then
            clipcopy "$WORK/in/$name" "$WORK/dec/$name~even" $(seq 0 2 $((FRAMES - 1)))
            clipcopy "$WORK/in/$name" "$WORK/dec/$name~odd" $(seq 1 2 $((FRAMES - 1)))
        fi
        decs+=("$WORK/dec/$name~even" "$WORK/dec/$name~odd")
    done
    replay $mode "$WORK/full/$mode" "" $dirs
    replay $mode "$WORK/decmids/$mode" --mid-only $decs
    local bin; bin=$(mae_tool)
    for name in "$@"; do
        for j in $(seq 1 $((FRAMES - 2))); do
            local half=$(( (j + 1) / 2 )) par=even
            (( j % 2 )) || { half=$(( j / 2 )); par=odd; }
            pairs+=("$WORK/full/$mode/${name}_${j}_b.png	$WORK/decmids/$mode/${name}~${par}_${half}_mid.png")
            print -r -- "$mode	$name	$j"
        done
    done > "$WORK/gt.keys"
    print -l -- $pairs | "$bin" | paste "$WORK/gt.keys" - >> "$WORK/gt.tsv"
}

# Writes $WORK/report.html for the rows of $WORK/changes.tsv (mode, picture, changed|added|removed).
write_report() {
    local page=$WORK/report.html mode pic st clip k old new gtold gtnew
    {
        print '<!doctype html><meta charset="utf-8"><title>Macap golden check</title><style>
body{font:14px -apple-system,sans-serif;margin:24px;background:#111;color:#ddd}
h1{font-size:20px}h2{font-size:15px;margin:28px 0 6px}a{color:#8cf}
.row{display:grid;grid-template-columns:1fr 1fr;gap:8px}figure{margin:0}figcaption{color:#999;margin:2px 0}
img{width:100%;display:block;background:#222;image-rendering:pixelated}.flip img{cursor:zoom-in}
.note{color:#aaa;max-width:70em}.st{color:#fc6}</style>'
        print "<h1>Macap golden check: $(wc -l < "$WORK/changes.tsv" | tr -d ' ') pictures differ from the baseline</h1>"
        print "<p class=note>Built from app $(cut -c1-12 "$WORK/app.sha256") on $(date '+%Y-%m-%d %H:%M'). Look at each pair at full size (click a picture). Hold the mouse over the large picture to flip between old and new; this shows small changes such as speckles on fences best. If every new picture looks as good as or better than the old one, run <code>tools/golden.sh accept</code>. Otherwise fix the regression and run <code>tools/golden.sh check</code> again.</p>"
        print "<p class=note>Ground truth (information only): picture k is interpolated from pictures k-1 and k+1 and compared with the real picture k (mean absolute error in 8-bit RGB steps, lower is closer). Pixel errors did not match what players see, so they do not decide.</p><ul>"
        while IFS=$'\t' read -r mode pic st; do print "<li><a href=\"#$mode-$pic\">$mode · ${pic%_mid.png}</a> <span class=st>$st</span>"; done < "$WORK/changes.tsv"
        print '</ul>'
        while IFS=$'\t' read -r mode pic st; do
            k=${${pic%_mid.png}##*_}; clip=${pic%_${k}_mid.png}
            old="old/$mode/$pic"; new="mids/$mode/$pic"
            [[ $st == removed ]] && new=""
            [[ $st == added ]] && old=""
            gtold=$(awk -F'\t' -v m=$mode -v c=$clip -v j=$k '$1==m && $2==c && $3==j {print $4}' "$BASE/gt.tsv" 2>/dev/null)
            gtnew=$(awk -F'\t' -v m=$mode -v c=$clip -v j=$k '$1==m && $2==c && $3==j {print $4}' "$WORK/gt.tsv" 2>/dev/null)
            print "<h2 id=\"$mode-$pic\">$mode · $clip · between pictures $((k - 1)) and $k <span class=st>$st</span></h2>"
            local gt="Ground truth for picture $k: old ${gtold:-n/a}, new ${gtnew:-n/a}."
            (( k > FRAMES - 2 )) && gt="No ground truth for the last picture of a clip."
            print "<p class=note>$gt Originals: <a href=\"full/$mode/${clip}_${k}_a.png\">picture $((k - 1))</a>, <a href=\"full/$mode/${clip}_${k}_b.png\">picture $k</a>.</p>"
            print "<div class=row><figure><figcaption>old (baseline)</figcaption>${old:+<a href=\"$old\"><img loading=lazy src=\"$old\"></a>}</figure>"
            print "<figure><figcaption>new</figcaption>${new:+<a href=\"$new\"><img loading=lazy src=\"$new\"></a>}</figure></div>"
            if [[ -n "$old" && -n "$new" ]]; then
                print "<figure class=flip><figcaption>flip: <b>new</b> (hover shows old)</figcaption><a href=\"$new\"><img loading=lazy src=\"$new\" data-old=\"$old\" data-new=\"$new\"></a></figure>"
            fi
        done < "$WORK/changes.tsv"
        print '<script>for (const i of document.querySelectorAll(".flip img")) {
  const cap = i.closest("figure").querySelector("b");
  i.onmouseenter = () => { i.src = i.dataset.old; cap.textContent = "old" };
  i.onmouseleave = () => { i.src = i.dataset.new; cap.textContent = "new" };
}</script>'
    } > "$page"
}

baseline() {
    replay_all
    say "ground truth"
    : > "$WORK/gt.tsv"
    local mode
    for mode in $MODES; do ground_truth $mode $(clip_names); done
    rm -rf "$BASE" "$PENDING"
    mkdir -p "$BASE"
    mv "$WORK/mids" "$WORK/hashes.tsv" "$WORK/gt.tsv" "$WORK/clips.txt" "$WORK/app.sha256" "$BASE/"
    rm -rf "$WORK"
    say "baseline of $(wc -l < "$BASE/hashes.tsv" | tr -d ' ') pictures in $BASE ($(du -sh "$BASE" | cut -f1), ${SECONDS%.*} s)"
}

# The system engine can give a different picture once when another app uses it at the same time (2026-11-30: 1 of
# 180 pictures differed during a release while Macap played; the next run matched the baseline). Each clip with a
# changed picture is replayed once more: a picture that then matches the baseline is a flake, not a change. Its
# first-run copy goes to $GOLDEN/flakes/ for a look. Rewrites $WORK/changes.tsv without the flakes.
confirm_changes() {
    local mode pic st name h f base kept=() dir=$GOLDEN/flakes/$(date '+%Y%m%d-%H%M%S')
    FLAKES=0
    local -A again
    for mode in $MODES; do
        local clips=(${(u)${(f)"$(awk -F'\t' -v m=$mode '$1 == m && $3 == "changed" { print $2 }' "$WORK/changes.tsv" | sed 's/_[0-9]*_mid\.png$//')"}})
        (( ${#clips} )) || continue
        local dirs=(); for name in $clips; do dirs+=("$WORK/in/$name"); done
        say "replaying ${#clips} clip(s) in $mode once more to tell a flake from a change"
        replay $mode "$WORK/again/$mode" --mid-only $dirs
        while read -r h f; do again[$mode/$f]=$h; done < <(cd "$WORK/again/$mode" && shasum -a 256 *_mid.png)
    done
    while IFS=$'\t' read -r mode pic st; do
        base=$(awk -F'\t' -v m=$mode -v p=$pic '$1 == m && $2 == p { print $3 }' "$BASE/hashes.tsv")
        if [[ $st == changed && -n "$base" && ${again[$mode/$pic]:-} == "$base" ]]; then
            mkdir -p "$dir/$mode"; cp "$WORK/mids/$mode/$pic" "$dir/$mode/"
            say "flake: $mode $pic differed once and matched the baseline on the second run (first-run copy: $dir/$mode/$pic)"
            (( FLAKES += 1 ))
        else
            kept+=("$mode"$'\t'"$pic"$'\t'"$st")
        fi
    done < "$WORK/changes.tsv"
    if (( ${#kept} )); then print -l -- $kept > "$WORK/changes.tsv"; else : > "$WORK/changes.tsv"; fi
}

check() {
    [[ -f "$BASE/hashes.tsv" ]] || fail "no baseline in $BASE; run tools/golden.sh baseline"
    replay_all
    if [[ -n "${GOLDEN_FAKE_FLAKE:-}" ]]; then   # self-test of the flake path: one first-run hash pretends to differ
        awk -F'\t' -v m="${GOLDEN_FAKE_FLAKE%%/*}" -v p="${GOLDEN_FAKE_FLAKE#*/}" 'BEGIN { OFS = FS } $1 == m && $2 == p { $3 = "fake" } { print }' "$WORK/hashes.tsv" > "$WORK/h.tmp" && mv "$WORK/h.tmp" "$WORK/hashes.tsv"
    fi
    awk -F'\t' 'NR == FNR { old[$1 FS $2] = $3; next }
        { k = $1 FS $2; if (!(k in old)) print k FS "added"; else if (old[k] != $3) print k FS "changed"; delete old[k] }
        END { for (k in old) print k FS "removed" }' "$BASE/hashes.tsv" "$WORK/hashes.tsv" | sort > "$WORK/changes.tsv"
    local total; total=$(wc -l < "$WORK/hashes.tsv" | tr -d ' ')
    if grep -q $'\tchanged$' "$WORK/changes.tsv"; then confirm_changes; fi
    if [[ ! -s "$WORK/changes.tsv" ]]; then
        rm -rf "$WORK" "$PENDING"
        if (( ${FLAKES:-0} )); then say "PASS: all $total pictures match the baseline, $FLAKES of them only on a second run (${SECONDS%.*} s)"
        else say "PASS: all $total pictures identical to the baseline (${SECONDS%.*} s)"; fi
        return 0
    fi
    say "$(wc -l < "$WORK/changes.tsv" | tr -d ' ') pictures differ ($total made now, $(wc -l < "$BASE/hashes.tsv" | tr -d ' ') in the baseline); computing ground truth for the changed clips"
    : > "$WORK/gt.tsv"
    local mode pic st k
    for mode in $MODES; do
        local clips=(${(u)${(f)"$(awk -F'\t' -v m=$mode '$1 == m && $3 != "removed" { print $2 }' "$WORK/changes.tsv" | sed 's/_[0-9]*_mid\.png$//')"}})
        if (( ${#clips} )); then ground_truth $mode $clips; fi
    done
    while IFS=$'\t' read -r mode pic st; do
        [[ $st == added ]] && continue
        if [[ -f "$BASE/mids/$mode/$pic" ]]; then mkdir -p "$WORK/old/$mode"; cp "$BASE/mids/$mode/$pic" "$WORK/old/$mode/"; fi
    done < "$WORK/changes.tsv"
    write_report
    awk -F'\t' 'NR == FNR { seen[$1 FS $2] = 1; print; next } !(($1 FS $2) in seen)' "$WORK/gt.tsv" "$BASE/gt.tsv" > "$WORK/gt.merged"
    mv "$WORK/gt.merged" "$WORK/gt.tsv"
    rm -rf "$PENDING"; mv "$WORK" "$PENDING"
    awk -F'\t' '{ n[$1 " " $3]++ } END { for (k in n) print "  " k ": " n[k] }' "$PENDING/changes.tsv" | sort
    say "FAIL: pictures changed (${SECONDS%.*} s). Look at them in"
    print "  $PENDING/report.html"
    say "then run tools/golden.sh accept if they are as good or better"
    return 1
}

accept() {
    [[ -f "$PENDING/hashes.tsv" ]] || fail "nothing to accept; run tools/golden.sh check first"
    [[ "$(shasum -a 256 "$APP" | cut -d' ' -f1)" == "$(cat "$PENDING/app.sha256")" ]] ||
        fail "Macap.app changed since the check; run tools/golden.sh check again and look at the new page"
    rm -rf "$BASE"; mkdir -p "$BASE"
    mv "$PENDING/mids" "$PENDING/hashes.tsv" "$PENDING/gt.tsv" "$PENDING/clips.txt" "$PENDING/app.sha256" "$BASE/"
    rm -rf "$PENDING"
    say "accepted: $(wc -l < "$BASE/hashes.tsv" | tr -d ' ') pictures are the new baseline"
}

case ${1:-} in
    baseline) baseline ;;
    check) check ;;
    accept) accept ;;
    *) print -u2 "usage: tools/golden.sh baseline|check|accept"; exit 2 ;;
esac
