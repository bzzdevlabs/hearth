#!/bin/zsh
# Evaluate several models one after another, keeping disk use low:
# pull (if missing) -> benchmark -> real task -> delete when it scores under KEEP checks.
#   scripts/realtask/queue.sh <keep threshold> <model> [model...]
cd "$(dirname "$0")/../.."
KEEP=$1; shift
serve() {
  if ! curl -s -m 2 localhost:11434/api/version >/dev/null; then
    OLLAMA_FLASH_ATTENTION=1 OLLAMA_KV_CACHE_TYPE=q8_0 OLLAMA_MAX_LOADED_MODELS=2 ollama serve >/dev/null 2>&1 &
    SRV=$!
    until curl -s -m 2 localhost:11434/api/version >/dev/null; do sleep 0.5; done
  fi
}
unserve() { [ -n "$SRV" ] && kill $SRV 2>/dev/null && sleep 3; SRV=""; }
for MODEL in "$@"; do
  NAME=$(echo $MODEL | tr ':/' '__')
  echo "=== $MODEL $(date +%H:%M)"
  serve
  if ! ollama list | grep -q "^$MODEL "; then
    ollama pull "$MODEL" >/dev/null 2>&1 || { echo "pull failed: $MODEL"; unserve; continue; }
  fi
  unserve
  scripts/realtask/evaluate.sh "$MODEL" low 1800 | tail -4
  PASSED=$(python3 -c "import json;print(json.load(open('scripts/realtask-results/$NAME/check.json'))['passed'])" 2>/dev/null || echo 0)
  echo "$MODEL: $PASSED checks"
  if [ "$PASSED" -lt "$KEEP" ]; then serve; ollama rm "$MODEL"; unserve; fi
done
echo "=== queue done $(date +%H:%M)"
