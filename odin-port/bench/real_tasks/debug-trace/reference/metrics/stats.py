"""Summary statistics over latency samples (milliseconds)."""
import math


def percentile(values, p):
    """The nearest-rank p-th percentile of values (p in 0..100)."""
    ordered = sorted(values)
    if not ordered:
        raise ValueError("no values")
    rank = max(1, math.ceil(p / 100 * len(ordered)))
    return ordered[rank - 1]


def summarize(samples):
    """{endpoint: {"count", "mean", "p95", "max"}} for {endpoint: [ms, ...]}."""
    out = {}
    for name, values in samples.items():
        out[name] = {
            "count": len(values),
            "mean": sum(values) / len(values),
            "p95": percentile(values, 95),
            "max": max(values),
        }
    return out
