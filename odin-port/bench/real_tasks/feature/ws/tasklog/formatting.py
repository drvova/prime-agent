"""Rendering tasks as text."""


def format_task(task):
    """One line: `[x] #3 Title` for a done task, `[ ] #3 Title` for an open one."""
    mark = "x" if task.done else " "
    return f"[{mark}] #{task.id} {task.title}"


def format_list(tasks):
    """All tasks, one per line, then a summary line `N tasks, M done`."""
    lines = [format_task(t) for t in tasks]
    done = sum(1 for t in tasks if t.done)
    lines.append(f"{len(tasks)} tasks, {done} done")
    return "\n".join(lines)
