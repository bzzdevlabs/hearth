from decimal import ROUND_HALF_UP, Decimal


def round_money(value):
    return Decimal(str(value)).quantize(Decimal("0.01"), rounding=ROUND_HALF_UP)


def line_total(unit_price, qty, discount_pct=0):
    if isinstance(qty, bool) or not isinstance(qty, int) or qty < 1:
        raise ValueError("qty must be an integer >= 1")
    discount = Decimal(str(discount_pct))
    if discount < 0 or discount > 100:
        raise ValueError("discount_pct must be between 0 and 100")
    gross = Decimal(str(unit_price)) * qty
    return round_money(gross - gross * discount / 100)


def cart_total(lines, tax_rate):
    subtotal = Decimal("0.00")
    for unit_price, qty, discount_pct in lines:
        subtotal += line_total(unit_price, qty, discount_pct)
    tax = round_money(subtotal * Decimal(str(tax_rate)) / 100)
    return {"subtotal": subtotal, "tax": tax, "total": subtotal + tax}
