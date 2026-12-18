"""Command line."""
import argparse
import sys

from . import formatting, query, storage
from .models import Task, parse_due


def build_parser():
    p = argparse.ArgumentParser(prog="tasklog")
    p.add_argument("--file", default="tasks.json")
    sub = p.add_subparsers(dest="command", required=True)
    a = sub.add_parser("add")
    a.add_argument("title")
    a.add_argument("--priority", default="normal")
    a.add_argument("--tag", action="append", default=[])
    a.add_argument("--due")
    d = sub.add_parser("done")
    d.add_argument("id", type=int)
    ls = sub.add_parser("list")
    ls.add_argument("--open", action="store_true")
    ls.add_argument("--search")
    ls.add_argument("--tag")
    ls.add_argument("--priority")
    ls.add_argument("--overdue")
    ls.add_argument("--sort")
    tg = sub.add_parser("tag")
    tg.add_argument("id", type=int)
    tg.add_argument("tags", nargs="+")
    return p


def main(argv=None, out=sys.stdout, err=sys.stderr):
    try:
        args = build_parser().parse_args(argv)
    except SystemExit as e:
        return 2 if e.code else 0
    tasks = storage.load(args.file)
    try:
        if args.command == "add":
            task = Task(id=storage.next_id(tasks), title=args.title, priority=args.priority, tags=args.tag,
                        due=args.due)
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
        if args.command == "tag":
            for t in tasks:
                if t.id == args.id:
                    t.add_tags(*args.tags)
                    storage.save(args.file, tasks)
                    print(f"tagged #{t.id}: {' '.join(t.tags)}", file=out)
                    return 0
            print(f"error: no task #{args.id}", file=err)
            return 1
        if args.command == "list":
            if args.priority is not None and args.priority not in ("low", "normal", "high"):
                raise ValueError(f"bad priority {args.priority!r}")
            overdue = parse_due(args.overdue) if args.overdue else None
            shown = query.filter_tasks(tasks, done=False if args.open else None, text=args.search, tag=args.tag,
                                       priority=args.priority, overdue_on=overdue)
            if args.sort:
                shown = query.sort_tasks(shown, args.sort)
            print(formatting.format_list(shown), file=out)
            return 0
    except ValueError as e:
        print(f"error: {e}", file=err)
        return 2
    return 2


if __name__ == "__main__":
    sys.exit(main())
