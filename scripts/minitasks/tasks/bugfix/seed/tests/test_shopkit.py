import datetime
import unittest
from decimal import Decimal

from shopkit import dates, inventory, paging, pricing


class PricingTests(unittest.TestCase):
    def test_round_half_up(self):
        self.assertEqual(pricing.round_money(Decimal("2.675")), Decimal("2.68"))

    def test_line_total_discount(self):
        self.assertEqual(pricing.line_total("19.99", 3, 10), Decimal("53.97"))

    def test_cart_total_simple(self):
        got = pricing.cart_total([("10.00", 1, 0), ("5.50", 2, 0)], 20)
        self.assertEqual(got["subtotal"], Decimal("21.00"))
        self.assertEqual(got["total"], Decimal("25.20"))


class PagingTests(unittest.TestCase):
    def test_pages_rounds_up(self):
        got = paging.paginate(list(range(25)), 1, 10)
        self.assertEqual(got["pages"], 3)
        self.assertTrue(got["has_next"])

    def test_last_page(self):
        got = paging.paginate(list(range(25)), 3, 10)
        self.assertEqual(got["items"], [20, 21, 22, 23, 24])
        self.assertFalse(got["has_next"])


class InventoryTests(unittest.TestCase):
    def test_reserve_all_available(self):
        inv = inventory.Inventory({"A": 3})
        inv.reserve("A", 3)
        self.assertEqual(inv.available("A"), 0)

    def test_out_of_stock(self):
        inv = inventory.Inventory({"A": 1})
        with self.assertRaises(inventory.OutOfStock):
            inv.reserve("A", 2)


class DatesTests(unittest.TestCase):
    def test_week(self):
        monday = datetime.date(2026, 3, 2)
        self.assertEqual(dates.business_days_between(monday, monday + datetime.timedelta(days=7)), 5)

    def test_quarter(self):
        self.assertEqual(dates.parse_period("2026-Q1"), (datetime.date(2026, 1, 1), datetime.date(2026, 3, 31)))

    def test_month(self):
        self.assertEqual(dates.parse_period("2026-02"), (datetime.date(2026, 2, 1), datetime.date(2026, 2, 28)))


if __name__ == "__main__":
    unittest.main()
