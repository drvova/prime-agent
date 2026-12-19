import unittest

from inventory import Inventory, OutOfStock


class HiddenStockTest(unittest.TestCase):
    def test_remove_exact_amount(self):
        inv = Inventory()
        inv.add("a", 3)
        inv.remove("a", 3)
        self.assertEqual(inv.quantity("a"), 0)

    def test_remove_one_too_many(self):
        inv = Inventory()
        inv.add("a", 3)
        with self.assertRaises(OutOfStock):
            inv.remove("a", 4)
        self.assertEqual(inv.quantity("a"), 3)

    def test_remove_unknown(self):
        with self.assertRaises(OutOfStock):
            Inventory().remove("zz", 1)

    def test_low_stock_includes_zero_and_sorts(self):
        inv = Inventory()
        for sku, q in [("m", 4), ("b", 1), ("z", 2), ("a", 9)]:
            inv.add(sku, q)
        inv.remove("b", 1)
        self.assertEqual(inv.low_stock(4), ["b", "m", "z"])
        self.assertEqual(inv.low_stock(0), ["b"])


if __name__ == "__main__":
    unittest.main()
