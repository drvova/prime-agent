import unittest

from metrics.report import render

SAMPLES = {
    "/login": [12.0, 15.5, 11.0, 30.25],
    "/search": [120.0, 80.0, 95.5, 101.0, 250.0],
}


class ReportTest(unittest.TestCase):
    def test_a_custom_report(self):
        text = render(SAMPLES, {"title": "Slow paths", "extra_columns": ["max"], "units": {"max": "s", "p95": "s"}})
        self.assertEqual(text.splitlines()[0], "Slow paths")
        self.assertEqual(text.splitlines()[1], "endpoint       count      mean       p95       max")
        self.assertEqual(text.splitlines()[3], "/search            5   129.3ms    0.250s    0.250s")

    def test_b_default_report(self):
        self.assertEqual(render(SAMPLES), (
            "Latency report\n"
            "endpoint       count      mean       p95\n"
            "/login             4    17.2ms    30.2ms\n"
            "/search            5   129.3ms   250.0ms\n"))

    def test_c_wide_default_report(self):
        text = render(SAMPLES, {"width": 12})
        self.assertEqual(text.splitlines()[2], "/login                 4      17.2ms      30.2ms")


if __name__ == "__main__":
    unittest.main()
