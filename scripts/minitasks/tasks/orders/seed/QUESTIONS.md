# Questions

The CSV files in this folder come from a small online shop. Answer the questions below and write the answers to
`answers.json`, a JSON object with the keys `q1` ... `q10`. Also keep the program that computes them as `analyze.py`:
running `python3 analyze.py` in this folder must (re)write `answers.json`. Python 3 standard library only.

## Data rules

- `orders.csv` contains repeated rows: an order is identified by `order_id`, and each order counts once.
- `status` is one of paid / cancelled / pending, but is written with inconsistent capitals and spaces.
- `date` is written in one of three ways: `2026-03-14`, `14/03/2026` (day/month/year) or `Mar 14, 2026`.
- `amount` is in the order's `currency`, may have a thousands separator (`1,234.50`) and may start with a currency symbol.
- `rates.csv` gives the value of one unit of each currency in EUR. "In EUR" means amount x rate.
- `refunds.csv` lists refunds, in the currency of the order they refer to. Only refunds of paid orders count; a refund
  whose order does not exist or is not paid is ignored.
- Money answers are rounded to 2 decimals at the very end (do not round intermediate values).

## Questions

- `q1` (integer): how many paid orders are there?
- `q2` (number): total value of the paid orders, in EUR.
- `q3` (number): net revenue in EUR: q2 minus the refunds that count, converted to EUR.
- `q4` (string `YYYY-MM`): the month with the highest total value of paid orders in EUR.
- `q5` (string): the `customer_id` with the highest total value of paid orders in EUR (lowest id if tied).
- `q6` (integer): how many paid orders have a `customer_id` that is not in `customers.csv`?
- `q7` (number): the median value of a paid order, in EUR.
- `q8` (string): the country with the most paid orders (orders of customers missing from `customers.csv` are left out;
  alphabetically first country if tied).
- `q9` (integer): how many repeated rows does `orders.csv` contain (rows beyond the first for each `order_id`)?
- `q10` (number): the percentage of orders that are cancelled, rounded to 1 decimal.
