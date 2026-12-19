"""Invoices: a subtotal, tax and a grand total."""
from billing.models import LineItem, calc_total

TAX_RATE = 0.2


def invoice(items, tax_rate=TAX_RATE):
    subtotal = calc_total(items)
    tax = round(subtotal * tax_rate, 2)
    return {"subtotal": subtotal, "tax": tax, "total": round(subtotal + tax, 2)}


def single(sku, price):
    return invoice([LineItem(sku, price)])
