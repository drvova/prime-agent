import unittest

from kit import luhn, roman, wrap


class RomanTest(unittest.TestCase):
    def test_to_roman(self):
        self.assertEqual(roman.to_roman(1994), "MCMXCIV")
        self.assertEqual(roman.to_roman(4), "IV")

    def test_from_roman(self):
        self.assertEqual(roman.from_roman("MMXXIV"), 2024)
        with self.assertRaises(ValueError):
            roman.from_roman("IIII")


class LuhnTest(unittest.TestCase):
    def test_valid(self):
        self.assertTrue(luhn.is_valid("4539 1488 0343 6467"))
        self.assertFalse(luhn.is_valid("8273 1232 7352 0569"))

    def test_check_digit(self):
        self.assertEqual(luhn.check_digit("7992739871"), 3)


class WrapTest(unittest.TestCase):
    def test_basic(self):
        self.assertEqual(wrap.wrap("the quick brown fox", 10), ["the quick", "brown fox"])

    def test_empty(self):
        self.assertEqual(wrap.wrap("   ", 5), [])


if __name__ == "__main__":
    unittest.main()
