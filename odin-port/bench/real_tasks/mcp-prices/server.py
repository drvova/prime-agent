"""A tiny stdio MCP server for the mcp-prices task (newline-delimited JSON-RPC 2.0).

    python3 -I server.py --log CALLS.jsonl

One tool, price_lookup {sku} -> the SKU's unit price in cents and its currency, derived from
a salted hash the workspace never contains, so the agent can only learn a price from here.
Every tools/call is appended to --log (one JSON object per line) for the verifier.
"""
import hashlib
import json
import sys

SALT = "prime-bench-catalog-7f3a"
PROTOCOL = "2025-06-18"
TOOL = {
    "name": "price_lookup",
    "description": "Look up the current unit price of one catalog SKU. Returns JSON "
                   "{\"sku\", \"unit_price_cents\", \"currency\"}, or an error for an unknown SKU.",
    "inputSchema": {"type": "object", "properties": {"sku": {"type": "string", "description": "e.g. SKU-1001"}},
                    "required": ["sku"], "additionalProperties": False},
}


def price(sku):
    """Unit price in cents for a known SKU (SKU-1000 .. SKU-1999), else None."""
    if not (isinstance(sku, str) and sku.startswith("SKU-") and sku[4:].isdigit() and 1000 <= int(sku[4:]) <= 1999):
        return None
    h = hashlib.sha256((SALT + ":" + sku).encode()).digest()
    return 150 + int.from_bytes(h[:4], "big") % 49850


def main():
    log = sys.argv[sys.argv.index("--log") + 1] if "--log" in sys.argv else None
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except ValueError:
            continue
        if "id" not in msg:  # a notification
            continue
        mid, method, params = msg["id"], msg.get("method"), msg.get("params") or {}
        if method == "initialize":
            result = {"protocolVersion": params.get("protocolVersion") or PROTOCOL,
                      "capabilities": {"tools": {}}, "serverInfo": {"name": "catalog", "version": "1.0.0"}}
        elif method == "ping":
            result = {}
        elif method == "tools/list":
            result = {"tools": [TOOL]}
        elif method == "tools/call":
            args = params.get("arguments") or {}
            sku = args.get("sku")
            p = price(sku) if params.get("name") == "price_lookup" else None
            if log:
                with open(log, "a") as f:
                    f.write(json.dumps({"tool": params.get("name"), "sku": sku, "ok": p is not None}) + "\n")
            if p is None:
                result = {"content": [{"type": "text", "text": f"unknown tool or SKU: {params.get('name')} {sku!r}"}],
                          "isError": True}
            else:
                body = {"sku": sku, "unit_price_cents": p, "currency": "EUR"}
                result = {"content": [{"type": "text", "text": json.dumps(body)}], "structuredContent": body}
        else:
            sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": mid,
                                         "error": {"code": -32601, "message": f"method not found: {method}"}}) + "\n")
            sys.stdout.flush()
            continue
        sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": mid, "result": result}) + "\n")
        sys.stdout.flush()


if __name__ == "__main__":
    main()
