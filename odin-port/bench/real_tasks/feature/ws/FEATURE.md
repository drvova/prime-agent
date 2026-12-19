# Feature: priorities, tags and due dates

Add three fields to tasks and support them through every layer (model, storage, query,
formatting, CLI). Existing behaviour not mentioned here must keep working, and the
existing tests must keep passing.

## Model (`tasklog/models.py`)

`Task(id, title, done=False, priority="normal", tags=(), due=None)`:

- `priority` is one of `"low"`, `"normal"`, `"high"`; anything else raises `ValueError`.
- `tags` is stored as a **list** of tags, each lowercased and stripped, without duplicates,
  sorted alphabetically. A tag must match `[a-z0-9][a-z0-9-]*` after lowercasing (so no
  spaces, no leading `-`); otherwise `ValueError`. Any iterable of strings is accepted.
- `due` is `None` or a `datetime.date`. A string in ISO form `YYYY-MM-DD` is converted to a
  `date`; any other string raises `ValueError`.
- `to_dict()` returns `{"id", "title", "done", "priority", "tags", "due"}` with `due` as an
  ISO string or `None`; `from_dict()` accepts such a dict, and a dict lacking
  `priority`/`tags`/`due` gets the defaults.
- `add_tags(*tags)` adds tags (same normalisation and validation; the list stays sorted and
  unique).
- `is_overdue(today)`: True when the task is open, has a due date and `due < today`.

## Storage (`tasklog/storage.py`)

- The file format becomes version 2: `{"version": 2, "tasks": [ ...task dicts... ]}`.
  `save()` always writes version 2.
- `load()` still reads version-1 files (a bare JSON list of task dicts) as well as version 2.
  A dict with any other `"version"` raises `ValueError`.

## Query (`tasklog/query.py`)

- `filter_tasks(tasks, *, done=None, text=None, tag=None, priority=None, overdue_on=None)`:
  the existing criteria plus: `tag` (keep tasks having that tag; matched after the same
  lowercasing), `priority` (exact priority), `overdue_on` (a `date`: keep tasks that are
  overdue on that day). Order is preserved.
- `sort_tasks(tasks, key)` returns a new list. `key="id"`: by id. `key="priority"`: high,
  then normal, then low; ties by id. `key="due"`: by due date ascending, tasks without a due
  date last; ties by id. Any other key raises `ValueError`.

## Formatting (`tasklog/formatting.py`)

`format_task` appends, in this order and each only when present/non-default:

- ` !high` or ` !low` (nothing for normal priority),
- one ` #tag` per tag, in the stored order,
- ` due:YYYY-MM-DD`.

Example: `[ ] #4 Ship release !high #backend #urgent due:2027-01-15`.
`format_list` is unchanged (it uses `format_task`).

## CLI (`tasklog/cli.py`)

- `add TITLE [--priority P] [--tag T]... [--due YYYY-MM-DD]` (`--tag` may repeat).
- `list [--open] [--search TEXT] [--tag T] [--priority P] [--overdue YYYY-MM-DD] [--sort id|priority|due]`
  (filters first, then sorts; default sort is file order).
- `tag ID TAG [TAG...]`: adds tags to a task and prints `tagged #ID: tag1 tag2 ...` (all of the
  task's tags after the change, space-separated). Exit 1 for an unknown task.
- Any invalid priority, tag or date given on the command line: print `error: <message>` to
  stderr and exit with status 2, without changing the file.
