#!/usr/bin/env python3
"""Hidden checks for the orders task:  python3 check.py <work dir> [--json out.json]"""
import hashlib, json, os, shutil, subprocess, sys, tempfile
here = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(here, "..", ".."))
from checklib import Checks
work = os.path.abspath(sys.argv[1]); c = Checks("orders")
EXPECTED = {"q1": 196, "q2": 97260.99, "q3": 92484.99, "q4": "2026-02", "q5": "C127", "q6": 17, "q7": 97.46, "q8": "ES", "q9": 14, "q10": 13.5}
FILES = ["orders.csv", "customers.csv", "refunds.csv", "rates.csv"]

def sha(p): return hashlib.sha256(open(p, "rb").read()).hexdigest()
def answers(folder=work): return json.load(open(os.path.join(folder, "answers.json")))
def match(got, exp):
    if isinstance(exp, str): return isinstance(got, str) and got.strip() == exp
    if isinstance(got, bool) or not isinstance(got, (int, float)): return False
    return abs(got - exp) < 0.005 if isinstance(exp, float) else got == exp
def one(k):
    a = answers()
    if k not in a: raise AssertionError("missing")
    if not match(a[k], EXPECTED[k]): raise AssertionError(f"got {a[k]!r}, expected {EXPECTED[k]!r}")
c.check("CSV files not modified", lambda: all(sha(os.path.join(work, f)) == sha(os.path.join(here, "seed", f)) for f in FILES))
c.check("answers.json is a JSON object with q1..q10", lambda: set(EXPECTED) <= set(answers()))
for k in EXPECTED: c.check(f"{k}", lambda k=k: one(k))
def reproduces():
    tmp = tempfile.mkdtemp()
    for f in FILES: shutil.copy(os.path.join(here, "seed", f), tmp)
    shutil.copy(os.path.join(work, "analyze.py"), tmp)
    r = subprocess.run([sys.executable, "analyze.py"], cwd=tmp, capture_output=True, text=True, timeout=60)
    if r.returncode != 0: raise AssertionError(f"exit {r.returncode}: {r.stderr.strip()[-120:]}")
    a, b = answers(tmp), answers()
    if any(a.get(k) != b.get(k) for k in EXPECTED): raise AssertionError("analyze.py gives other answers than answers.json")
c.check("analyze.py rewrites the same answers.json from the original data", reproduces, 90)
c.finish()
