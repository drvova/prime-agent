---
name: edit
description: Replace an exact, unique string in an existing file. Use for targeted single-occurrence edits to files from the Janet kernel instead of rewriting the whole file.
---

# Edit

Make a targeted edit to an existing file by replacing the one place `old`
appears with `new`. Call it from the kernel:

```janet
(fs-edit "pkg/file.py" "old text" "new text")
(fs-edit "pkg/file.py" "TODO" "DONE" :all true)   # every exact occurrence
```

`old` is found exactly, else with line endings, trailing whitespace,
indentation, curly punctuation or literal escapes read alike; the reply says
how it matched, so check the result then. More than one match is refused,
naming the lines: widen the snippet until it is unique, or pass `:all true`
to replace every exact occurrence (the reply counts them).

Inside a Janet string write `\"` for a double quote and `\\` for a
backslash; a backtick string (`` `...` ``) takes both as they are and may
span lines, which suits code.

Read before you edit: `(fs-read "pkg/file.py" :start 40 :limit 30)` shows the
lines to copy `old` from, and `(fs-read path :outline true)` the file's
definitions with the lines each spans. `(api-help "fs-edit")` prints the
reference.
