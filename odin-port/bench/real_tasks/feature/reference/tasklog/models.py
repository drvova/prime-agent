"""The task record."""
import datetime
import re
from dataclasses import dataclass, field

PRIORITIES = ("low", "normal", "high")
TAG_RE = re.compile(r"[a-z0-9][a-z0-9-]*\Z")


def norm_tag(tag):
    if not isinstance(tag, str):
        raise ValueError(f"bad tag {tag!r}")
    t = tag.strip().lower()
    if not TAG_RE.match(t):
        raise ValueError(f"bad tag {tag!r}")
    return t


def parse_due(due):
    if due is None or isinstance(due, datetime.date):
        return due
    if isinstance(due, str) and re.fullmatch(r"\d{4}-\d{2}-\d{2}", due):
        try:
            return datetime.date.fromisoformat(due)
        except ValueError:
            pass
    raise ValueError(f"bad due date {due!r}")


@dataclass
class Task:
    id: int
    title: str
    done: bool = False
    priority: str = "normal"
    tags: list = field(default_factory=list)
    due: object = None

    def __post_init__(self):
        if not isinstance(self.id, int) or self.id < 1:
            raise ValueError("id must be a positive integer")
        self.title = self.title.strip()
        if not self.title:
            raise ValueError("title must not be empty")
        if self.priority not in PRIORITIES:
            raise ValueError(f"bad priority {self.priority!r}")
        if isinstance(self.tags, str):
            raise ValueError("tags must be an iterable of strings")
        self.tags = sorted({norm_tag(t) for t in self.tags})
        self.due = parse_due(self.due)

    def add_tags(self, *tags):
        self.tags = sorted(set(self.tags) | {norm_tag(t) for t in tags})

    def is_overdue(self, today):
        return not self.done and self.due is not None and self.due < today

    def to_dict(self):
        return {"id": self.id, "title": self.title, "done": self.done, "priority": self.priority,
                "tags": list(self.tags), "due": self.due.isoformat() if self.due else None}

    @classmethod
    def from_dict(cls, d):
        return cls(id=d["id"], title=d["title"], done=bool(d.get("done", False)),
                   priority=d.get("priority", "normal"), tags=d.get("tags") or [], due=d.get("due"))
