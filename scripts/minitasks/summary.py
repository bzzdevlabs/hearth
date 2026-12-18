#!/usr/bin/env python3
"""Table of the mini-task runs under a runs root:  summary.py <runs root> [label ...]

One row per label and task: hidden checks passed, wall time, and for Hearth runs the model's turns, output
tokens, generation / prompt-reading / tool time."""
import glob, json, os, sys

root = sys.argv[1]; labels = sys.argv[2:] or sorted(os.listdir(root))
TASKS = ["bugfix", "logstat", "calc", "orders", "billing", "gokv", "rustconf", "cfix"]
print(f'{"run":26} {"task":8} {"checks":>8} {"time s":>7} {"turns":>5} {"out tok":>7} {"tok/s":>6} {"gen s":>6} {"read s":>6} {"tools s":>7} {"errors":>6}')
for label in labels:
    tot_p = tot_n = tot_t = 0; pct = []
    for task in TASKS:
        d = os.path.join(root, label, task)
        try: chk = json.load(open(os.path.join(d, "check.json")))
        except Exception: continue
        row = {"t": "", "turns": "", "out": "", "tps": "", "gen": "", "read": "", "tools": "", "err": ""}
        try:
            rep = json.load(open(os.path.join(d, "report.json"))); s = rep["sessions"][0]
            row = {"t": round(rep["wallSeconds"]), "turns": s["modelTurns"], "out": s["outputTokens"], "tps": round(s["tokensPerSecond"], 1),
                   "gen": round(s["evalSeconds"]), "read": round(s["modelSeconds"] - s["evalSeconds"]), "tools": round(s["toolSeconds"]),
                   "err": s["toolCallsFailed"]}
            if rep.get("timedOut"): row["err"] = f'{row["err"]} TIMEOUT'
        except Exception:
            try: row["t"] = round(float(open(os.path.join(d, "wall_seconds")).read()))
            except Exception: pass
        tot_p += chk["passed"]; tot_n += chk["total"]; pct.append(chk["passed"] / chk["total"]); tot_t += row["t"] or 0
        print(f'{label:26} {task:8} {str(chk["passed"]) + "/" + str(chk["total"]):>8} {row["t"]:>7} {row["turns"]:>5} {row["out"]:>7} {row["tps"]:>6} {row["gen"]:>6} {row["read"]:>6} {row["tools"]:>7} {str(row["err"]):>6}')
    if pct: print(f'{label:26} {"ALL":8} {str(tot_p) + "/" + str(tot_n):>8} {tot_t:>7}   mean score {100 * sum(pct) / len(pct):.1f}% over {len(pct)} tasks\n')
