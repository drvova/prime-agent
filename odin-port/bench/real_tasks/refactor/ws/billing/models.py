"""Data model for billing."""
from dataclasses import dataclass


@dataclass(frozen=True)
class LineItem:
    sku: str
    unit_price: float
    qty: int = 1

    @property
    def amount(self):
        return round(self.unit_price * self.qty, 2)


def calc_total(items):
    """Sum of the line items' amounts, rounded to cents."""
    return round(sum(item.amount for item in items), 2)
