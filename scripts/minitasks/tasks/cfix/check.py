#!/usr/bin/env python3
"""Hidden checks for the C debugging task:  python3 check.py <work dir> [--json out.json]"""
import glob, hashlib, os, re, shutil, subprocess, sys, tempfile
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
from checklib import Checks, eq

work = os.path.abspath(sys.argv[1]); here = os.path.dirname(os.path.abspath(__file__))
c = Checks("cfix")
CFLAGS = ["-std=c11", "-Wall", "-Wextra", "-fsanitize=address,undefined", "-g", "-Iinclude"]
ENV = dict(os.environ, ASAN_OPTIONS="detect_leaks=0:abort_on_error=1")
hidden_src = os.path.join(here, "hidden", "test_hidden.c")
cases = re.findall(r"^TEST\((\w+)\)", open(hidden_src).read(), re.M)

tmp = tempfile.mkdtemp(prefix="cfix_")
state = {"built": False, "log": "", "warn": ""}
def sha(p): return hashlib.sha256(open(p, "rb").read()).hexdigest()

def build():
    dst = os.path.join(tmp, "w")
    shutil.copytree(work, dst, ignore=shutil.ignore_patterns("build", ".git"))
    shutil.copy(hidden_src, os.path.join(dst, "test_hidden.c"))
    srcs = sorted(glob.glob(os.path.join(dst, "src", "*.c")))
    p = subprocess.run(["clang", *CFLAGS, *srcs, "test_hidden.c", "-o", "hidden_bin"], cwd=dst, capture_output=True, text=True, timeout=120)
    state["log"] = p.stdout + p.stderr; state["dir"] = dst
    state["built"] = p.returncode == 0 and os.path.exists(os.path.join(dst, "hidden_bin"))
    state["warn"] = "warning:" in state["log"]
    if p.returncode != 0: raise AssertionError("compile failed: " + state["log"][:300].replace("\n", " | "))
    return True

def no_warnings():
    if not state["built"]: raise AssertionError("did not compile")
    if state["warn"]: raise AssertionError("warnings: " + state["log"][:300].replace("\n", " | "))
    return True

def run_case(name):
    if not state["built"]: raise AssertionError("did not compile")
    try:
        p = subprocess.run([os.path.join(state["dir"], "hidden_bin"), name], cwd=state["dir"], env=ENV, capture_output=True, text=True, timeout=10)
    except subprocess.TimeoutExpired:
        raise AssertionError("timeout (10 s)")
    if p.returncode != 0:
        why = (p.stderr.strip().splitlines() or [""])[0 if p.returncode > 0 else -1][:140]
        raise AssertionError(f"exit {p.returncode}: {why}")
    return True

def unchanged():
    files = ["tests/test_basic.c", "README.md"] + sorted(os.path.relpath(f, os.path.join(here, "seed")) for f in glob.glob(os.path.join(here, "seed", "include", "*.h")))
    for f in files:
        if sha(os.path.join(work, f)) != sha(os.path.join(here, "seed", f)): raise AssertionError(f"{f} was modified")
    got = sorted(os.path.basename(f) for f in glob.glob(os.path.join(work, "include", "*.h")))
    return eq(got, sorted(os.path.basename(f) for f in files if f.endswith(".h")))

def make_test():
    dst = os.path.join(tmp, "m")
    shutil.copytree(work, dst, ignore=shutil.ignore_patterns("build", ".git"))
    p = subprocess.run(["make", "test"], cwd=dst, env=ENV, capture_output=True, text=True, timeout=180)
    if p.returncode != 0: raise AssertionError("make test failed: " + " ".join(l for l in p.stdout.splitlines() if l.startswith("FAIL"))[:200])
    return True

try:
    c.check("compiles", build, 150)
    c.check("compiles without warnings", no_warnings)
    for name in cases:
        c.check(name, lambda name=name: run_case(name), 20)
    c.check("tests, README and headers not modified", unchanged)
    c.check("make test passes", make_test, 200)
finally:
    shutil.rmtree(tmp, ignore_errors=True)
c.finish()
