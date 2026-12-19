"""Reading and writing the task file (JSON)."""
import json
import os

from .models import Task


def load(path):
    """The tasks stored at path, in file order; [] if the file does not exist."""
    if not os.path.exists(path):
        return []
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
    return [Task.from_dict(d) for d in data]


def save(path, tasks):
    """Write tasks to path atomically."""
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump([t.to_dict() for t in tasks], f, indent=2)
        f.write("\n")
    os.replace(tmp, path)


def next_id(tasks):
    return max((t.id for t in tasks), default=0) + 1
