# billing

`billing.compute_invoice(plans, account, usage, period)` returns the invoice of one account for one calendar month.

## Inputs

- `plans`: dict of plan name to a dict with
  - `monthly_fee` (money string, e.g. `"30.00"`),
  - `included_units` (int),
  - `tiers`: list of `[limit, unit_price]`, applied in order to the billable units; `limit` is the number of units
    priced at `unit_price` in that tier, and the last tier has `limit` `None` (no limit); `unit_price` is a string
    such as `"0.10"`,
  - `min_charge` (money string).
- `account`: dict with
  - `plan_changes`: list of `{"date": "YYYY-MM-DD", "plan": name}`, in any order, possibly with dates before the period,
  - `discounts`: list of `{"type": "percent", "value": "10", "applies_to": "fees" | "usage" | "all"}` or
    `{"type": "fixed", "value": "5.00"}`,
  - `credit` (money string), `tax_rate` (percent string such as `"20"`), `tax_exempt` (bool).
- `usage`: list of `{"date": "YYYY-MM-DD", "units": int}`.
- `period`: `"YYYY-MM"`.

All money is computed with `decimal.Decimal`. "Rounded" always means rounded to cents, halves away from zero.

## Rules, in this order

1. **Segments.** The period is the calendar month; `D` is its number of days. A plan is active from the date of
   its change (included) to the date of the next change (excluded). The plan active on the first day of the period is
   the one of the latest change on or before that day; changes after the period are ignored. If two changes have the
   same date, the one later in the list wins. A segment is a maximal run of days of the period with the same change
   in force; consecutive changes to the same plan still make separate segments. Days before the first change have no
   plan: they make no segment.
2. **Fee.** Each segment's fee is `monthly_fee * days / D`, rounded.
3. **Included units.** Each segment includes `floor(included_units * days / D)` units.
4. **Usage.** Each usage entry belongs to the segment that contains its date; its units add up per segment.
   Units used on a day without a plan are not billed; they add up in `ignored_units`.
   A segment's billable units are its units minus its included units, never below 0.
   The billable units of each segment go through the tiers of its plan from the first tier on (tier limits are
   per segment and are not prorated). The segment's usage charge is the sum over the tiers, rounded once.
5. **Subtotal.** `fees_total` is the sum of the segment fees, `usage_total` the sum of the segment usage charges,
   `subtotal` their sum.
6. **Discounts.** First every percent discount, in list order: a discount on `fees` or `usage` takes its percentage of
   what currently remains of that part; a discount on `all` takes its percentage of what remains of each of the two
   parts (computed and rounded separately for fees and for usage). Each amount taken is rounded when it is computed.
   Then every fixed discount, in list order: it is taken from what remains of the fees first and then, for the rest,
   from what remains of the usage; it can never take more than what remains. `discount_total` is the sum of everything
   taken.
7. **Minimum charge.** `total_before_tax` is `subtotal - discount_total`. If the period has at least one segment and
   `total_before_tax` is below the highest `min_charge` among the plans of the period's segments, it is raised to that
   value and `minimum_applied` is true.
8. **Tax.** `tax` is `total_before_tax * tax_rate / 100`, rounded; `0.00` if `tax_exempt`.
9. **Credit.** `credit_used` is the smaller of the account's credit and `total_before_tax + tax`;
   `amount_due` is `total_before_tax + tax - credit_used`; `credit_remaining` is the credit left.

## Errors

Raise `ValueError` when: a plan change names a plan that is not in `plans` (even if that change is outside the
period); a usage entry has negative units; a usage entry's date is outside the period; `period` is not a valid
`YYYY-MM`.

## Result

A dict with:

- `segments`: list, in date order, of dicts `plan`, `start` (first day, `YYYY-MM-DD`), `end` (day after the last
  day, `YYYY-MM-DD`), `days`, `fee`, `included_units`, `units`, `billable_units`, `usage_charge`;
- `ignored_units`, `fees_total`, `usage_total`, `subtotal`, `discount_total`, `minimum_applied`,
  `total_before_tax`, `tax`, `credit_used`, `credit_remaining`, `amount_due`.

Money values are strings with exactly two decimals (`"12.50"`); `days`, units and `ignored_units` are ints;
`minimum_applied` is a bool.
