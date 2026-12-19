"""Selecting tasks."""


def filter_tasks(tasks, *, done=None, text=None):
    """Tasks matching every given criterion, in their original order.

    done: True/False to keep only done/open tasks; text: case-insensitive substring of the title.
    """
    out = []
    for t in tasks:
        if done is not None and t.done != done:
            continue
        if text is not None and text.lower() not in t.title.lower():
            continue
        out.append(t)
    return out
