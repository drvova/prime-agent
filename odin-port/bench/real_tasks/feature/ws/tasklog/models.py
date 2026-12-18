"""The task record."""
from dataclasses import dataclass


@dataclass
class Task:
    id: int
    title: str
    done: bool = False

    def __post_init__(self):
        if not isinstance(self.id, int) or self.id < 1:
            raise ValueError("id must be a positive integer")
        self.title = self.title.strip()
        if not self.title:
            raise ValueError("title must not be empty")

    def to_dict(self):
        return {"id": self.id, "title": self.title, "done": self.done}

    @classmethod
    def from_dict(cls, d):
        return cls(id=d["id"], title=d["title"], done=bool(d.get("done", False)))
