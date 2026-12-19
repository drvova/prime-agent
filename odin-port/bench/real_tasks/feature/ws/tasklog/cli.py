"""Command line: python3 -m tasklog.cli --file tasks.json COMMAND ...

    add TITLE           add an open task, print `added #ID`
    done ID             mark a task done, print `done #ID`
    list [--open] [--search TEXT]
"""
import argparse
import sys

from . import formatting, query, storage
from .models import Task


def build_parser():
    p = argparse.ArgumentParser(prog="tasklog")
    p.add_argument("--file", default="tasks.json")
    sub = p.add_subparsers(dest="command", required=True)
    a = sub.add_parser("add")
    a.add_argument("title")
    d = sub.add_parser("done")
    d.add_argument("id", type=int)
    ls = sub.add_parser("list")
    ls.add_argument("--open", action="store_true")
    ls.add_argument("--search")
    return p


def main(argv=None, out=sys.stdout, err=sys.stderr):
    """Run one command; returns the exit status (0 ok, 1 unknown task, 2 bad input)."""
    try:
        args = build_parser().parse_args(argv)
    except SystemExit as e:
        return 2 if e.code else 0
    tasks = storage.load(args.file)
    if args.command == "add":
        try:
            task = Task(id=storage.next_id(tasks), title=args.title)
        except ValueError as e:
            print(f"error: {e}", file=err)
            return 2
        tasks.append(task)
        storage.save(args.file, tasks)
        print(f"added #{task.id}", file=out)
        return 0
    if args.command == "done":
        for t in tasks:
            if t.id == args.id:
                t.done = True
                storage.save(args.file, tasks)
                print(f"done #{t.id}", file=out)
                return 0
        print(f"error: no task #{args.id}", file=err)
        return 1
    if args.command == "list":
        shown = query.filter_tasks(tasks, done=False if args.open else None, text=args.search)
        print(formatting.format_list(shown), file=out)
        return 0
    return 2


if __name__ == "__main__":
    sys.exit(main())
