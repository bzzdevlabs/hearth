from decimal import Decimal


def round_money(value):
    return Decimal(str(round(float(value), 2)))


def line_total(unit_price, qty, discount_pct=0):
    if qty < 1:
        raise ValueError("qty must be >= 1")
    if discount_pct < 0 or discount_pct > 100:
        raise ValueError("discount_pct must be between 0 and 100")
    gross = Decimal(unit_price) * qty
    return round_money(gross - gross * Decimal(discount_pct) / 100)


def cart_total(lines, tax_rate):
    subtotal = Decimal("0.00")
    tax = Decimal("0.00")
    for unit_price, qty, discount_pct in lines:
        lt = line_total(unit_price, qty, discount_pct)
        subtotal += lt
        tax += round_money(lt * Decimal(tax_rate) / 100)
    return {"subtotal": subtotal, "tax": tax, "total": subtotal + tax}
