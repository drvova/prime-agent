---
name: refine
description: Trigger continual harness refinement from the Janet kernel. Use when you notice a repeated failure, reusable tactic or behavior policy that should be persisted as a harness entry. Returns immediately; refinement runs when the current turn ends.
---

# Refine

Refinement reads the conversation and applies small, evidence-backed edits to
the continual harness (prompt notes, memories, skills, subagent specs),
recorded as a `"refinement"` entry. A pass edits this session's own store
unless `:global true` targets the cross-session one: keep session progress,
temporary blockers and current-run coordination local, and only stable
cross-session lessons, durable preferences and reusable skills or subagent
specs global. The host does it (the same work as the user's
`/refine`); the kernel's `refine` asks for it:

```janet
(refine :status true)
(refine)
(refine :instructions "keep a memory: run git status before committing")
(refine :global true :instructions "the user always wants tabs")
(refine :plan-only true :instructions "the tests keep timing out on the CI box")
(refine :rollback "refinement-20261211-0930")
```

## API

- `(refine)` / `(refine :instructions text)` — schedule a pass for when the
  turn ends: `{:scheduled true}`, or `{:scheduled false :reason r}`.
  `:instructions` focus it on one observation; asking again before the turn
  ends only replaces them. `:global true` edits the cross-session store (a
  session kept nowhere has only that one).
- `(refine :status true)` — `{:pending bool}`; nothing is scheduled.
- `(refine :plan-only true :instructions text)` — a suggested diagnose,
  update, validate plan for the observation; nothing is scheduled.
- `(refine :rollback name)` — revert an earlier pass by its entry's name,
  in the store it edited.

## Rules

- Refinement never runs mid-cell; continue working after asking for it.
- Use it after a repeated failure, a reusable tactic or a behavior policy
  worth keeping, or a repeated delegation role (a subagent spec). A focused
memory or skill beats rewriting the harness.
- To write one entry yourself, use `harness-put` (`(api-help "harness-put")`);
  `(harness-query "words")` finds what is kept.
