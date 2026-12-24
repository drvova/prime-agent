package session

import "pa:wire"

Goal_Status :: enum {
	Idle,
	Active,
	Paused,
	Budget_Limited,
	Complete,
	Error,
}

// What a session works towards on its own, turn after turn. Zero is no goal.
Goal :: struct {
	active:             bool `wire:",optional"`,
	status:             Goal_Status `wire:",optional"`,
	goal_id:            Maybe(string),
	objective:          Maybe(string),
	token_budget:       Maybe(u64),
	tokens_used:        u64 `wire:",optional"`,
	time_used_seconds:  u64 `wire:",optional"`,
	continuations_used: u64 `wire:",optional"`,
	created_at:         Maybe(u64),
	no_progress_streak: Maybe(u32),
	// When the last turn without progress ended.
	no_progress_turn_ms: Maybe(i64),
	updated_at:         Maybe(u64),
	last_reason:        Maybe(string),
	last_error:         Maybe(string),
	// The command that shows the goal is met.
	check:              Maybe(string),
	verify:             Maybe(Goal_Verifier),
	max_cost_usd:       Maybe(f64),
	cost_used_usd:      f64 `wire:",omit"`,
	// What the verifier found missing.
	verification_gap:   Maybe(string),
}

Goal_Verifier :: enum {
	// A model reads the work against the objective.
	Judge,
}

// The custom row a session keeps its list in, and the event that says it changed.
TODO_LIST_CUSTOM_TYPE :: "session_todo_list"
TODO_UPDATE_EVENT :: "todo_update"

Todo_Status :: enum {
	Pending,
	In_Progress,
	Done,
	Dropped,
}

Todo_Item :: struct {
	id:     string,
	text:   string,
	status: Todo_Status,
	note:   Maybe(string),
	phase:  Maybe(string),
}

Todo_List :: struct {
	items: []Todo_Item,
}

is_open :: proc(status: Todo_Status) -> bool {
	return status == .Pending || status == .In_Progress
}

// How many items are neither to be done nor being done.
closed_count :: proc(list: Todo_List) -> (count: int) {
	for item in list.items {
		count += int(!is_open(item.status))
	}
	return count
}

// The item being worked on, or nil.
active_item :: proc(list: Todo_List) -> ^Todo_Item {
	for &item in list.items {
		if item.status == .In_Progress {
			return &item
		}
	}
	return nil
}

Todo_Phase :: struct {
	name:  Maybe(string),
	items: []Todo_Item,
}

// The items by phase, in the order each phase first appears, items without one
// together. Allocated in `context.allocator`; texts are the list's.
todo_phases :: proc(list: Todo_List) -> []Todo_Phase {
	phases := make([dynamic]Todo_Phase)
	items: for item in list.items {
		for phase in phases {
			if phase.name == item.phase {
				continue items
			}
		}
		own := make([dynamic]Todo_Item)
		for other in list.items {
			if other.phase == item.phase {
				append(&own, other)
			}
		}
		append(&phases, Todo_Phase{item.phase, own[:]})
	}
	return phases[:]
}

@(init, private)
declare_goal_rules :: proc "contextless" () {
	wire.declare(Goal_Status, {spelling = .Snake})
	wire.declare(Todo_Status, {spelling = .Snake})
}
