---
name: compact
description: Compact the conversation from the Janet kernel. Use when context is filling up and substantial work remains, so the session is summarized and you keep working instead of stopping early.
---

# Compact

Compaction replaces the older part of the conversation with a dense summary,
freeing context so long-running work can continue. The host does it (the
same work as the user's `/compact` command); the kernel's `compact` asks for
it:

```janet
(compact)
(compact :focus "keep the failing test names and the migration checklist")
```

## API

- `(compact)` — summarize the older part of the conversation once this cell
  ends, keeping the recent part.
- `(compact :focus text)` — the same, with the summary told what it must
  keep for the work that remains.

`(session-info "usage")` reads this session's tokens and cost so far.

## Rules

- Compaction never runs mid-cell: it runs once the cell has ended, and you
  continue from the summary plus the recent messages.
- The kernel persists through compaction: everything you defined remains.
- Compact at a natural boundary when context is high and substantial work
  remains, instead of becoming terse or returning to the user early.
- One request per turn is enough; asking again only replaces the focus.
