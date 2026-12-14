#!/bin/zsh
# Run the common real-life task (prompt.md) with one model through Hearth itself, watch memory, then check the result.
#   scripts/realtask/run.sh <model tag> [effort=low] [time limit s=2400] [max steps=80]
# Results land in scripts/realtask-results/<model>/ : work/ (what the agent built), report.json, mem.csv, check.json
cd "$(dirname "$0")/../.."
MODEL=$1; EFFORT=${2:-low}; LIMIT=${3:-2400}; STEPS=${4:-80}
# A model on an OpenAI-compatible server: OPENAI_URL=http://127.0.0.1:8000 run.sh openai://<model id>
EXTRA=()
[ -n "$OPENAI_URL" ] && EXTRA=(--openai-url "$OPENAI_URL")
[ -n "$MODEL" ] || { echo "usage: run.sh <model> [effort] [seconds] [steps]"; exit 1; }
if pgrep -f "Hearth.app/Contents/MacOS/Hearth" >/dev/null; then echo "Quit Hearth first (one instance at a time)."; exit 1; fi
OUT="$PWD/scripts/realtask-results/$(echo $MODEL | tr ':/' '__')"
rm -rf "$OUT"; mkdir -p "$OUT/work"
python3 scripts/memwatch.py "$OUT/mem.csv" 5 >/dev/null 2>&1 &
build/Hearth.app/Contents/MacOS/Hearth --prompt "$(cat scripts/realtask/prompt.md)" --model "$MODEL" --mode auto --effort "$EFFORT" \
  "${EXTRA[@]}" --workdir "$OUT/work" --show tasks --max-steps "$STEPS" --time-limit "$LIMIT" \
  --snapshot "$OUT/snap" --snapshot-every 20 --report "$OUT/report.json" --unload-when-done --quit-when-done >"$OUT/app.log" 2>&1
sleep 6; touch "$OUT/mem.csv.stop"
# The agent may have left its server running.
pkill -f "$OUT/work" 2>/dev/null; lsof -nP -iTCP -sTCP:LISTEN 2>/dev/null | grep -i python | head -3
python3 scripts/realtask/check.py "$OUT/work" --json "$OUT/check.json" > "$OUT/check.txt" 2>&1
tail -1 "$OUT/check.txt"
