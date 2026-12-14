#!/usr/bin/env python3
"""Summarise scripts/realtask-results/*: task score, agent behaviour and memory impact per model."""
import csv, glob, json, os, statistics, sys

root = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "realtask-results")
rows = []
for d in sorted(glob.glob(os.path.join(root, "*"))):
    try:
        rep = json.load(open(os.path.join(d, "report.json")))
    except Exception:
        continue
    s = rep["sessions"][0]
    try: chk = json.load(open(os.path.join(d, "check.json")))
    except Exception: chk = {"passed": 0, "total": 41, "results": []}
    mem = list(csv.DictReader(open(os.path.join(d, "mem.csv")))) if os.path.exists(os.path.join(d, "mem.csv")) else []
    loaded = [m for m in mem if m["loaded"]]
    remote = not loaded
    if remote:
        # Model served outside Ollama (OpenAI-compatible server): Ollama lists nothing, so take the
        # samples where the model server holds more than 1 GB.
        loaded = [m for m in mem if float(m["ollama_rss_mb"] or 0) > 1024]
    def col(rows_, k): return [float(r[k]) for r in rows_ if r[k] not in ("", None)]
    base_probe = col(mem[:1], "probe_ms")
    row = {
        "model": s["model"], "effort": s["effort"],
        "checks": f'{chk["passed"]}/{max(chk["total"], 41)}',
        "failed_checks": [r["check"] for r in chk["results"] if not r["pass"]],
        "minutes": round(rep["wallSeconds"] / 60, 1), "timed_out": rep.get("timedOut", False),
        "turns": s["modelTurns"], "tool_calls": s["toolCalls"], "tool_errors": s["toolCallsFailed"],
        "out_tokens": s["outputTokens"], "tok_s": round(s["tokensPerSecond"], 1),
        "gen_min": round(s["evalSeconds"] / 60, 1), "prompt_min": round((s["modelSeconds"] - s["evalSeconds"]) / 60, 1),
        "tools_min": round(s["toolSeconds"] / 60, 1),
        "ctx_peak": s["promptTokensMax"], "compacted": bool(s["compactedSummary"]) or s["prunedToolResults"] > 0,
        "tasks": f'{s["tasksDone"]}/{s["tasksTotal"]}', "subagents": len(s["subagents"]),
        "loaded_gb": round(statistics.median(float(m["ollama_rss_mb"]) for m in loaded) / 1024, 1) if remote and loaded
                     else round(sum(m["bytes"] for m in rep.get("loadedBeforeUnload", [])) / 1e9, 1),
        "free_pct_min": min(col(loaded, "free_pct"), default=None),
        "free_pct_median": statistics.median(col(loaded, "free_pct")) if loaded else None,
        "pressure_warn_pct": round(100 * sum(1 for r in loaded if r["pressure"] not in ("1", "0")) / len(loaded)) if loaded else None,
        "swap_growth_gb": round((max(col(mem, "swap_used_mb")) - col(mem[:1], "swap_used_mb")[0]) / 1024, 1) if mem else None,
        "swapouts_gb": round((col(mem[-1:], "swapouts")[0] - col(mem[:1], "swapouts")[0]) * 16384 / 1e9, 1) if mem else None,
        "probe_ms_idle": base_probe[0] if base_probe else None,
        "probe_ms_median": statistics.median(col(loaded, "probe_ms")) if loaded else None,
        "probe_ms_max": max(col(loaded, "probe_ms"), default=None),
        "error": s["error"],
    }
    rows.append(row)

if "--json" in sys.argv:
    print(json.dumps(rows, indent=1))
else:
    for r in rows:
        print(f'\n== {r["model"]} (effort {r["effort"]})')
        for k, v in r.items():
            if k not in ("model", "effort"): print(f"  {k:18} {v}")
