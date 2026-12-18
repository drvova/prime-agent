import unittest

from kit import luhn, roman, wrap


class HiddenRoman(unittest.TestCase):
    def test_all_round_trip(self):
        seen = set()
        for n in range(1, 4000):
            s = roman.to_roman(n)
            self.assertEqual(roman.from_roman(s), n)
            seen.add(s)
        self.assertEqual(len(seen), 3999)
        self.assertEqual(roman.to_roman(3999), "MMMCMXCIX")
        self.assertEqual(roman.to_roman(444), "CDXLIV")

    def test_range_and_types(self):
        for bad in (0, -1, 4000):
            with self.assertRaises(ValueError):
                roman.to_roman(bad)
        for bad in (1.0, "5", True):
            with self.assertRaises(TypeError):
                roman.to_roman(bad)
        with self.assertRaises(TypeError):
            roman.from_roman(5)

    def test_non_canonical(self):
        for bad in ("IIII", "VX", "IC", "MMMM", "", "mcm", " X", "XM", "VV", "IIV", "CMM", "XCX", "LL", "DCD", "IXI",
                    "MCMC", "ABC"):
            with self.assertRaises(ValueError, msg=bad):
                roman.from_roman(bad)


class HiddenLuhn(unittest.TestCase):
    def test_digits_of(self):
        self.assertEqual(luhn.digits_of("12-3 4"), [1, 2, 3, 4])
        for bad in ("12a4", "", " - ", "1.2"):
            with self.assertRaises(ValueError, msg=bad):
                luhn.digits_of(bad)

    def test_valid(self):
        for good in ("79927398713", "4539-1488-0343-6467", "0000000000", "18", "059"):
            self.assertTrue(luhn.is_valid(good), good)
        for bad in ("79927398710", "0", "5", "1234567812345678"):
            self.assertFalse(luhn.is_valid(bad), bad)
        with self.assertRaises(ValueError):
            luhn.is_valid("4539x1488")

    def test_check_and_generate(self):
        self.assertEqual(luhn.check_digit("453914880343646"), 7)
        self.assertEqual(luhn.check_digit("1"), 8)
        for prefix, length in (("4539", 16), ("37", 15), ("1", 2), ("9", 11)):
            n = luhn.generate(prefix, length)
            self.assertEqual(len(n), length)
            self.assertTrue(n.startswith(prefix))
            self.assertTrue(n.isdigit())
            self.assertTrue(luhn.is_valid(n))
            self.assertEqual(n[len(prefix):-1], "0" * (length - 1 - len(prefix)))
        with self.assertRaises(ValueError):
            luhn.generate("1234", 4)


class HiddenWrap(unittest.TestCase):
    def test_greedy(self):
        self.assertEqual(wrap.wrap("aaa bb cc ddd e", 6), ["aaa bb", "cc ddd", "e"])
        self.assertEqual(wrap.wrap("  lead  and\ttabs\nnewline  ", 9), ["lead and", "tabs", "newline"])
        self.assertEqual(wrap.wrap("exactly ten", 11), ["exactly ten"])

    def test_long_words(self):
        self.assertEqual(wrap.wrap("abcdefghij", 4), ["abcd", "efgh", "ij"])
        self.assertEqual(wrap.wrap("x abcdefghij y", 4), ["x", "abcd", "efgh", "ij y"])

    def test_paragraphs(self):
        self.assertEqual(wrap.wrap("one two\n\n\n  \nthree four five", 9), ["one two", "", "three", "four five"])
        self.assertEqual(wrap.wrap("\n\na b\n \nc\n\n", 3), ["a b", "", "c"])
        self.assertEqual(wrap.wrap("a\nb", 3), ["a b"])

    def test_edges(self):
        self.assertEqual(wrap.wrap("", 3), [])
        self.assertEqual(wrap.wrap("\n \n", 3), [])
        with self.assertRaises(ValueError):
            wrap.wrap("x", 0)


if __name__ == "__main__":
    unittest.main()
