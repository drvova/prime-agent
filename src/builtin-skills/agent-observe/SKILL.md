---
name: agent-observe
description: Observe this agent's sub-agents from the Janet kernel - list the children with their status and result, wait for one to end, stop one, and read a past session's transcript. Use to orchestrate background children without guessing their state.
---

# Agent Observe

A background child (`(rlm-spawn task :background true)`) runs beside the
cell that spawned it. These functions read and end the children; none of
them prompts or steers one (that is `agent-send`, the agent-message skill).

```janet
(def a (rlm-spawn "port the parser" :background true :name "parser"))
(def b (rlm-spawn "port the printer" :background true :name "printer"))
(agent-list)                    # [{:id :name :status :result :error :worktree} ...]
(def done (agent-wait a :timeout 600))
(when (= (done :status) :running) (agent-cancel a))
```

## API

- `(agent-list)` — this agent's children: `{:id :name :status :result
  :error :worktree}` each, `:result` set once the child ended with an answer
  and `:error` when it failed.
- `(agent-wait id :timeout seconds)` — wait for a background child to end
  (at most `:timeout` seconds); returns its row, still running when the wait
  ran out.
- `(agent-cancel id)` — stop a background child, its cells and its own
  children too.
- `(history-read :session id)` — a saved session's transcript, read-only;
  `(history-read :search "words")` finds past sessions that mention them.

## Guidance

- Prefer waiting on the child whose result you need over polling the list.
- Cancel a child only when its work is no longer needed; its row stays
  listed with its last status.
