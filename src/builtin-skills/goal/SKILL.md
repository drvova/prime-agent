---
name: goal
description: Manage the persistent thread goal from the Janet kernel. Use to read goal status and budget usage, to start a goal when the user explicitly asks for one, or to mark the active goal complete once its objective is fully achieved.
---

# Goal

The thread goal is a persistent objective the harness keeps re-prompting you
to pursue across turns until it is complete. Its state (status, token
budget, usage) lives in the host; the kernel's `goal` reads and changes it:

```janet
(goal)
(goal :start "ship the release notes")
# Only pass :token-budget when the user explicitly asks for one:
# (goal :start "ship the release notes" :token-budget 200000)
(goal :complete true)
```

## API

- `(goal)` — `{:goal :remaining-tokens :completion-budget-report}`; `:goal`
  is nil when no goal is set, else its objective, status, token budget,
  tokens and time used.
- `(goal :start objective :token-budget n :check cmd :verify "judge"
  :max-cost-usd x)` — start a new active goal. It fails while a goal is
  still pending (active, paused or budget-limited). Only start one when the
  user or the system instructions explicitly ask for a persistent goal; never
  infer one from an ordinary task. `:check "make test"` is a shell command
  that must exit 0 before the goal completes, `:verify "judge"` adds a
  read-only judge that must answer MET citing evidence already in the
  conversation, and `:max-cost-usd` caps the goal's provider spend.
- `(goal :complete true)` — claim the objective achieved. Only when it is and
  no required work remains; never because the budget is nearly spent or you
  are stopping. A goal with `:check` or `:verify` is verified first: when its
  `:verification` did not pass the goal stays active, and its `:gap` says
  what remains. Report a `:completion-budget-report` to the user.

## Rules

- Pausing, resuming and clearing a goal are the user's (`/goal`); there is no
  kernel function for them.
- When an active goal is complete, call `(goal :complete true)`: saying so is
  not enough, the harness keeps continuing the goal until the call arrives.
