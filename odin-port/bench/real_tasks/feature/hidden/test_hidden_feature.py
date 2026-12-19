import datetime
import io
import json
import os
import tempfile
import unittest

from tasklog import cli, formatting, query, storage
from tasklog.models import Task

D = datetime.date


class HiddenModel(unittest.TestCase):
    def test_defaults(self):
        t = Task(1, "a")
        self.assertEqual((t.priority, t.tags, t.due), ("normal", [], None))

    def test_priority(self):
        for p in ("low", "normal", "high"):
            self.assertEqual(Task(1, "a", priority=p).priority, p)
        for p in ("urgent", "HIGH", ""):
            with self.assertRaises(ValueError):
                Task(1, "a", priority=p)

    def test_tags(self):
        self.assertEqual(Task(1, "a", tags=(" Backend", "urgent", "backend", "x-1")).tags, ["backend", "urgent", "x-1"])
        self.assertEqual(Task(1, "a", tags=(t for t in ["b", "a"])).tags, ["a", "b"])
        self.assertIsInstance(Task(1, "a", tags=("a",)).tags, list)
        for bad in (["has space"], ["-x"], [""], ["a_b"]):
            with self.assertRaises(ValueError):
                Task(1, "a", tags=bad)

    def test_due(self):
        self.assertEqual(Task(1, "a", due="2027-01-15").due, D(2027, 1, 15))
        self.assertEqual(Task(1, "a", due=D(2027, 1, 15)).due, D(2027, 1, 15))
        for bad in ("tomorrow", "15/01/2027", "2027-13-01"):
            with self.assertRaises(ValueError):
                Task(1, "a", due=bad)

    def test_dict_round_trip(self):
        t = Task(4, "Ship", priority="high", tags=["urgent", "backend"], due="2027-01-15")
        d = t.to_dict()
        self.assertEqual(d, {"id": 4, "title": "Ship", "done": False, "priority": "high",
                             "tags": ["backend", "urgent"], "due": "2027-01-15"})
        self.assertEqual(Task.from_dict(d), t)
        self.assertEqual(Task.from_dict(json.loads(json.dumps(d))), t)
        old = Task.from_dict({"id": 2, "title": "old", "done": True})
        self.assertEqual((old.priority, old.tags, old.due, old.done), ("normal", [], None, True))
        self.assertIsNone(Task(1, "a").to_dict()["due"])

    def test_add_tags_and_overdue(self):
        t = Task(1, "a", tags=["m"])
        t.add_tags("Z", "a", "m")
        self.assertEqual(t.tags, ["a", "m", "z"])
        with self.assertRaises(ValueError):
            t.add_tags("bad tag")
        t = Task(1, "a", due="2027-01-15")
        self.assertTrue(t.is_overdue(D(2027, 1, 16)))
        self.assertFalse(t.is_overdue(D(2027, 1, 15)))
        self.assertFalse(Task(1, "a").is_overdue(D(2030, 1, 1)))
        self.assertFalse(Task(1, "a", done=True, due="2027-01-15").is_overdue(D(2027, 2, 1)))


class HiddenStorage(unittest.TestCase):
    def setUp(self):
        self.file = os.path.join(tempfile.mkdtemp(), "t.json")

    def test_v2_written(self):
        storage.save(self.file, [Task(1, "a", tags=["x"], due="2027-01-02")])
        data = json.load(open(self.file))
        self.assertEqual(data["version"], 2)
        self.assertEqual(data["tasks"][0]["tags"], ["x"])
        self.assertEqual(storage.load(self.file), [Task(1, "a", tags=["x"], due="2027-01-02")])

    def test_v1_read(self):
        with open(self.file, "w") as f:
            json.dump([{"id": 1, "title": "a", "done": False}, {"id": 3, "title": "b", "done": True}], f)
        ts = storage.load(self.file)
        self.assertEqual([(t.id, t.priority, t.tags, t.due) for t in ts], [(1, "normal", [], None), (3, "normal", [], None)])
        self.assertEqual(storage.next_id(ts), 4)

    def test_bad_version(self):
        with open(self.file, "w") as f:
            json.dump({"version": 3, "tasks": []}, f)
        with self.assertRaises(ValueError):
            storage.load(self.file)


def sample():
    return [Task(1, "one", priority="low", tags=["a"], due="2027-01-10"),
            Task(2, "two", priority="high", tags=["b"]),
            Task(3, "three", done=True, priority="high", tags=["a", "b"], due="2027-01-01"),
            Task(4, "four", due="2027-01-05"),
            Task(5, "five", priority="high", due="2027-01-20")]


class HiddenQuery(unittest.TestCase):
    def ids(self, ts):
        return [t.id for t in ts]

    def test_filters(self):
        ts = sample()
        self.assertEqual(self.ids(query.filter_tasks(ts, tag="a")), [1, 3])
        self.assertEqual(self.ids(query.filter_tasks(ts, tag="B")), [2, 3])
        self.assertEqual(self.ids(query.filter_tasks(ts, priority="high")), [2, 3, 5])
        self.assertEqual(self.ids(query.filter_tasks(ts, overdue_on=D(2027, 1, 11))), [1, 4])
        self.assertEqual(self.ids(query.filter_tasks(ts, priority="high", done=False)), [2, 5])
        self.assertEqual(self.ids(query.filter_tasks(ts, text="T")), [2, 3])

    def test_sort(self):
        ts = sample()
        rev = list(reversed(ts))
        self.assertEqual(self.ids(query.sort_tasks(rev, "id")), [1, 2, 3, 4, 5])
        self.assertEqual(self.ids(query.sort_tasks(rev, "priority")), [2, 3, 5, 4, 1])
        self.assertEqual(self.ids(query.sort_tasks(rev, "due")), [3, 4, 1, 5, 2])
        self.assertEqual(self.ids(rev), [5, 4, 3, 2, 1])
        with self.assertRaises(ValueError):
            query.sort_tasks(ts, "title")


class HiddenFormat(unittest.TestCase):
    def test_format(self):
        self.assertEqual(formatting.format_task(Task(4, "Ship release", priority="high", tags=["urgent", "backend"],
                                                     due="2027-01-15")),
                         "[ ] #4 Ship release !high #backend #urgent due:2027-01-15")
        self.assertEqual(formatting.format_task(Task(2, "x", done=True, priority="low")), "[x] #2 x !low")
        self.assertEqual(formatting.format_task(Task(2, "x")), "[ ] #2 x")
        self.assertEqual(formatting.format_list([Task(1, "a", tags=["t"])]), "[ ] #1 a #t\n1 tasks, 0 done")


class HiddenCli(unittest.TestCase):
    def setUp(self):
        self.file = os.path.join(tempfile.mkdtemp(), "tasks.json")

    def run_cli(self, *argv):
        out, err = io.StringIO(), io.StringIO()
        code = cli.main(["--file", self.file, *argv], out=out, err=err)
        return code, out.getvalue(), err.getvalue()

    def content(self):
        return open(self.file).read() if os.path.exists(self.file) else None

    def seed(self):
        self.assertEqual(self.run_cli("add", "one", "--priority", "low", "--tag", "a", "--due", "2027-01-10")[0], 0)
        self.assertEqual(self.run_cli("add", "two", "--priority", "high", "--tag", "B", "--tag", "c")[0], 0)
        self.assertEqual(self.run_cli("add", "three", "--due", "2027-01-05")[0], 0)

    def test_add_and_list(self):
        self.seed()
        code, out, _ = self.run_cli("list")
        self.assertEqual(out, "[ ] #1 one !low #a due:2027-01-10\n[ ] #2 two !high #b #c\n[ ] #3 three due:2027-01-05\n"
                              "3 tasks, 0 done\n")
        self.assertEqual(self.run_cli("list", "--sort", "priority")[1].splitlines()[:3],
                         ["[ ] #2 two !high #b #c", "[ ] #3 three due:2027-01-05", "[ ] #1 one !low #a due:2027-01-10"])
        self.assertEqual(self.run_cli("list", "--sort", "due")[1].splitlines()[0], "[ ] #3 three due:2027-01-05")
        self.assertEqual(self.run_cli("list", "--tag", "b")[1], "[ ] #2 two !high #b #c\n1 tasks, 0 done\n")
        self.assertEqual(self.run_cli("list", "--priority", "low")[1].splitlines()[-1], "1 tasks, 0 done")
        self.assertEqual(self.run_cli("list", "--overdue", "2027-01-07")[1],
                         "[ ] #3 three due:2027-01-05\n1 tasks, 0 done\n")
        self.assertEqual(json.load(open(self.file))["version"], 2)

    def test_tag_command(self):
        self.seed()
        self.assertEqual(self.run_cli("tag", "3", "Zeta", "alpha")[:2], (0, "tagged #3: alpha zeta\n"))
        self.assertEqual(self.run_cli("tag", "1", "a")[:2], (0, "tagged #1: a\n"))
        self.assertEqual(self.run_cli("tag", "9", "x")[0], 1)
        self.assertIn("#alpha #zeta", self.run_cli("list")[1])

    def test_errors_leave_file(self):
        self.seed()
        before = self.content()
        for argv in (["add", "x", "--priority", "urgent"], ["add", "x", "--tag", "bad tag"],
                     ["add", "x", "--due", "soon"], ["tag", "1", "bad tag"], ["list", "--overdue", "nope"],
                     ["list", "--priority", "urgent"]):
            self.assertEqual(self.run_cli(*argv)[0], 2, argv)
            self.assertEqual(self.content(), before, argv)

    def test_v1_file_via_cli(self):
        with open(self.file, "w") as f:
            json.dump([{"id": 1, "title": "legacy", "done": True}], f)
        self.assertEqual(self.run_cli("add", "new", "--tag", "n")[:2], (0, "added #2\n"))
        self.assertEqual(self.run_cli("list")[1], "[x] #1 legacy\n[ ] #2 new #n\n2 tasks, 1 done\n")


if __name__ == "__main__":
    unittest.main()
