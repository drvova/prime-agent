"""Rendering tasks as text."""


def format_task(task):
    mark = "x" if task.done else " "
    s = f"[{mark}] #{task.id} {task.title}"
    if task.priority != "normal":
        s += f" !{task.priority}"
    for tag in task.tags:
        s += f" #{tag}"
    if task.due:
        s += f" due:{task.due.isoformat()}"
    return s


def format_list(tasks):
    lines = [format_task(t) for t in tasks]
    done = sum(1 for t in tasks if t.done)
    lines.append(f"{len(tasks)} tasks, {done} done")
    return "\n".join(lines)
