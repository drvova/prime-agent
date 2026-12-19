import io
import json
import os
import tempfile
import unittest

from tasklog import cli, formatting, query, storage
from tasklog.models import Task


class Base(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.file = os.path.join(self.dir, "tasks.json")

    def run_cli(self, *argv):
        out, err = io.StringIO(), io.StringIO()
        code = cli.main(["--file", self.file, *argv], out=out, err=err)
        return code, out.getvalue(), err.getvalue()


class ModelTest(unittest.TestCase):
    def test_title_is_stripped_and_required(self):
        self.assertEqual(Task(1, "  x ").title, "x")
        with self.assertRaises(ValueError):
            Task(1, "   ")

    def test_round_trip(self):
        t = Task(2, "write", done=True)
        self.assertEqual(Task.from_dict(t.to_dict()), t)


class StorageTest(Base):
    def test_missing_file_is_empty(self):
        self.assertEqual(storage.load(self.file), [])

    def test_save_load(self):
        storage.save(self.file, [Task(1, "a"), Task(2, "b", True)])
        self.assertEqual([t.title for t in storage.load(self.file)], ["a", "b"])


class QueryFormatTest(unittest.TestCase):
    def test_filter(self):
        ts = [Task(1, "Buy milk"), Task(2, "buy bread", True), Task(3, "call")]
        self.assertEqual([t.id for t in query.filter_tasks(ts, done=False)], [1, 3])
        self.assertEqual([t.id for t in query.filter_tasks(ts, text="BUY")], [1, 2])

    def test_format(self):
        self.assertEqual(formatting.format_task(Task(3, "call", True)), "[x] #3 call")
        self.assertEqual(formatting.format_list([Task(1, "a")]), "[ ] #1 a\n1 tasks, 0 done")


class CliTest(Base):
    def test_add_done_list(self):
        self.assertEqual(self.run_cli("add", "first")[:2], (0, "added #1\n"))
        self.assertEqual(self.run_cli("add", "second")[:2], (0, "added #2\n"))
        self.assertEqual(self.run_cli("done", "1")[:2], (0, "done #1\n"))
        code, out, _ = self.run_cli("list")
        self.assertEqual(out, "[x] #1 first\n[ ] #2 second\n2 tasks, 1 done\n")
        code, out, _ = self.run_cli("list", "--open")
        self.assertEqual(out, "[ ] #2 second\n1 tasks, 0 done\n")

    def test_errors(self):
        self.assertEqual(self.run_cli("done", "9")[0], 1)
        self.assertEqual(self.run_cli("add", "  ")[0], 2)


if __name__ == "__main__":
    unittest.main()
