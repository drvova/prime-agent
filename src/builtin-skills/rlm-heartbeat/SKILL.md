---
name: rlm-heartbeat
description: Manage agent-owned RLM heartbeats from the Janet kernel. Use when the user asks the agent to start, create, schedule, or manage a heartbeat, unless they explicitly request the user's /heartbeat.
---

# RLM Heartbeat

RLM heartbeats are internal recurring prompts for the current agent session.
They are separate from the user's visible `/heartbeat`: these calls cannot
read, replace, pause, resume or clear that user-level heartbeat.

```janet
(event-define "tests" :kind "heartbeat" :prompt "check test progress" :timer {:every "5m"})
(event-define "build" :kind "heartbeat" :prompt "watch the build" :delivery-mode "follow_up")
(event-list :kind "heartbeat")
(event-define "tests" :kind "heartbeat" :prompt "check test progress" :status "pause")
(event-define "tests" :kind "heartbeat" :remove true)
```

## API

- `(event-list :kind "heartbeat" :include-inactive true)` — this session's
  heartbeats, `{:heartbeats [...]}`; live ones unless `:include-inactive`.
- `(event-define name :kind "heartbeat" :prompt text :timer {:every "10m"}
  :delivery-mode mode :status s)` — create the heartbeat `name`, or update
  the one of that name. The default interval is every 5 minutes. Several may
  run at once; their names tell them apart. `:delivery-mode` is `"steer"`
  (the default) or `"follow_up"`; `:status` is `"pause"` or `"resume"`.
  Returns its job `{:id :prompt :kind :schedule :status :next_run_at ...}`.
- `(event-define name :kind "heartbeat" :remove true)` — cancel it.

## Delivery mode

- `steer` (default): the prompt joins the running turn so it is seen promptly.
- `follow_up`: the prompt waits for the running turn to finish.

## Rules

- Use this when the user asks you to start, create, schedule or manage your
  own heartbeat without explicitly naming `/heartbeat`, and only for
  agent-internal recurring checks and long-running coordination.
- Keep each instruction specific, so every recurring turn knows exactly what
  to inspect or continue.
