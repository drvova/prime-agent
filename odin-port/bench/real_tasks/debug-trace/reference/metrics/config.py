"""Report configuration: the defaults, and overrides merged on top of them."""
import copy

DEFAULTS = {
    "title": "Latency report",
    "columns": ["count", "mean", "p95"],
    "units": {"mean": "ms", "p95": "ms"},
    "width": 10,
}


def load_config(overrides=None):
    """The configuration for one report: DEFAULTS with overrides applied.

    Supported overrides: "title", "width" (replace), "units" (merged per column),
    "extra_columns" (appended to the default columns, in order).
    """
    cfg = copy.deepcopy(DEFAULTS)
    overrides = overrides or {}
    if "title" in overrides:
        cfg["title"] = overrides["title"]
    if "width" in overrides:
        cfg["width"] = int(overrides["width"])
    if "units" in overrides:
        cfg["units"] = {**cfg["units"], **overrides["units"]}
    if "extra_columns" in overrides:
        cfg["columns"] += list(overrides["extra_columns"])
    return cfg
