#!/bin/zsh
# Full evaluation of one installed model: tool-calling benchmark, then the real-life task through Hearth.
#   scripts/realtask/evaluate.sh <model tag> [effort=low] [time limit s=1800]
cd "$(dirname "$0")/../.."
MODEL=$1; EFFORT=${2:-low}; LIMIT=${3:-1800}
NAME=$(echo $MODEL | tr ':/' '__')
STARTED=""
if ! curl -s -m 2 localhost:11434/api/version >/dev/null; then
  OLLAMA_FLASH_ATTENTION=1 OLLAMA_KV_CACHE_TYPE=q8_0 OLLAMA_MAX_LOADED_MODELS=2 ollama serve >/dev/null 2>&1 &
  STARTED=$!
  until curl -s -m 2 localhost:11434/api/version >/dev/null; do sleep 0.5; done
fi
python3 scripts/bench.py "$MODEL" --ctx 32768 --think "$EFFORT" --out "scripts/bench-results/$NAME-ctx32k-seed42.json" > "scripts/bench-results/$NAME.log" 2>&1
tail -25 "scripts/bench-results/$NAME.log"
[ -n "$STARTED" ] && kill $STARTED && sleep 3
scripts/realtask/run.sh "$MODEL" "$EFFORT" "$LIMIT" 80
