import io
import unittest
from contextlib import redirect_stdout

import billing.models
from billing import cli, report
from billing.invoice import invoice
from billing.models import LineItem
from billing.pricing import compute_subtotal


class HiddenBillingTest(unittest.TestCase):
    def test_moved(self):
        self.assertFalse(hasattr(billing.models, "calc_total"))
        self.assertEqual(compute_subtotal([LineItem("a", 0.1, 3)]), 0.3)

    def test_callers(self):
        self.assertEqual(invoice([LineItem("a", 5.0)])["total"], 6.0)
        self.assertEqual(report.render({"o": [LineItem("a", 2.0, 2)]}), "o: 4.00\nALL: 4.00")
        out = io.StringIO()
        with redirect_stdout(out):
            cli.main(["z:3"])
        self.assertEqual(out.getvalue().strip(), "3.00")


if __name__ == "__main__":
    unittest.main()
