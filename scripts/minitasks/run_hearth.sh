#!/bin/zsh
# Run one mini task with a local model through Hearth, then run its hidden checks.
#   run_hearth.sh <runs root> <label> <task> <model> [effort=low] [time limit s=1200] [data dir]
# Needs build/Hearth.app and no other Hearth running. Results: <runs root>/<label>/<task>/{work,report.json,check.json}
HERE="$(cd "$(dirname "$0")" && pwd)"; REPO="$HERE/../.."
ROOT=$1; LABEL=$2; TASK=$3; MODEL=$4; EFFORT=${5:-low}; LIMIT=${6:-1200}; DATA=$7
if pgrep -f "Hearth.app/Contents/MacOS/Hearth" >/dev/null; then echo "Quit Hearth first (one instance at a time)."; exit 1; fi
W=$("$HERE/prepare.sh" "$ROOT" "$LABEL" "$TASK") || exit 1
OUT="$ROOT/$LABEL/$TASK"
EXTRA=(); [ -n "$DATA" ] && EXTRA=(--data-dir "$DATA")
START=$(date +%s)
"$REPO/build/Hearth.app/Contents/MacOS/Hearth" --prompt "$(cat "$HERE/tasks/$TASK/prompt.md")" --model "$MODEL" --mode auto --effort "$EFFORT" \
  "${EXTRA[@]}" --workdir "$W" --max-steps 80 --time-limit "$LIMIT" --report "$OUT/report.json" --quit-when-done >"$OUT/app.log" 2>&1
echo $(( $(date +%s) - START )) > "$OUT/wall_seconds"
python3 "$HERE/tasks/$TASK/check.py" "$W" --json "$OUT/check.json" > "$OUT/check.txt" 2>&1
echo "$LABEL $TASK: $(tail -1 "$OUT/check.txt") in $(cat "$OUT/wall_seconds") s"
