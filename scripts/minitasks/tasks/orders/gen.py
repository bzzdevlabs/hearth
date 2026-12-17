"""Deterministic generator for the orders task data (run once; the CSV files are committed in seed/)."""
import csv, datetime as dt, random
rng = random.Random(2026)
countries = ["FR", "DE", "IT", "ES", "US", "GB", "NL"]
names = ["Ada", "Bruno", "Chiara", "Dmitri", "Elena", "Farid", "Greta", "Hugo", "Ines", "Jonas", "Karim", "Lena", "Marta", "Nils", "Olga", "Pablo", "Quinn", "Rosa", "Sven", "Tara"]
customers = [(f"C{100 + i}", f"{rng.choice(names)} {chr(65 + i % 26)}.", rng.choice(countries), (dt.date(2025, 1, 1) + dt.timedelta(days=rng.randint(0, 400))).isoformat()) for i in range(40)]
with open("seed/customers.csv", "w", newline="") as f:
    w = csv.writer(f); w.writerow(["customer_id", "name", "country", "signup_date"]); w.writerows(customers)
rates = {"EUR": 1.0, "USD": 0.92, "GBP": 1.17}
with open("seed/rates.csv", "w", newline="") as f:
    w = csv.writer(f); w.writerow(["currency", "eur_per_unit"]); w.writerows(rates.items())
def fmt_date(d):
    k = rng.random()
    return d.isoformat() if k < 0.5 else d.strftime("%d/%m/%Y") if k < 0.8 else d.strftime("%b %d, %Y")
def fmt_amount(a, cur):
    k = rng.random(); s = f"{a:,.2f}" if k < 0.4 else f"{a:.2f}"
    if k > 0.85: s = {"EUR": "€", "USD": "$", "GBP": "£"}[cur] + s
    return s
def fmt_status(s):
    return rng.choice([s, s, s.upper(), s.capitalize(), f" {s} ", s + " "])
rows = []
for i in range(260):
    cur = rng.choices(["EUR", "USD", "GBP"], [6, 3, 2])[0]
    cid = f"C{rng.randint(100, 139)}" if rng.random() > 0.06 else f"C{rng.randint(900, 905)}"
    d = dt.date(2026, 1, 1) + dt.timedelta(days=rng.randint(0, 150))
    amount = round(rng.choice([rng.uniform(8, 120), rng.uniform(8, 120), rng.uniform(120, 2400)]), 2)
    rows.append([f"O{5000 + i}", cid, fmt_date(d), fmt_amount(amount, cur), cur, fmt_status(rng.choices(["paid", "cancelled", "pending"], [75, 15, 10])[0])])
dups = [list(r) for r in rng.sample(rows, 14)]
allrows = rows + dups; rng.shuffle(allrows)
with open("seed/orders.csv", "w", newline="") as f:
    w = csv.writer(f); w.writerow(["order_id", "customer_id", "date", "amount", "currency", "status"]); w.writerows(allrows)
refunds = []
for r in rng.sample(rows, 30):
    amt = float(r[3].replace(",", "").lstrip("€$£"))
    refunds.append([r[0], f"{round(amt * rng.choice([1.0, 0.5, 0.25]), 2):.2f}", (dt.date(2026, 6, 1) + dt.timedelta(days=rng.randint(0, 20))).isoformat()])
refunds.append(["O9999", "50.00", "2026-06-03"])
with open("seed/refunds.csv", "w", newline="") as f:
    w = csv.writer(f); w.writerow(["order_id", "amount", "date"]); w.writerows(refunds)
