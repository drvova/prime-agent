package daemon

import "core:strings"

import "pa:json"

// What the agents view says an agent is.
Agent_Status :: enum {
	Running,
	Idle,
	// No session of it is open.
	Inactive,
}

Roster_Entry :: struct {
	agent_id:           string,
	// It waits for a place to run.
	queued_child:       Maybe(bool),
	seeded_cwd:         Maybe(bool),
	summary:            json.Value,
	status:             Agent_Status,
	status_label:       Maybe(string),
	last_heard_from_at: Maybe(string),
	worker_id:          Maybe(string),
	rest:               json.Value `wire:",flatten"`,
}

// The status of the agent a session `summary` is of.
agent_status :: proc(summary: json.Value, is_queued_child: bool) -> Agent_Status {
	id, has_id := json.get(summary, "activeSessionId")
	text, is_text := id.(string)
	switch {
	case is_queued_child:
		return .Running
	case !has_id || id == nil || is_text && text == "":
		return .Inactive
	case text_member(summary, "activity") == "working" || is_set(summary, "isSessionActive"):
		return .Running
	}
	return .Idle
}

// What an agent is known by over its lifetimes: its session, and for a subagent its
// place in its parent. The subagent's is allocated in `context.temp_allocator`.
agent_id :: proc(summary: json.Value) -> string {
	child, is_child := json.get(summary, "rlmChildId").(string)
	if text_member(summary, "runtimeKind") != "subagent" || !is_child {
		return text_member(summary, "sessionId")
	}
	parent := text_member(summary, "parentSessionPath")
	if parent == "" {
		parent = text_member(summary, "parentActiveSessionId")
	}
	if parent == "" {
		return child
	}
	return strings.concatenate({parent, "#", child}, context.temp_allocator)
}

// What a session does now, in a word or two. `on_heartbeat` is said of one that
// waits for its next heartbeat, `idle` of one that does nothing.
activity_text :: proc(summary: json.Value, on_heartbeat, idle: string) -> string {
	_, has_label := json.get(summary, "statusLabel").(string)
	worker, has_worker := json.get(summary, "workerState").(string)
	task := text_member(summary, "taskState")
	switch {
	case has_worker && !has_label && worker != "ready":
		return worker
	case is_set(summary, "isCompacting"):
		return "compacting"
	case is_set(summary, "isRunningTools"):
		return "running tools"
	case is_set(summary, "isStreaming"):
		return "thinking"
	case is_set(summary, "isBashRunning"):
		return "running bash"
	case is_set(summary, "hasRunningSubagents"):
		return "subagents running"
	case text_member(summary, "lifecycle") == "archived":
		return "archived"
	case is_set(summary, "hasActiveHeartbeat"):
		return on_heartbeat
	case text_member(summary, "runtimeKind") == "subagent" && is_set(summary, "repliedSinceTask"):
		return "replied"
	case text_member(summary, "activity") == "working":
		return "working"
	case task == "error" || task == "completed":
		return task
	}
	return idle
}

@(private = "file")
text_member :: proc(summary: json.Value, key: string) -> string {
	text, _ := json.get(summary, key).(string)
	return text
}

@(private = "file")
is_set :: proc(summary: json.Value, key: string) -> bool {
	set, _ := json.get(summary, key).(bool)
	return set
}

// `summary` without what the roster does not show and may be large. Allocated in
// `context.allocator`.
slim_summary :: proc(summary: json.Value) -> json.Value {
	slim := summary
	for key in ([?]string{"streamingMessage", "sessionActions", "diagnostics"}) {
		slim = json.without(slim, key)
	}
	return slim
}
