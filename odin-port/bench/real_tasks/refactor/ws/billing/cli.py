"""python3 -m billing.cli SKU:PRICE[:QTY] ... -> prints the order total."""
import sys

from billing.models import LineItem
from billing.models import calc_total as total_of


def parse(arg):
    parts = arg.split(":")
    return LineItem(parts[0], float(parts[1]), int(parts[2]) if len(parts) > 2 else 1)


def main(argv=None):
    items = [parse(a) for a in (sys.argv[1:] if argv is None else argv)]
    print(f"{total_of(items):.2f}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
