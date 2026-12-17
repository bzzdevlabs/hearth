#!/usr/bin/env python3
"""Hidden checks for the billing task:  python3 check.py <work dir> [--json out.json]"""
import copy, json, os, random, sys
here = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(here, "..", ".."))
from checklib import Checks
import importlib.util
spec = importlib.util.spec_from_file_location("billing_reference", os.path.join(here, "reference", "billing.py"))
ref = importlib.util.module_from_spec(spec); spec.loader.exec_module(ref)
work = os.path.abspath(sys.argv[1]); sys.path.insert(0, work); sys.dont_write_bytecode = True
c = Checks("billing")

PLANS = {
    "basic": {"monthly_fee": "30.00", "included_units": 100, "tiers": [[500, "0.10"], [None, "0.07"]], "min_charge": "10.00"},
    "pro": {"monthly_fee": "80.00", "included_units": 1000, "tiers": [[2000, "0.05"], [None, "0.03"]], "min_charge": "25.00"},
    "max": {"monthly_fee": "199.99", "included_units": 7000, "tiers": [[100, "0.045"], [1000, "0.031"], [None, "0.0125"]], "min_charge": "0.00"},
    "free": {"monthly_fee": "0.00", "included_units": 10, "tiers": [[None, "0.25"]], "min_charge": "1.00"},
}

def acct(changes, discounts=(), credit="0.00", tax="0", exempt=False):
    return {"plan_changes": [{"date": d, "plan": p} for d, p in changes], "discounts": list(discounts), "credit": credit, "tax_rate": tax, "tax_exempt": exempt}
def use(*pairs): return [{"date": d, "units": u} for d, u in pairs]
P = lambda v, to: {"type": "percent", "value": v, "applies_to": to}
F = lambda v: {"type": "fixed", "value": v}

def mod():
    import billing; return billing

def diff(got, exp):
    if not isinstance(got, dict): return f"returned {type(got).__name__}"
    for k, v in exp.items():
        if k not in got: return f"missing key {k}"
        if k == "segments":
            if not isinstance(got[k], list) or len(got[k]) != len(v): return f"segments: got {len(got[k]) if isinstance(got[k], list) else got[k]!r}, expected {len(v)}"
            for i, (g, e) in enumerate(zip(got[k], v)):
                for kk, vv in e.items():
                    if kk not in g or type(g[kk]) is not type(vv) or g[kk] != vv: return f"segment {i} {kk}: got {g.get(kk)!r}, expected {vv!r}"
        elif type(got[k]) is not type(v) or got[k] != v: return f"{k}: got {got[k]!r}, expected {v!r}"
    return None

def case(name, account, usage, period, plans=PLANS):
    exp = ref.compute_invoice(copy.deepcopy(plans), copy.deepcopy(account), copy.deepcopy(usage), period)
    def run():
        d = diff(mod().compute_invoice(copy.deepcopy(plans), copy.deepcopy(account), copy.deepcopy(usage), period), exp)
        if d: raise AssertionError(d)
    c.check(name, run, 10)

def bad(name, account, usage, period, plans=PLANS):
    c.check(name + " -> ValueError", lambda: c.raises(ValueError, mod().compute_invoice, copy.deepcopy(plans), copy.deepcopy(account), copy.deepcopy(usage), period), 10)

one = [("2026-01-01", "basic")]
case("full month, no usage", acct(one), [], "2026-03")
case("usage within included units", acct(one), use(("2026-03-09", 60), ("2026-03-10", 40)), "2026-03")
case("first tier only", acct(one), use(("2026-03-09", 350)), "2026-03")
case("two tiers", acct(one), use(("2026-03-09", 350), ("2026-03-31", 700)), "2026-03")
case("three tiers with fractional prices", acct([("2025-12-01", "max")]), use(("2026-04-01", 9000), ("2026-04-30", 61)), "2026-04")
case("plan starts mid month: days before are not billed", acct([("2026-03-11", "basic")]), use(("2026-03-02", 77), ("2026-03-11", 500)), "2026-03")
case("change on the first day", acct([("2026-02-01", "basic"), ("2026-03-01", "pro")]), use(("2026-03-01", 1500)), "2026-03")
case("mid-month upgrade: proration and usage split", acct([("2026-02-10", "basic"), ("2026-03-17", "pro")]), use(("2026-03-05", 420), ("2026-03-16", 300), ("2026-03-17", 900), ("2026-03-30", 2100)), "2026-03")
case("three segments in a 30-day month", acct([("2026-01-01", "free"), ("2026-06-08", "basic"), ("2026-06-23", "pro")]), use(("2026-06-07", 30), ("2026-06-08", 30), ("2026-06-22", 800), ("2026-06-23", 800)), "2026-06")
case("same-date changes: later in list wins", acct([("2026-03-10", "pro"), ("2026-01-01", "basic"), ("2026-03-10", "max")]), use(("2026-03-12", 5000)), "2026-03")
case("change to the same plan makes a new segment", acct([("2026-01-01", "basic"), ("2026-03-16", "basic")]), use(("2026-03-02", 700), ("2026-03-20", 700)), "2026-03")
case("changes after the period are ignored", acct([("2026-01-01", "basic"), ("2026-04-01", "pro"), ("2026-05-03", "max")]), use(("2026-03-31", 10)), "2026-03")
case("unsorted changes, several before the period", acct([("2026-02-20", "pro"), ("2025-11-01", "max"), ("2026-01-15", "basic")]), use(("2026-03-15", 1200)), "2026-03")
case("no plan at all in the period", acct([("2026-04-02", "basic")], credit="5.00", tax="20"), use(("2026-03-15", 120)), "2026-03")
case("no plan changes", acct([]), [], "2026-03")
case("february, 28 days", acct([("2026-02-15", "pro")]), use(("2026-02-28", 4000)), "2026-02")
case("february, leap year", acct([("2028-01-01", "basic"), ("2028-02-29", "pro")]), use(("2028-02-29", 2000), ("2028-02-28", 150)), "2028-02")
case("percent discount on fees", acct(one, [P("15", "fees")]), use(("2026-03-09", 350)), "2026-03")
case("percent discount on usage", acct(one, [P("12.5", "usage")]), use(("2026-03-09", 351)), "2026-03")
case("percent discount on all is rounded per part", acct([("2026-03-04", "basic")], [P("33", "all")]), use(("2026-03-09", 333)), "2026-03")
case("percent discounts stack on what remains", acct(one, [P("10", "all"), P("50", "usage"), P("10", "all")]), use(("2026-03-09", 999)), "2026-03")
case("fixed discount takes fees first then usage", acct(one, [F("40.00")]), use(("2026-03-09", 600)), "2026-03")
case("percent before fixed whatever the list order", acct(one, [F("20.00"), P("50", "fees")]), use(("2026-03-09", 300)), "2026-03")
case("fixed discount larger than the invoice", acct([("2026-01-01", "max")], [F("5000.00")]), [], "2026-03")
case("minimum charge applies", acct(one, [P("90", "all")]), [], "2026-03")
case("minimum is the highest among the period's plans", acct([("2026-01-01", "free"), ("2026-03-30", "pro")], [P("100", "all")]), use(("2026-03-30", 5)), "2026-03")
case("free plan with usage and minimum", acct([("2026-01-01", "free")]), use(("2026-03-30", 12)), "2026-03")
case("tax", acct(one, tax="20"), use(("2026-03-09", 351)), "2026-03")
case("tax with fractional rate", acct(one, tax="8.875"), use(("2026-03-09", 777)), "2026-03")
case("tax exempt", acct(one, tax="20", exempt=True), use(("2026-03-09", 351)), "2026-03")
case("tax on the raised minimum", acct(one, [P("100", "all")], tax="20"), [], "2026-03")
case("credit smaller than the invoice", acct(one, credit="12.34", tax="20"), [], "2026-03")
case("credit larger than the invoice", acct(one, credit="500.00", tax="20"), use(("2026-03-09", 351)), "2026-03")
case("zero-unit usage and usage on the last day", acct([("2026-03-31", "pro")]), use(("2026-03-31", 0), ("2026-03-31", 2500), ("2026-03-30", 9)), "2026-03")
bad("unknown plan in the period", acct([("2026-01-01", "gold")]), [], "2026-03")
bad("unknown plan after the period", acct([("2026-01-01", "basic"), ("2026-09-01", "gold")]), [], "2026-03")
bad("negative units", acct(one), use(("2026-03-09", -1)), "2026-03")
bad("usage before the period", acct(one), use(("2026-02-28", 5)), "2026-03")
bad("usage after the period", acct(one), use(("2026-04-01", 5)), "2026-03")
bad("period 2026-13", acct(one), [], "2026-13")
bad("period 'March'", acct(one), [], "March")

rng = random.Random(20261217)
import calendar, datetime as dt
for n in range(30):
    year, month = rng.choice([(2026, 2), (2026, 3), (2026, 4), (2026, 7), (2028, 2), (2026, 11), (2026, 12)])
    days = calendar.monthrange(year, month)[1]; first = dt.date(year, month, 1)
    changes = []
    if rng.random() < 0.85: changes.append(((first - dt.timedelta(days=rng.randint(0, 70))).isoformat(), rng.choice(list(PLANS))))
    for _ in range(rng.randint(0, 3)):
        changes.append(((first + dt.timedelta(days=rng.randint(-5, days + 6))).isoformat(), rng.choice(list(PLANS))))
    if changes and rng.random() < 0.25: changes.append((changes[-1][0], rng.choice(list(PLANS))))
    rng.shuffle(changes)
    usage = use(*[((first + dt.timedelta(days=rng.randint(0, days - 1))).isoformat(), rng.choice([0, rng.randint(1, 90), rng.randint(100, 900), rng.randint(1000, 9000)])) for _ in range(rng.randint(0, 9))])
    discounts = [rng.choice([P(rng.choice(["5", "10", "12.5", "33", "50", "100"]), rng.choice(["fees", "usage", "all"])), F(rng.choice(["1.99", "5.00", "25.00", "300.00"]))]) for _ in range(rng.randint(0, 3))]
    account = acct(changes, discounts, credit=rng.choice(["0.00", "0.00", "7.77", "40.00", "1000.00"]), tax=rng.choice(["0", "20", "20", "8.875", "5.5"]), exempt=rng.random() < 0.15)
    case(f"random combination {n + 1}", account, usage, f"{year}-{month:02d}")
c.finish()
