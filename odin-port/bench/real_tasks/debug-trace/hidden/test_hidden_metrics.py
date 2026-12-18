import copy
import unittest

from metrics import config
from metrics.formatting import format_value
from metrics.report import render

SAMPLES = {"/a": [1.0, 2.0, 3.0], "/b": [10.0, 20.0]}
PRISTINE = {"title": "Latency report", "columns": ["count", "mean", "p95"], "units": {"mean": "ms", "p95": "ms"},
            "width": 10}


class HiddenConfig(unittest.TestCase):
    def test_defaults_untouched(self):
        for _ in range(3):
            cfg = config.load_config({"extra_columns": ["max"], "units": {"max": "s"}, "title": "t", "width": 12})
            self.assertEqual(cfg["columns"], ["count", "mean", "p95", "max"])
            self.assertEqual(cfg["units"], {"mean": "ms", "p95": "ms", "max": "s"})
        self.assertEqual(config.DEFAULTS, PRISTINE)
        self.assertEqual(config.load_config(), PRISTINE)

    def test_render_is_order_independent(self):
        first = render(SAMPLES)
        custom = render(SAMPLES, {"extra_columns": ["max"], "units": {"max": "us"}})
        self.assertIn("max", custom.splitlines()[1])
        self.assertEqual(render(SAMPLES), first)
        self.assertNotIn("max", first)
        self.assertEqual(render(SAMPLES, {"extra_columns": ["max"], "units": {"max": "us"}}), custom)

    def test_unknown_unit_still_raises(self):
        with self.assertRaises(KeyError):
            format_value(1.0, "min")


if __name__ == "__main__":
    unittest.main()
