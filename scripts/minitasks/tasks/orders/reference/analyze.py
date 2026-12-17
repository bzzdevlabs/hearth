#!/usr/bin/env python3
"""Reference solution for the orders task."""
import csv, datetime as dt, json, statistics, sys
from decimal import Decimal as D


def read(name): return list(csv.DictReader(open(name, newline="")))


def parse_date(s):
    for f in ("%Y-%m-%d", "%d/%m/%Y", "%b %d, %Y"):
        try: return dt.datetime.strptime(s.strip(), f).date()
        except ValueError: pass
    raise ValueError(s)


def main():
    rates = {r["currency"]: D(r["eur_per_unit"]) for r in read("rates.csv")}
    customers = {r["customer_id"]: r for r in read("customers.csv")}
    raw = read("orders.csv"); orders = {}
    for r in raw: orders.setdefault(r["order_id"], r)
    for o in orders.values():
        o["status"] = o["status"].strip().lower(); o["day"] = parse_date(o["date"])
        o["eur"] = D(o["amount"].replace(",", "").lstrip("€$£ ")) * rates[o["currency"]]
    paid = [o for o in orders.values() if o["status"] == "paid"]
    refunds = sum(D(r["amount"]) * rates[orders[r["order_id"]]["currency"]] for r in read("refunds.csv")
                  if r["order_id"] in orders and orders[r["order_id"]]["status"] == "paid")
    months, per_customer, countries = {}, {}, {}
    for o in paid:
        m = o["day"].strftime("%Y-%m"); months[m] = months.get(m, 0) + o["eur"]
        per_customer[o["customer_id"]] = per_customer.get(o["customer_id"], 0) + o["eur"]
        if o["customer_id"] in customers:
            c = customers[o["customer_id"]]["country"]; countries[c] = countries.get(c, 0) + 1
    total = sum(o["eur"] for o in paid)
    r2 = lambda x: float(round(D(x), 2))
    ans = {"q1": len(paid), "q2": r2(total), "q3": r2(total - refunds),
           "q4": sorted(months.items(), key=lambda kv: (-kv[1], kv[0]))[0][0],
           "q5": sorted(per_customer.items(), key=lambda kv: (-kv[1], kv[0]))[0][0],
           "q6": sum(o["customer_id"] not in customers for o in paid),
           "q7": r2(statistics.median(o["eur"] for o in paid)),
           "q8": sorted(countries.items(), key=lambda kv: (-kv[1], kv[0]))[0][0],
           "q9": len(raw) - len(orders),
           "q10": float(round(D(100) * sum(o["status"] == "cancelled" for o in orders.values()) / len(orders), 1))}
    json.dump(ans, open("answers.json", "w"), indent=2)
    return ans


if __name__ == "__main__":
    print(main())
