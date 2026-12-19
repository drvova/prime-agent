"""Compute an order's invoice total from prices.json.

    python3 invoice.py orders/order-1042.json

prices.json maps each SKU to its unit price in integer cents: {"SKU-1001": 1234, ...}.
A line of 10 or more units gets 5% off that line (rounded down to a whole cent).
Prints one line per order line and a final `TOTAL <cents>` line.
"""
import json
import sys


def line_total(unit_cents, qty):
    total = unit_cents * qty
    if qty >= 10:
        total -= total * 5 // 100
    return total


def main(path):
    with open(path) as f:
        order = json.load(f)
    with open("prices.json") as f:
        prices = json.load(f)
    grand = 0
    for line in order["lines"]:
        sku, qty = line["sku"], line["qty"]
        if sku not in prices:
            sys.exit(f"no price for {sku} in prices.json")
        unit = prices[sku]
        if not isinstance(unit, int):
            sys.exit(f"price of {sku} must be integer cents, got {unit!r}")
        t = line_total(unit, qty)
        grand += t
        print(f"{sku:10} {qty:4} x {unit:7} = {t:9}")
    print(f"TOTAL {grand}")


if __name__ == "__main__":
    main(sys.argv[1])
