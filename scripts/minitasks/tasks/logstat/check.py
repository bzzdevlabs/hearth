#!/usr/bin/env python3
"""Hidden checks for the logstat task:  python3 check.py <work dir> [--json out.json]"""
import datetime as dt, json, os, subprocess, sys, tempfile
here = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(here, "..", "..")); sys.path.insert(0, here); sys.path.insert(0, os.path.join(here, "reference"))
from checklib import Checks, eq
import gen, logstat as ref

work = os.path.abspath(sys.argv[1]); tool = os.path.join(work, "logstat.py")
tmp = tempfile.mkdtemp(); c = Checks("logstat"); KEYS = ["requests", "unique_ips", "bytes", "status_classes", "top_paths", "methods", "per_hour", "response_time", "error_rate", "malformed"]

def run(text, *opts):
    p = os.path.join(tmp, "in.log"); open(p, "w").write(text)
    r = subprocess.run([sys.executable, tool, p, *opts], capture_output=True, text=True, timeout=60, cwd=work)
    if r.returncode != 0: raise AssertionError(f"exit {r.returncode}: {r.stderr.strip()[-150:]}")
    return json.loads(r.stdout)

def expected(text, since=None, until=None, status=None):
    return json.loads(json.dumps(ref.analyse(text.splitlines(), ref.iso(since) if since else None, ref.iso(until) if until else None, status)))

def same(a, b):
    if isinstance(b, float) and isinstance(a, (int, float)) and not isinstance(a, bool): return abs(a - b) < 1e-9
    if isinstance(b, dict) and isinstance(a, dict): return a.keys() == b.keys() and all(same(a[k], b[k]) for k in b)
    if isinstance(b, list) and isinstance(a, (list, tuple)): return len(a) == len(b) and all(same(x, y) for x, y in zip(a, b))
    return type(a) == type(b) and a == b if not isinstance(b, bool) else a is b

def keycheck(label, text, keys, *opts, **kw):
    cache = {}
    def got():
        if "v" not in cache:
            try: cache["v"] = run(text, *opts)
            except Exception as e: cache["v"] = e
        if isinstance(cache["v"], Exception): raise cache["v"]
        return cache["v"]
    exp = expected(text, **kw)
    for k in keys:
        def one(k=k):
            g = got()
            if k not in g: raise AssertionError("key missing")
            if not same(g[k], exp[k]): raise AssertionError(f"got {json.dumps(g[k])[:90]}, expected {json.dumps(exp[k])[:90]}")
        c.check(f"{label}: {k}", one, 90)

c.check("logstat.py exists", lambda: os.path.isfile(tool))
tiny = open(os.path.join(here, "seed/tiny.log")).read()
c.check("worked example reproduced exactly", lambda: eq(run(tiny), json.load(open(os.path.join(here, "seed/tiny.expected.json")))), 90)
A = gen.make(501, 300)
B = gen.make(777, 260, malformed=9, zones=("+0000", "+0200", "-0500", "+0530"), blanks=5)
C = gen.make(42, 400, malformed=3, zones=("+0100", "-0800"), day=31 - 1)
keycheck("plain log", A, KEYS)
keycheck("zones + malformed", B, KEYS)
keycheck("since/until", B, ["requests", "per_hour", "top_paths", "response_time", "malformed"], "--since", "2026-03-10T11:00:00Z", "--until", "2026-03-10T14:00:00Z", since="2026-03-10T11:00:00Z", until="2026-03-10T14:00:00Z")
keycheck("status 4xx", B, ["requests", "status_classes", "top_paths", "error_rate", "bytes"], "--status", "4xx", status="4xx")
keycheck("status 5xx + since", C, ["requests", "error_rate", "response_time", "unique_ips", "methods"], "--status", "5xx", "--since", "2026-03-30T12:00:00Z", status="5xx", since="2026-03-30T12:00:00Z")
keycheck("filter keeps nothing", A, ["requests", "response_time", "error_rate", "top_paths", "status_classes", "per_hour"], "--since", "2027-01-01T00:00:00Z", since="2027-01-01T00:00:00Z")
keycheck("empty file", "", ["requests", "response_time", "malformed", "unique_ips"])
tie = "".join(f'192.0.2.{i} - - [10/Mar/2026:23:59:5{i} -0100] "GET /{p} HTTP/1.1" 200 10 "-" "x y" 0.00{i}\n' for i, p in enumerate(["zeta", "alpha", "mid?x=1", "beta", "alpha?y=2", "zeta"]))
keycheck("ties and day rollover", tie, ["top_paths", "per_hour", "response_time"])
c.finish()
