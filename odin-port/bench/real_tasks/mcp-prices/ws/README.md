# invoicing

`invoice.py` totals an order from `orders/` using unit prices in `prices.json`
(SKU -> integer cents). Prices are not stored in this repository: they come from the
catalog service, which is reachable as the `catalog` MCP server (tool `price_lookup`).
