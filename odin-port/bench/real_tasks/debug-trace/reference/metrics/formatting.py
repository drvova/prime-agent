"""Cell and row formatting."""
from .units import convert

# Decimal places per unit.
PRECISION = {"us": 0, "ms": 1, "s": 3}


def format_value(value, unit):
    """value (milliseconds) in unit with that unit's precision and suffix, e.g. "12.5ms".

    A unit of None means a plain count. An unknown unit raises KeyError.
    """
    if unit is None:
        return str(value)
    digits = PRECISION[unit]
    return f"{convert(value, unit):.{digits}f}{unit}"


def format_row(name, stats, columns, units, width):
    cells = [name.ljust(width)]
    for col in columns:
        # TODO: should a column without a configured unit fall back to ms?
        unit = None if col == "count" else units[col]
        cells.append(format_value(stats[col], unit).rjust(width))
    return "".join(cells).rstrip()


def header(columns, width):
    return ("endpoint".ljust(width) + "".join(c.rjust(width) for c in columns)).rstrip()
