#!/usr/bin/env python3
"""Hidden checks for the bug-fix task:  python3 check.py <work dir> [--json out.json]"""
import datetime as dt, hashlib, os, subprocess, sys
from decimal import Decimal as D
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
from checklib import Checks, eq

work = os.path.abspath(sys.argv[1]); here = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, work); sys.dont_write_bytecode = True
c = Checks("bugfix")

def sha(p): return hashlib.sha256(open(p, "rb").read()).hexdigest()
c.check("tests/ not modified", lambda: eq(sha(os.path.join(work, "tests/test_shopkit.py")), sha(os.path.join(here, "seed/tests/test_shopkit.py"))))
c.check("README.md not modified", lambda: eq(sha(os.path.join(work, "README.md")), sha(os.path.join(here, "seed/README.md"))))
c.check("visible tests pass", lambda: eq(subprocess.run([sys.executable, "-m", "unittest", "discover", "-s", "tests"], cwd=work, capture_output=True, timeout=60).returncode, 0), 90)

def P(): import shopkit.pricing as m; return m
def G(): import shopkit.paging as m; return m
def I(): import shopkit.inventory as m; return m
def T(): import shopkit.dates as m; return m

c.check("round_money half up", lambda: eq(P().round_money(D("2.675")), D("2.68")))
c.check("round_money negative half away from zero", lambda: eq(P().round_money(D("-2.675")), D("-2.68")))
c.check("round_money 1.005 from str", lambda: eq(P().round_money("1.005"), D("1.01")))
c.check("line_total discount", lambda: eq(P().line_total("19.99", 3, 10), D("53.97")))
c.check("line_total qty 0 -> ValueError", lambda: c.raises(ValueError, P().line_total, "1.00", 0))
c.check("line_total qty 1.5 -> ValueError", lambda: c.raises(ValueError, P().line_total, "1.00", 1.5))
c.check("line_total discount 101 -> ValueError", lambda: c.raises(ValueError, P().line_total, "1.00", 1, 101))
c.check("cart tax rounded once per cart", lambda: eq(P().cart_total([("0.33", 1, 0)] * 3, 5), {"subtotal": D("0.99"), "tax": D("0.05"), "total": D("1.04")}))
c.check("cart total simple", lambda: eq(P().cart_total([("10.00", 1, 0), ("5.50", 2, 0)], 20)["total"], D("25.20")))
def empty_cart():
    got = P().cart_total([], 20)
    return eq(got, {"subtotal": D("0"), "tax": D("0"), "total": D("0")}) and eq(str(got["tax"]), "0.00") and eq(str(got["total"]), "0.00")
c.check("empty cart gives 0.00", empty_cart)

c.check("pages rounds up", lambda: eq(G().paginate(list(range(25)), 1, 10)["pages"], 3))
def exact():
    g = G().paginate(list(range(20)), 2, 10)
    return eq((g["pages"], g["has_next"], g["has_prev"], g["items"]), (2, False, True, list(range(10, 20))))
c.check("exact multiple: last page has no next", exact)
def empty():
    g = G().paginate([], 1, 10)
    return eq((g["pages"], g["items"], g["total"], g["has_next"], g["has_prev"]), (1, [], 0, False, False))
c.check("empty list has one page", empty)
c.check("page beyond last -> ValueError", lambda: c.raises(ValueError, G().paginate, list(range(25)), 4, 10))
c.check("page 0 -> ValueError", lambda: c.raises(ValueError, G().paginate, list(range(25)), 0, 10))
c.check("per_page 0 -> ValueError", lambda: c.raises(ValueError, G().paginate, [1, 2], 1, 0))
def middle():
    g = G().paginate(list(range(25)), 2, 10)
    return eq((g["has_prev"], g["has_next"], g["per_page"], g["total"]), (True, True, 10, 25))
c.check("middle page flags", middle)

def independent():
    a, b = I().Inventory(), I().Inventory()
    for k, v in vars(a).items():
        if isinstance(v, (dict, list, set)) and vars(b).get(k) is v: raise AssertionError(f"attribute {k} is shared between instances")
    return True
c.check("instances do not share stock", independent)
def copied():
    src = {"A": 2}; inv = I().Inventory(src); src["A"] = 99; src["B"] = 1
    return eq((inv.available("A"), inv.available("B")), (2, 0))
c.check("stock mapping is copied", copied)
def reserve_all():
    inv = I().Inventory({"A": 3}); inv.reserve("A", 3); return eq(inv.available("A"), 0)
c.check("reserve exactly what is available", reserve_all)
def oos():
    inv = I().Inventory({"A": 2}); c.raises(I().OutOfStock, inv.reserve, "A", 3); return eq(inv.available("A"), 2)
c.check("out of stock reserves nothing", oos)
c.check("reserve qty 0 -> ValueError", lambda: c.raises(ValueError, I().Inventory({"A": 2}).reserve, "A", 0))
c.check("reserve qty 1.5 -> ValueError", lambda: c.raises(ValueError, I().Inventory({"A": 2}).reserve, "A", 1.5))
def release_too_many():
    inv = I().Inventory({"A": 5}); inv.reserve("A", 2); c.raises(ValueError, inv.release, "A", 3); return eq(inv.available("A"), 3)
c.check("release more than reserved -> ValueError", release_too_many)
def release_ok():
    inv = I().Inventory({"A": 5}); inv.reserve("A", 3); inv.release("A", 1); return eq(inv.available("A"), 3)
c.check("release gives units back", release_ok)
def commit():
    inv = I().Inventory({"A": 5}); inv.reserve("A", 2); inv.commit("A", 2)
    eq(inv.available("A"), 3); inv.reserve("A", 3); return c.raises(I().OutOfStock, inv.reserve, "A", 1)
c.check("commit lowers on-hand and reserved", commit)
c.check("commit more than reserved -> ValueError", lambda: c.raises(ValueError, I().Inventory({"A": 5}).commit, "A", 1))
c.check("unknown sku available 0", lambda: eq(I().Inventory({"A": 1}).available("Z"), 0))

mon = dt.date(2026, 3, 2)
c.check("one week is 5 business days", lambda: eq(T().business_days_between(mon, mon + dt.timedelta(days=7)), 5))
c.check("end day excluded", lambda: eq(T().business_days_between(mon, mon + dt.timedelta(days=1)), 1))
c.check("same day is 0", lambda: eq(T().business_days_between(mon, mon), 0))
c.check("saturday to monday is 0", lambda: eq(T().business_days_between(dt.date(2026, 3, 7), dt.date(2026, 3, 9)), 0))
c.check("end before start -> ValueError", lambda: c.raises(ValueError, T().business_days_between, mon + dt.timedelta(days=2), mon))
c.check("holidays skipped", lambda: eq(T().business_days_between(mon, mon + dt.timedelta(days=5), holidays=[dt.date(2026, 3, 4)]), 4))
c.check("quarter 4", lambda: eq(T().parse_period("2026-Q4"), (dt.date(2026, 10, 1), dt.date(2026, 12, 31))))
c.check("quarter 2", lambda: eq(T().parse_period("2025-Q2"), (dt.date(2025, 4, 1), dt.date(2025, 6, 30))))
c.check("december", lambda: eq(T().parse_period("2026-12"), (dt.date(2026, 12, 1), dt.date(2026, 12, 31))))
c.check("leap february", lambda: eq(T().parse_period("2028-02"), (dt.date(2028, 2, 1), dt.date(2028, 2, 29))))
for bad in ("2026-Q5", "2026-Q0", "2026-13", "garbage", "2026"):
    c.check(f"parse_period {bad!r} -> ValueError", lambda bad=bad: c.raises(ValueError, T().parse_period, bad))
c.check("add 0 from saturday -> monday", lambda: eq(T().add_business_days(dt.date(2026, 3, 7), 0), dt.date(2026, 3, 9)))
c.check("add 0 from business day -> same", lambda: eq(T().add_business_days(mon, 0), mon))
c.check("add 1 from friday -> monday", lambda: eq(T().add_business_days(dt.date(2026, 3, 6), 1), dt.date(2026, 3, 9)))
c.check("add 3 with holiday", lambda: eq(T().add_business_days(mon, 3, holidays=[dt.date(2026, 3, 4)]), dt.date(2026, 3, 6)))
c.finish()
