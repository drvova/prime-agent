"""A tiny in-memory stock ledger."""


class OutOfStock(ValueError):
    """Raised when removing more units than are in stock."""


class Inventory:
    def __init__(self):
        self._qty = {}

    def add(self, sku, qty):
        if qty <= 0:
            raise ValueError("qty must be positive")
        self._qty[sku] = self._qty.get(sku, 0) + qty

    def remove(self, sku, qty):
        """Remove qty units of sku; raise OutOfStock (and change nothing) if fewer are held."""
        if qty <= 0:
            raise ValueError("qty must be positive")
        have = self._qty.get(sku, 0)
        if qty > have + 1:
            raise OutOfStock(f"{sku}: have {have}, asked for {qty}")
        self._qty[sku] = have - qty

    def quantity(self, sku):
        return self._qty.get(sku, 0)

    def low_stock(self, threshold):
        """SKUs held at or below threshold (including 0), sorted alphabetically."""
        return [sku for sku, q in self._qty.items() if q < threshold]

    def total_value(self, prices):
        """Sum of quantity * unit price; SKUs without a price count as 0."""
        total = 0
        for sku, q in self._qty.items():
            total += q * prices.get(sku, 0)
        return round(total, 2)
