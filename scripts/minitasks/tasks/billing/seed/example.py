"""One worked example of the specification. Run it: it prints OK when billing.compute_invoice matches."""
import json

PLANS = {
    "basic": {"monthly_fee": "30.00", "included_units": 100, "tiers": [[500, "0.10"], [None, "0.07"]], "min_charge": "10.00"},
    "pro": {"monthly_fee": "80.00", "included_units": 1000, "tiers": [[2000, "0.05"], [None, "0.03"]], "min_charge": "25.00"},
}
ACCOUNT = {
    "plan_changes": [{"date": "2026-02-10", "plan": "basic"}, {"date": "2026-03-17", "plan": "pro"}],
    "discounts": [{"type": "percent", "value": "10", "applies_to": "usage"}, {"type": "fixed", "value": "5.00"}],
    "credit": "12.50", "tax_rate": "20", "tax_exempt": False,
}
USAGE = [{"date": "2026-03-05", "units": 420}, {"date": "2026-03-16", "units": 300}, {"date": "2026-03-17", "units": 900}, {"date": "2026-03-30", "units": 2100}]
EXPECTED = {
    "segments": [
        {
            "plan": "basic",
            "start": "2026-03-01",
            "end": "2026-03-17",
            "days": 16,
            "fee": "15.48",
            "included_units": 51,
            "units": 720,
            "billable_units": 669,
            "usage_charge": "61.83"
        },
        {
            "plan": "pro",
            "start": "2026-03-17",
            "end": "2026-04-01",
            "days": 15,
            "fee": "38.71",
            "included_units": 483,
            "units": 3000,
            "billable_units": 2517,
            "usage_charge": "115.51"
        }
    ],
    "ignored_units": 0,
    "fees_total": "54.19",
    "usage_total": "177.34",
    "subtotal": "231.53",
    "discount_total": "22.73",
    "minimum_applied": False,
    "total_before_tax": "208.80",
    "tax": "41.76",
    "credit_used": "12.50",
    "credit_remaining": "0.00",
    "amount_due": "238.06"
}

if __name__ == "__main__":
    import billing
    got = billing.compute_invoice(PLANS, ACCOUNT, USAGE, "2026-03")
    print("OK" if got == EXPECTED else "MISMATCH\n" + json.dumps(got, indent=2))
