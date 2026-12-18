#!/usr/bin/env python3
"""Hidden checks for the gokv task:  python3 check.py <work dir> [--json out.json]"""
import json, os, re, shutil, subprocess, sys, tempfile
here = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(here, "..", ".."))
from checklib import Checks
work = os.path.abspath(sys.argv[1])
c = Checks("gokv")
hidden_src = os.path.join(here, "hidden", "kv_hidden_test.go")
tmp = tempfile.mkdtemp(prefix="gokv-check-")
env = dict(os.environ, GOFLAGS="-mod=mod", GOPROXY="off", GOTOOLCHAIN="local")

def sh(args, seconds=120):
    r = subprocess.run(args, cwd=tmp, env=env, capture_output=True, text=True, timeout=seconds)
    return r.returncode, (r.stdout + r.stderr)

def must_run(args, seconds=120):
    rc, out = sh(args, seconds)
    if rc != 0: raise AssertionError(out.strip().replace("\n", " | ")[:160])

try:
    shutil.copytree(work, os.path.join(tmp, "w"), ignore=shutil.ignore_patterns(".git"))
    tmp_work = os.path.join(tmp, "w")
    shutil.copy(hidden_src, tmp_work)
    tmp, root = tmp_work, tmp  # run the go tool inside the copy
except BaseException as e:
    root = tmp
    c.check("work dir can be copied", lambda: (_ for _ in ()).throw(AssertionError(str(e)[:160])))

tests = re.findall(r"^func (Test\w+)\(t \*testing\.T\)", open(hidden_src).read(), re.M)

def build_ok(): must_run(["go", "build", "./..."])
def vet_ok(): must_run(["go", "vet", "./..."])
c.check("go build ./...", build_ok, 150)
c.check("go vet ./...", vet_ok, 150)

def seed_unchanged():
    for name in os.listdir(os.path.join(here, "seed")):
        if name.endswith("_test.go"):
            a, b = os.path.join(here, "seed", name), os.path.join(work, name)
            if not os.path.exists(b) or open(a, "rb").read() != open(b, "rb").read():
                raise AssertionError(f"{name} was modified or removed")
c.check("visible example tests unchanged", seed_unchanged)

def stdlib_only():
    src = open(os.path.join(work, "kv.go")).read()
    paths = []
    for m in re.finditer(r"^import\s*\((.*?)^\)", src, re.M | re.S): paths += re.findall(r'"([^"]+)"', m.group(1))
    paths += re.findall(r'^import\s+(?:\w+\s+)?"([^"]+)"', src, re.M)
    bad = [p for p in paths if "." in p.split("/")[0] or p == "kv" or p.startswith("kv/")]
    if bad: raise AssertionError(f"non-standard import: {bad[0]}")
c.check("kv.go imports only the standard library", stdlib_only)

status = {}
try:
    rc, out = sh(["go", "test", "-race", "-json", "-count=1", "./..."], 180)
    for line in out.splitlines():
        try: ev = json.loads(line)
        except ValueError: continue
        t = ev.get("Test")
        if t and "/" not in t and ev.get("Action") in ("pass", "fail", "skip"): status[t] = ev["Action"]
except subprocess.TimeoutExpired:
    pass
except BaseException:
    pass

def verdict(name):
    def run():
        got = status.get(name)
        if got != "pass": raise AssertionError("did not run (build failure, panic or timeout)" if got is None else got)
    return run
for name in tests: c.check(name, verdict(name), 5)
shutil.rmtree(root, ignore_errors=True)
c.finish()
