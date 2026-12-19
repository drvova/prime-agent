import io
import unittest
from contextlib import redirect_stdout

from billing import cli, report
from billing.invoice import invoice
from billing.models import LineItem, calc_total


class BillingTest(unittest.TestCase):
    def test_calc_total(self):
        self.assertEqual(calc_total([LineItem("a", 1.10, 3), LineItem("b", 2.00)]), 5.30)

    def test_invoice(self):
        self.assertEqual(invoice([LineItem("a", 10.0, 2)]), {"subtotal": 20.0, "tax": 4.0, "total": 24.0})

    def test_report(self):
        orders = {"o2": [LineItem("x", 1.5, 2)], "o1": [LineItem("y", 4.0)]}
        self.assertEqual(report.render(orders), "o1: 4.00\no2: 3.00\nALL: 7.00")

    def test_cli(self):
        out = io.StringIO()
        with redirect_stdout(out):
            cli.main(["a:2.50:2", "b:1"])
        self.assertEqual(out.getvalue().strip(), "6.00")


if __name__ == "__main__":
    unittest.main()
