"""Reading and writing the task file (JSON)."""
import json
import os

from .models import Task


def load(path):
    if not os.path.exists(path):
        return []
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
    if isinstance(data, dict):
        if data.get("version") != 2:
            raise ValueError(f"unsupported version {data.get('version')!r}")
        data = data["tasks"]
    return [Task.from_dict(d) for d in data]


def save(path, tasks):
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump({"version": 2, "tasks": [t.to_dict() for t in tasks]}, f, indent=2)
        f.write("\n")
    os.replace(tmp, path)


def next_id(tasks):
    return max((t.id for t in tasks), default=0) + 1
