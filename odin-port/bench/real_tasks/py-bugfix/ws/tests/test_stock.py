import unittest

from inventory import Inventory, OutOfStock


class StockTest(unittest.TestCase):
    def setUp(self):
        self.inv = Inventory()
        self.inv.add("apple", 5)
        self.inv.add("pear", 2)
        self.inv.add("fig", 1)

    def test_add_accumulates(self):
        self.inv.add("apple", 3)
        self.assertEqual(self.inv.quantity("apple"), 8)

    def test_remove(self):
        self.inv.remove("apple", 2)
        self.assertEqual(self.inv.quantity("apple"), 3)

    def test_remove_too_many_raises_and_keeps_stock(self):
        with self.assertRaises(OutOfStock):
            self.inv.remove("pear", 3)
        self.assertEqual(self.inv.quantity("pear"), 2)

    def test_low_stock_inclusive_and_sorted(self):
        self.assertEqual(self.inv.low_stock(2), ["fig", "pear"])

    def test_total_value(self):
        self.assertEqual(self.inv.total_value({"apple": 0.5, "pear": 1.25}), 5.0)


if __name__ == "__main__":
    unittest.main()
