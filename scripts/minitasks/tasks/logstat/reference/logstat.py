#!/usr/bin/env python3
"""Reference solution for the logstat task."""
import argparse, datetime as dt, json, math, re, sys

LINE = re.compile(r'^(\S+) \S+ \S+ \[([^\]]+)\] "([A-Z]+) (\S+) HTTP/[\d.]+" (\d{3}) (\d+|-) "[^"]*" "[^"]*" (\d+\.\d+)$')


def parse(line):
    m = LINE.match(line)
    if not m: return None
    ip, ts, method, target, status, size, rt = m.groups()
    try: when = dt.datetime.strptime(ts, "%d/%b/%Y:%H:%M:%S %z").astimezone(dt.timezone.utc)
    except ValueError: return None
    status = int(status)
    if not 100 <= status <= 599: return None
    return {"ip": ip, "when": when, "method": method, "path": target.split("?", 1)[0], "status": status,
            "bytes": 0 if size == "-" else int(size), "rt": float(rt)}


def iso(text):
    return dt.datetime.strptime(text, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=dt.timezone.utc)


def analyse(lines, since=None, until=None, status=None):
    rows, malformed = [], 0
    for line in lines:
        line = line.rstrip("\n")
        if not line.strip(): continue
        r = parse(line)
        if r is None: malformed += 1; continue
        if since and r["when"] < since: continue
        if until and r["when"] >= until: continue
        if status and f'{r["status"] // 100}xx' != status: continue
        rows.append(r)
    classes = {f"{i}xx": 0 for i in range(1, 6)}
    paths, methods, hours = {}, {}, {}
    for r in rows:
        classes[f'{r["status"] // 100}xx'] += 1
        paths[r["path"]] = paths.get(r["path"], 0) + 1
        methods[r["method"]] = methods.get(r["method"], 0) + 1
        h = r["when"].strftime("%Y-%m-%dT%H"); hours[h] = hours.get(h, 0) + 1
    rts = sorted(r["rt"] for r in rows)
    def pct(p): return round(rts[math.ceil(p / 100 * len(rts)) - 1], 3)
    return {"requests": len(rows), "unique_ips": len({r["ip"] for r in rows}), "bytes": sum(r["bytes"] for r in rows),
            "status_classes": classes,
            "top_paths": [[p, n] for p, n in sorted(paths.items(), key=lambda kv: (-kv[1], kv[0]))[:3]],
            "methods": methods, "per_hour": hours,
            "response_time": {"p50": pct(50), "p95": pct(95), "max": round(rts[-1], 3)} if rts else None,
            "error_rate": round(classes["5xx"] / len(rows), 4) if rows else 0.0, "malformed": malformed}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("logfile"); ap.add_argument("--since"); ap.add_argument("--until"); ap.add_argument("--status")
    a = ap.parse_args()
    with open(a.logfile, encoding="utf-8", errors="replace") as f:
        out = analyse(f, iso(a.since) if a.since else None, iso(a.until) if a.until else None, a.status)
    json.dump(out, sys.stdout, indent=2); print()


if __name__ == "__main__":
    main()
