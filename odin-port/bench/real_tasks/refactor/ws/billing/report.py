"""Plain-text reports over several orders."""
from billing import models


def order_totals(orders):
    """{order id: total of its items}"""
    return {oid: models.calc_total(items) for oid, items in orders.items()}


def render(orders):
    lines = [f"{oid}: {total:.2f}" for oid, total in sorted(order_totals(orders).items())]
    lines.append(f"ALL: {models.calc_total([i for items in orders.values() for i in items]):.2f}")
    return "\n".join(lines)
