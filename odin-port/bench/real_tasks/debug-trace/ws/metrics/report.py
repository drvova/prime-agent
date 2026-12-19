"""Rendering a full report."""
from .config import load_config
from .formatting import format_row, header
from .stats import summarize


def render(samples, overrides=None):
    """The report for samples ({endpoint: [ms, ...]}) as text, endpoints sorted by name."""
    cfg = load_config(overrides)
    summary = summarize(samples)
    lines = [cfg["title"], header(cfg["columns"], cfg["width"])]
    for name in sorted(summary):
        lines.append(format_row(name, summary[name], cfg["columns"], cfg["units"], cfg["width"]))
    return "\n".join(lines) + "\n"
