package platform

import "core:os"
import "core:strings"

import "pa:scope"

// The variable that puts the agent's state elsewhere.
AGENT_DIR_VARIABLE :: "PRIME_AGENT_CODING_AGENT_DIR"

// A distribution's own build is given its name here, `a-z`, `0-9` and `-`. It keeps
// its state and reaches its daemon apart from the official build's.
VARIANT :: #config(PRIME_AGENT_DIST_VARIANT, "")

// Where a project's own settings are, below its directory.
PROJECT_CONFIG_DIR :: ".prime/agent"

// What the names of this build's daemon's sockets and pipes start with.
ENDPOINT_PREFIX :: "prime-agent" + VARIANT_SUFFIX

@(private = "file")
VARIANT_SUFFIX :: "" when VARIANT == "" else "-" + VARIANT

// The user's home directory; false when nothing says where it is.
home_dir :: proc(allocator := context.allocator) -> (path: string, ok: bool) {
	NAMES := [?]string{"HOME", "USERPROFILE"}
	for name, i in NAMES {
		if i > 0 && ODIN_OS != .Windows {
			break
		}
		path, ok = scope.variable(name, allocator)
		if ok && path != "" {
			return path, true
		}
		delete(path, allocator)
	}
	when ODIN_OS == .Windows {
		drive := scope.variable("HOMEDRIVE", context.temp_allocator) or_return
		below := scope.variable("HOMEPATH", context.temp_allocator) or_return
		return strings.concatenate({drive, below}, allocator), true
	}
	return "", false
}

// Where the agent keeps the user's state; false when there is no home directory for
// it to be in.
agent_dir :: proc(allocator := context.allocator) -> (path: string, ok: bool) {
	chosen, is_chosen := scope.variable(AGENT_DIR_VARIABLE, context.temp_allocator)
	if is_chosen && chosen != "" {
		return expand_home(chosen, allocator), true
	}
	home := home_dir(context.temp_allocator) or_return
	path, _ = os.join_path({home, ".prime", "agent" + VARIANT_SUFFIX}, allocator)
	return path, true
}

// `path` with a first part `~` as the home directory.
expand_home :: proc(path: string, allocator := context.allocator) -> string {
	is_home :=
		path == "~" ||
		strings.has_prefix(path, "~/") ||
		ODIN_OS == .Windows && strings.has_prefix(path, `~\`)
	if is_home {
		if home, known := home_dir(context.temp_allocator); known {
			expanded, _ := os.join_path({home, path[min(2, len(path)):]}, allocator)
			return expanded
		}
	}
	return strings.clone(path, allocator)
}
