#!/usr/bin/env python3
"""Hidden checks for the rustconf task:  python3 check.py <work dir> [--json out.json]"""
import os, re, shutil, subprocess, sys, tempfile
here = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(here, "..", ".."))
from checklib import Checks
work = os.path.abspath(sys.argv[1])
c = Checks("rustconf")
ENV = dict(os.environ, CARGO_NET_OFFLINE="true", CARGO_TERM_COLOR="never")

tmp = tempfile.mkdtemp(prefix="rustconf_check_")
dst = os.path.join(tmp, "w")
try:
    shutil.copytree(work, dst, ignore=shutil.ignore_patterns("target", ".git"))
except Exception:
    os.makedirs(dst, exist_ok=True)
os.makedirs(os.path.join(dst, "tests"), exist_ok=True)
hidden_src = os.path.join(here, "hidden", "hidden.rs")
shutil.copy(hidden_src, os.path.join(dst, "tests", "hidden.rs"))
expected = re.findall(r"#\[test\]\s*(?:#\[[^\]]*\]\s*)*fn\s+(\w+)", open(hidden_src).read())

def cargo(args, seconds):
    try:
        p = subprocess.run(["cargo", *args], cwd=dst, env=ENV, capture_output=True, text=True, timeout=seconds)
        return p.returncode, p.stdout + "\n" + p.stderr
    except subprocess.TimeoutExpired as e:
        return -1, "timed out"
    except Exception as e:
        return -1, f"{type(e).__name__}: {e}"

def read(path):
    with open(path, encoding="utf-8", errors="replace") as f: return f.read()

def build():
    if not os.path.exists(os.path.join(dst, "Cargo.toml")): raise AssertionError("no Cargo.toml")
    code, out = cargo(["build", "--offline"], 280)
    if code != 0:
        errs = [l for l in out.splitlines() if l.startswith("error")]
        raise AssertionError("cargo build failed: " + (errs[0] if errs else out[-160:]))
c.check("cargo build --offline succeeds", build, 290)
def build_tests():
    code, out = cargo(["build", "--offline", "--tests"], 280)
    if code != 0: raise AssertionError("cargo build --tests failed (visible or hidden tests do not compile): " + " ".join(l for l in out.splitlines() if l.startswith("error"))[:140])
c.check("cargo build --offline --tests succeeds", build_tests, 290)

results = {}
def run_tests():
    code, out = cargo(["test", "--offline", "--test", "hidden", "--", "--test-threads=4"], 300)
    for m in re.finditer(r"^test (\S+) \.\.\. (ok|FAILED|ignored)", out, re.M):
        results[m.group(1)] = m.group(2)
    results["__out__"] = out
try:
    run_tests()
except BaseException as e:
    results["__out__"] = f"{type(e).__name__}: {e}"

tail = results.get("__out__", "")
for name in expected:
    def one(name=name):
        r = results.get(name)
        if r == "ok": return True
        if r is None: raise AssertionError("did not run (compile error, timeout or crash)")
        why = re.search(r"---- %s stdout ----\n(?:.*\n)*?(?:thread .*\n)?((?:.*\n){0,4})" % re.escape(name), tail)
        raise AssertionError("failed: " + " ".join((why.group(1) if why else "").split())[:140])
    c.check(name, one, 5)

def examples_unmodified():
    seed = os.path.join(here, "seed", "tests", "examples.rs")
    if read(seed) != read(os.path.join(work, "tests", "examples.rs")): raise AssertionError("tests/examples.rs was modified")
c.check("tests/examples.rs unmodified", examples_unmodified)

def no_deps():
    t = read(os.path.join(work, "Cargo.toml"))
    m = re.search(r"^\[dependencies\]\s*\n((?:(?!\[).*\n?)*)", t, re.M)
    body = [l for l in (m.group(1).splitlines() if m else []) if l.strip() and not l.strip().startswith("#")]
    other = re.findall(r"^\[(?:dev-|build-|target\.[^\]]*)?dependencies[^\]]*\]\s*\n\s*[^\s\[#]", t, re.M)
    if body or other: raise AssertionError("Cargo.toml has dependencies")
    if re.search(r"^\[(?:dev-|build-)dependencies\.", t, re.M) or re.search(r"^\[dependencies\.", t, re.M): raise AssertionError("Cargo.toml has dependencies")
c.check("Cargo.toml has no dependencies", no_deps)

def no_unsafe():
    src = read(os.path.join(work, "src", "lib.rs"))
    if re.search(r"\bunsafe\b", re.sub(r"//[^\n]*", "", src)): raise AssertionError("src/lib.rs contains unsafe")
c.check("src/lib.rs has no unsafe", no_unsafe)

shutil.rmtree(tmp, ignore_errors=True)
c.finish()
