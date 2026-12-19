"""Selecting tasks."""
import datetime

RANK = {"high": 0, "normal": 1, "low": 2}


def filter_tasks(tasks, *, done=None, text=None, tag=None, priority=None, overdue_on=None):
    out = []
    for t in tasks:
        if done is not None and t.done != done:
            continue
        if text is not None and text.lower() not in t.title.lower():
            continue
        if tag is not None and tag.strip().lower() not in t.tags:
            continue
        if priority is not None and t.priority != priority:
            continue
        if overdue_on is not None and not t.is_overdue(overdue_on):
            continue
        out.append(t)
    return out


def sort_tasks(tasks, key):
    if key == "id":
        return sorted(tasks, key=lambda t: t.id)
    if key == "priority":
        return sorted(tasks, key=lambda t: (RANK[t.priority], t.id))
    if key == "due":
        return sorted(tasks, key=lambda t: (t.due is None, t.due or datetime.date.min, t.id))
    raise ValueError(f"bad sort key {key!r}")
