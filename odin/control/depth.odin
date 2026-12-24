package control

DEPTH_FLOOR :: 1
// Deeper than this, what a session is told is too far from who asked for anyone
// to check what comes back.
DEPTH_CEILING :: 4
DEPTH_INITIAL :: 2
// Results in a row that were checked and good, for one level more.
DEPTH_RAISE_STREAK :: 2

Delegation_Outcome :: enum {
	Checked_Passing,
	Failed,
	Timed_Out,
}

Depth_Change :: enum {
	Unchanged,
	Raised,
	Lowered,
}

// How many levels of sessions a session may spawn where no setting says.
// `{max_depth = DEPTH_INITIAL}` to begin with.
Depth :: struct {
	max_depth: u32,
	streak:    u32,
}

observe_delegation :: proc(depth: ^Depth, outcome: Delegation_Outcome) -> Depth_Change {
	before := depth.max_depth
	switch outcome {
	case .Checked_Passing:
		depth.streak += 1
		if depth.streak >= DEPTH_RAISE_STREAK {
			depth.streak = 0
			depth.max_depth = min(before + 1, DEPTH_CEILING)
		}
	case .Failed, .Timed_Out:
		depth.streak = 0
		depth.max_depth = max(before, DEPTH_FLOOR + 1) - 1
	}
	switch {
	case depth.max_depth > before:
		return .Raised
	case depth.max_depth < before:
		return .Lowered
	}
	return .Unchanged
}
