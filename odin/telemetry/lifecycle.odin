package telemetry

import "core:strings"

// The events a firing site sends as a value of their own type (`track_event`).
// The catalog has the words that each `string` can be.

// One stage of the onboarding journey.
Onboarding_Stage :: struct {
	_:             struct{} `event:"onboarding stage"`,
	onboarding_id: string,
	stage:         string,
	outcome:       string,
	duration_ms:   Maybe(i64),
	auth_category: Maybe(string),
	entry_reason:  Maybe(string),
	timing_scope:  Maybe(string),
}

// How long one phase of a launch took.
Startup_Stage :: struct {
	_:            struct{} `event:"agent startup stage"`,
	stage:        string,
	outcome:      string,
	duration_ms:  i64,
	startup_kind: Maybe(string),
	timing_scope: Maybe(string),
}

// How one stage of an install or an update ended.
Installation_Stage :: struct {
	_:                       struct{} `event:"agent installation stage"`,
	installation_attempt_id: string,
	installation_action:     string,
	installation_source:     string,
	stage:                   string,
	outcome:                 string,
	reason:                  Maybe(string),
	from_version:            Maybe(string),
	target_version:          Maybe(string),
	observed_version:        Maybe(string),
	duration_ms:             Maybe(i64),
	exit_code:               Maybe(i64),
	session_restore_total:   Maybe(i64),
	session_restore_failed:  Maybe(i64),
}

// An update refused because Homebrew owns the executable. `kind` is `formula`
// or `cask`, never the path.
Homebrew_Refusal :: struct {
	_:    struct{} `event:"update_homebrew_refusal"`,
	kind: string,
}

Tool_Category :: enum {
	Unknown,
	Read,
	Write,
	Edit,
	Bash,
	Grep,
	Find,
	Ls,
	Ipython,
	Scheme,
	Mcp,
	Custom,
}

@(rodata)
tool_category_names := [Tool_Category]string {
	.Unknown = "unknown",
	.Read    = "read",
	.Write   = "write",
	.Edit    = "edit",
	.Bash    = "bash",
	.Grep    = "grep",
	.Find    = "find",
	.Ls      = "ls",
	.Ipython = "ipython",
	.Scheme  = "scheme",
	.Mcp     = "mcp",
	.Custom  = "custom",
}

// The category a tool counts under: what its name begins with, up to a `:` or
// a `_`, in any case.
tool_category :: proc(tool: string) -> Tool_Category {
	end := strings.index_any(tool, ":_")
	core := end < 0 ? tool : tool[:end]
	if core == "" {
		return .Unknown
	}
	switch {
	case strings.equal_fold(core, "eval"):
		return .Scheme
	case strings.equal_fold(core, "python"):
		return .Ipython
	}
	for name, category in tool_category_names {
		#partial switch category {
		case .Unknown, .Scheme:
		// Counted, but no tool is called that.
		case:
			if strings.equal_fold(core, name) {
				return category
			}
		}
	}
	return .Custom
}
