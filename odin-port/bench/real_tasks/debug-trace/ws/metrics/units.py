"""Unit conversion: every sample is recorded in milliseconds."""

SCALE = {"us": 1000.0, "ms": 1.0, "s": 0.001}


def convert(value_ms, unit):
    """value_ms expressed in unit ("us", "ms" or "s"); KeyError for an unknown unit."""
    return value_ms * SCALE[unit]
