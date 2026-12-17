# shopkit

Small helpers for a web shop. Python 3 standard library only.

## shopkit.pricing

All money values are `decimal.Decimal`. Inputs may be `Decimal`, `int` or `str` (never `float`).

- `round_money(value)` rounds to 2 decimal places, halves away from zero (`2.675 -> 2.68`, `-2.675 -> -2.68`).
- `line_total(unit_price, qty, discount_pct=0)` returns `unit_price * qty` reduced by `discount_pct` percent, rounded with `round_money`.
  `qty` must be an integer >= 1 and `discount_pct` must be between 0 and 100 inclusive, otherwise `ValueError`.
- `cart_total(lines, tax_rate)` takes a list of `(unit_price, qty, discount_pct)` tuples and a tax rate in percent.
  It returns a dict with `subtotal` (sum of the line totals), `tax` (the tax on the subtotal, rounded once for the
  whole cart, not per line) and `total` (`subtotal + tax`). An empty list gives zeros (`Decimal("0.00")`).

## shopkit.paging

- `paginate(items, page, per_page)` returns a dict:
  `items` (the slice for that page), `page`, `per_page`, `total` (number of items), `pages` (number of pages,
  at least 1 even when there are no items), `has_prev`, `has_next`.
- Pages are numbered from 1. `per_page` must be >= 1 and `page` must be between 1 and `pages` inclusive,
  otherwise `ValueError`.

## shopkit.inventory

- `Inventory(stock=None)` holds a mapping of SKU to quantity on hand. Each instance has its own data, and the mapping
  passed in is copied (later changes to the caller's dict do not affect the inventory).
- `available(sku)` is quantity on hand minus quantity reserved; 0 for an unknown SKU.
- `reserve(sku, qty)` reserves `qty` units. `qty` must be an integer >= 1 (`ValueError` otherwise). If fewer than `qty`
  units are available it raises `OutOfStock` and reserves nothing. Reserving exactly the available quantity succeeds.
- `release(sku, qty)` gives back reserved units. Releasing more than is reserved raises `ValueError` and changes nothing.
- `commit(sku, qty)` turns reserved units into a sale: both quantity on hand and quantity reserved go down by `qty`.
  Committing more than is reserved raises `ValueError`.

## shopkit.dates

- `business_days_between(start, end, holidays=())` counts the business days from `start` (included) to `end`
  (excluded). Saturdays, Sundays and the dates in `holidays` are not business days. If `end` is before `start`
  it raises `ValueError`; if they are equal the result is 0.
- `parse_period(text)` accepts `"YYYY-MM"` (a month) or `"YYYY-Qn"` (a quarter, n from 1 to 4) and returns
  `(first_day, last_day)` as `datetime.date` objects. Anything else raises `ValueError`.
- `add_business_days(start, n, holidays=())` returns the date reached after moving forward `n` business days from
  `start` (`n >= 0`; `n = 0` returns `start` itself if it is a business day, otherwise the next business day).
