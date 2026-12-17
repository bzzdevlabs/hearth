import unittest

import calc


class Examples(unittest.TestCase):
    def test_arithmetic(self):
        self.assertEqual(calc.evaluate("1 + 2 * 3"), 7)
        self.assertEqual(calc.evaluate("-2 ** 2"), -4)
        self.assertEqual(calc.evaluate("2 ** -1"), 0.5)
        self.assertEqual(calc.evaluate("-7 // 2"), -4)

    def test_logic(self):
        self.assertIs(calc.evaluate("1 < x < 10", {"x": 5}), True)
        self.assertIs(calc.evaluate("not 1 == 2"), True)

    def test_functions(self):
        self.assertEqual(calc.evaluate("if(x == 0, 0, 1 / x)", {"x": 0}), 0)
        self.assertEqual(calc.evaluate("max(1, 2.5, x)", {"x": 2}), 2.5)

    def test_errors(self):
        with self.assertRaises(calc.CalcSyntaxError):
            calc.evaluate("1 +")
        with self.assertRaises(calc.CalcMathError):
            calc.evaluate("1 / 0")


if __name__ == "__main__":
    unittest.main()
