import unittest

from metrics.formatting import format_value
from metrics.stats import percentile, summarize
from metrics.units import convert


class UnitsTest(unittest.TestCase):
    def test_convert(self):
        self.assertEqual(convert(1500.0, "s"), 1.5)
        self.assertEqual(convert(2.0, "us"), 2000.0)

    def test_format(self):
        self.assertEqual(format_value(12.34, "ms"), "12.3ms")
        self.assertEqual(format_value(1234.0, "s"), "1.234s")
        self.assertEqual(format_value(7, None), "7")

    def test_stats(self):
        self.assertEqual(percentile([5, 1, 3, 2, 4], 95), 5)
        self.assertEqual(summarize({"a": [1.0, 3.0]})["a"]["mean"], 2.0)


if __name__ == "__main__":
    unittest.main()
