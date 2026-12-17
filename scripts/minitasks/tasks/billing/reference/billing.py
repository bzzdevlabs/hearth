"""Reference solution for the billing task."""
import calendar
import datetime as dt
import re
from decimal import ROUND_HALF_UP, Decimal as D

CENT = D("0.01")


def r(x): return D(x).quantize(CENT, rounding=ROUND_HALF_UP)
def s(x): return str(r(x))


def compute_invoice(plans, account, usage, period):
    m = re.fullmatch(r"(\d{4})-(\d{2})", period) if isinstance(period, str) else None
    if not m or not 1 <= int(m.group(2)) <= 12: raise ValueError("bad period")
    year, month = int(m.group(1)), int(m.group(2))
    days = calendar.monthrange(year, month)[1]
    first = dt.date(year, month, 1); after = first + dt.timedelta(days=days)
    changes = []
    for i, c in enumerate(account.get("plan_changes", [])):
        if c["plan"] not in plans: raise ValueError(f"unknown plan {c['plan']}")
        changes.append((dt.date.fromisoformat(c["date"]), i, c["plan"]))
    changes.sort()
    by_date = {}
    for date, i, plan in changes: by_date[date] = plan            # later in the list wins on the same date
    dates = sorted(d for d in by_date if d < after)
    before = [d for d in dates if d <= first]
    marks = ([before[-1]] if before else []) + [d for d in dates if d > first]
    segments = []
    for k, d in enumerate(marks):
        start = max(d, first); end = marks[k + 1] if k + 1 < len(marks) else after
        plan = by_date[d]; n = (end - start).days
        segments.append({"plan": plan, "start": start, "end": end, "days": n, "units": 0,
                         "fee": r(D(plans[plan]["monthly_fee"]) * n / days), "included_units": plans[plan]["included_units"] * n // days})
    ignored = 0
    for u in usage:
        if u["units"] < 0: raise ValueError("negative units")
        date = dt.date.fromisoformat(u["date"])
        if not first <= date < after: raise ValueError("usage outside the period")
        seg = next((g for g in segments if g["start"] <= date < g["end"]), None)
        if seg is None: ignored += u["units"]
        else: seg["units"] += u["units"]
    for g in segments:
        g["billable_units"] = left = max(0, g["units"] - g["included_units"]); charge = D(0)
        for limit, price in plans[g["plan"]]["tiers"]:
            take = left if limit is None else min(left, limit)
            charge += take * D(price); left -= take
            if left <= 0: break
        g["usage_charge"] = r(charge)
    fees = sum((g["fee"] for g in segments), D(0)); usage_total = sum((g["usage_charge"] for g in segments), D(0))
    rem_f, rem_u = fees, usage_total
    for d in account.get("discounts", []):
        if d["type"] != "percent": continue
        pct = D(d["value"]) / 100
        if d["applies_to"] in ("fees", "all"): rem_f -= r(rem_f * pct)
        if d["applies_to"] in ("usage", "all"): rem_u -= r(rem_u * pct)
    for d in account.get("discounts", []):
        if d["type"] != "fixed": continue
        v = D(d["value"]); t = min(v, rem_f); rem_f -= t; v -= t; t = min(v, rem_u); rem_u -= t
    subtotal = fees + usage_total; discount = subtotal - rem_f - rem_u
    total = subtotal - discount; minimum = False
    if segments:
        floor = max(D(plans[g["plan"]]["min_charge"]) for g in segments)
        if total < floor: total, minimum = floor, True
    tax = D(0) if account.get("tax_exempt") else r(total * D(account.get("tax_rate", "0")) / 100)
    credit = D(account.get("credit", "0")); used = min(credit, total + tax)
    return {"segments": [{"plan": g["plan"], "start": g["start"].isoformat(), "end": g["end"].isoformat(), "days": g["days"], "fee": s(g["fee"]),
                          "included_units": g["included_units"], "units": g["units"], "billable_units": g["billable_units"],
                          "usage_charge": s(g["usage_charge"])} for g in segments],
            "ignored_units": ignored, "fees_total": s(fees), "usage_total": s(usage_total), "subtotal": s(subtotal),
            "discount_total": s(discount), "minimum_applied": minimum, "total_before_tax": s(total), "tax": s(tax),
            "credit_used": s(used), "credit_remaining": s(credit - used), "amount_due": s(total + tax - used)}
