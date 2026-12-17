#!/usr/bin/env python3
"""Hidden checks for the calc task:  python3 check.py <work dir> [--json out.json]"""
import math, os, re, sys
here = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(here, "..", ".."))
from checklib import Checks
work = os.path.abspath(sys.argv[1]); sys.path.insert(0, work); sys.dont_write_bytecode = True
c = Checks("calc")

def mod():
    import calc; return calc

def val(expr, expected, variables=None):
    def run():
        got = mod().evaluate(expr, variables)
        if type(got) is not type(expected): raise AssertionError(f"got {got!r} ({type(got).__name__}), expected {expected!r} ({type(expected).__name__})")
        if isinstance(expected, float) and not isinstance(expected, bool):
            if not math.isclose(got, expected, rel_tol=1e-9, abs_tol=1e-12): raise AssertionError(f"got {got!r}, expected {expected!r}")
        elif got != expected: raise AssertionError(f"got {got!r}, expected {expected!r}")
    c.check(f"{expr}" + (f"  with {variables}" if variables else ""), run, 5)

def err(expr, name, variables=None):
    def run():
        m = mod(); cls = getattr(m, name)
        if not issubclass(cls, m.CalcError): raise AssertionError(f"{name} does not derive from CalcError")
        try: got = m.evaluate(expr, variables)
        except cls: return True
        except Exception as e: raise AssertionError(f"raised {type(e).__name__} instead of {name}")
        raise AssertionError(f"returned {got!r} instead of raising {name}")
    c.check(f"{expr!r} raises {name}", run, 5)

def clean():
    src = open(os.path.join(work, "calc.py")).read()
    bad = re.findall(r"\b(?:eval|exec|compile)\s*\(|\bimport\s+ast\b|\bfrom\s+ast\b|__import__", src)
    bad = [b for b in bad if not b.startswith("compile") or "re.compile" not in src or re.search(r"(?<!re\.)(?<!\w)compile\s*\(", src)]
    if bad: raise AssertionError(f"forbidden construct: {bad[0]}")
c.check("no eval / exec / compile / ast", clean)

val("1 + 2 * 3", 7); val("(1 + 2) * 3", 9); val("10 - 4 - 3", 3); val("2 * 3 % 4", 2); val("7 / 2", 3.5); val("8 / 2", 4.0)
val("7 // 2", 3); val("-7 // 2", -4); val("-7 % 3", 2); val("7.5 // 2", 3.0); val("2 ** 10", 1024); val("2 ** 3 ** 2", 512)
val("-2 ** 2", -4); val("2 ** -1", 0.5); val("(-2) ** 2", 4); val("2 ** -2 ** 2", 0.0625); val("--3", 3); val("-+-2", 2); val("3 - -2", 5)
val("12345678901234567890 * 98765432109876543210", 12345678901234567890 * 98765432109876543210)
val(".5 + 2.", 2.5); val("1e3", 1000.0); val("2.5E-3 * 2", 0.005); val("  1+1  ", 2)
val("1 < 2 < 3", True); val("3 > 2 > 2", False); val("1 < 2 == 2", True); val("1 == 1.0", True); val("2 != 2", False)
val("1 + 1 == 2 and 3 >= 3", True); val("not 1 == 2", True); val("not true and false", False); val("not (true and false)", True)
val("not not 5", True); val("0 or 0.0", False); val("2 and 3", True); val("false or 7", True)
val("false and 1 / 0", False); val("true or undefined_name", True); val("x > 2 and y", False, {"x": 5, "y": 0})
val("x * y + z", 17, {"x": 3, "y": 5, "z": 2}); val("_a1 + A", 3, {"_a1": 1, "A": 2}); val("2 * pi", 2 * math.pi); val("e", math.e); val("pi", 3, {"pi": 3})
val("min(3, 1, 2)", 1); val("max(1, 2.5, x)", 2.5, {"x": 2}); val("min(4)", 4); val("abs(-3.5)", 3.5); val("round(2.5)", 2); val("round(3.14159, 2)", 3.14)
val("sqrt(16)", 4.0); val("if(x == 0, 0, 1 / x)", 0, {"x": 0}); val("if(x, 1 / x, undefined_name)", 0.25, {"x": 4}); val("if(1 < 2, max(1, 2), 0) * 10", 20)
val("max(min(1, 2), abs(-3)) ** 2", 9); val("true", True); val("true + true", 2); val("-x ** 2", -9, {"x": 3})
for e in ["", "   ", "1 +", "* 2", "(1 + 2", "1 + 2)", "1 2", "2 $ 3", "min(1,", "1 = 2", "3 +* 4", "x y", "()"]: err(e, "CalcSyntaxError", {"x": 1, "y": 2})
err("nope", "CalcNameError"); err("1 + nope * 2", "CalcNameError"); err("nope(1)", "CalcNameError"); err("sin(1)", "CalcNameError")
err("min()", "CalcArgumentError"); err("abs(1, 2)", "CalcArgumentError"); err("if(1, 2)", "CalcArgumentError"); err("round(1, 2, 3)", "CalcArgumentError"); err("sqrt()", "CalcArgumentError")
err("1 / 0", "CalcMathError"); err("5 % 0", "CalcMathError"); err("1 // (2 - 2)", "CalcMathError"); err("sqrt(-1)", "CalcMathError"); err("(-8) ** 0.5", "CalcMathError"); err("1 / 0.0", "CalcMathError")
err("__import__('os')", "CalcError"); err("x.y", "CalcError", {"x": 1}); err("[1, 2]", "CalcError"); err("lambda: 1", "CalcError")
c.finish()
