package sources

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:time"

import "pa:events"
import "pa:json"
import "pa:wire"

/*
Reports what changes under a path on `source/<name>/changed`, with the payload
`{"paths": [...], "kinds": [...]}`.

The first change opens a window of `debounce_ms`, and all that changes in it is
one event when it closes, each path and kind once and in order. Reading a file is
no change. What goes wrong while it watches, a queue of changes that ran over or
a watched folder that went away, is published on `source/<name>/error` as
`{"error": <text>}`, and the watch goes on.
*/
Watch_Options :: struct {
	// The folder, or the file, to watch; it must exist when the watch starts.
	path:        string,
	// Only matching paths are reported: without `/` a glob is matched with a
	// file's name at any depth, with `/` with the path below the folder.
	glob:        Maybe(string),
	// Whether what changes in subfolders is reported too.
	recursive:   bool `wire:",optional"`,
	debounce_ms: u64 `wire:"debounce_ms,optional"`,
	trust:       events.Trust `wire:",optional"`,
}

DEFAULT_WATCH_OPTIONS :: Watch_Options {
	recursive   = true,
	debounce_ms = 200,
	trust       = .Owner,
}

// In the order of their names, which is the order they are published in.
@(private)
Change_Kind :: enum {
	Any,
	Create,
	Modify,
	Other,
	Remove,
	Rename,
}

@(private)
Change :: struct {
	kind: Change_Kind,
	path: string,
}

// The platform's report that it did not see everything.
@(private)
Watch_Failure :: distinct string

/*
What `watch_linux.odin`, `watch_darwin.odin` and `watch_windows.odin` each
provide, a `Watcher` and

	open_watcher   watches `root`, a canonical path, before it returns
	next_changes   waits for what the platform reports next, `wake_watcher`, or
	               the end of `timeout` (nil: for ever); what it returns is in
	               `context.temp_allocator`
	wake_watcher   from any thread, ends a wait of `next_changes`, now or its next
	close_watcher  once nothing waits
	canonical      an absolute path without links, in `context.temp_allocator`
*/
@(private)
Watch_Report :: union {
	Change,
	Watch_Failure,
}

@(private = "file")
Watch :: struct {
	name:      string,
	changed:   events.Topic,
	failed:    events.Topic,
	root:      string,
	glob:      Maybe(Glob),
	// The glob is matched with the path below the root, not the file's name.
	by_path:   bool,
	debounce:  time.Duration,
	trust:     events.Trust,
	publisher: Publisher,
	watcher:   ^Watcher,
	// Since the window opened.
	paths:     map[string]struct{},
	kinds:     bit_set[Change_Kind],
}

start_watch :: proc(
	name: string,
	options: Watch_Options,
	publisher: Publisher,
) -> (
	source: ^Source,
	problem: string,
) {
	watch := new(Watch)
	defer if source == nil {
		release_watch(watch, context.allocator)
	}
	watch.name = strings.clone(name)
	watch.trust = options.trust
	watch.publisher = publisher
	longest := u64(max(time.Duration) / time.Millisecond)
	watch.debounce = time.Duration(min(options.debounce_ms, longest)) * time.Millisecond
	if watch.changed, problem = source_topic("source", name, "changed"); problem != "" {
		return nil, problem
	}
	if watch.failed, problem = source_topic("source", name, "error"); problem != "" {
		return nil, problem
	}
	refused :: proc(name, what, problem: string) -> string {
		return fmt.tprintf("watch %s: %s: %s", events.quoted(name), what, problem)
	}
	root: string
	if root, problem = canonical(options.path); problem != "" {
		return nil, refused(name, options.path, problem)
	}
	watch.root = strings.clone(root)
	if pattern, given := options.glob.?; given {
		glob: Glob
		if glob, problem = parse_glob(pattern, context.temp_allocator); problem != "" {
			return nil, refused(name, "glob", problem)
		}
		watch.glob = wire.clone(glob)
		watch.by_path = strings.contains(pattern, "/")
	}
	if watch.watcher, problem = open_watcher(watch.root, options.recursive); problem != "" {
		return nil, refused(name, root, problem)
	}
	return launch({watch, run_watch, wake_watch, release_watch})
}

@(private = "file")
run_watch :: proc(data: rawptr, source: ^Source) -> (problem: string) {
	watch := (^Watch)(data)
	opened: Maybe(time.Tick)
	for !is_stopping(source) {
		free_all(context.temp_allocator)
		left: Maybe(time.Duration)
		if since, is_open := opened.?; is_open {
			left = watch.debounce - time.tick_since(since)
			if left.? <= 0 {
				if !publish_changes(watch) {
					return CLOSED
				}
				opened = nil
				continue
			}
		}
		reports: []Watch_Report
		if reports, problem = next_changes(watch.watcher, left); problem != "" {
			return fmt.tprintf("watch %s: %s", events.quoted(watch.name), problem)
		}
		for report in reports {
			switch r in report {
			case Change:
				if !is_reported(watch, r.path) {
					continue
				}
				if r.path not_in watch.paths {
					watch.paths[strings.clone(r.path)] = {}
				}
				watch.kinds += {r.kind}
				if opened == nil {
					opened = time.tick_now()
				}
			case Watch_Failure:
				payload := json.Object{{"error", string(r)}}
				event := events.New_Event {
					topic   = watch.failed,
					source  = watch.name,
					payload = payload,
					trust   = watch.trust,
				}
				if !watch.publisher.publish(watch.publisher.data, event) {
					return CLOSED
				}
			}
		}
	}
	return ""
}

@(private = "file")
is_reported :: proc(watch: ^Watch, path: string) -> bool {
	glob, only_some := watch.glob.?
	if !only_some {
		return true
	}
	if !watch.by_path {
		name := path[strings.last_index_any(path, SEPARATORS) + 1:]
		return name != "" && glob_matches(glob, name)
	}
	below := strings.trim_prefix(path, watch.root)
	if len(below) < len(path) {
		below = strings.trim_left(below, SEPARATORS)
	}
	when ODIN_OS == .Windows {
		below, _ = strings.replace_all(below, "\\", "/", context.temp_allocator)
	}
	return glob_matches(glob, below)
}

@(private)
SEPARATORS :: "/\\" when ODIN_OS == .Windows else "/"

@(private = "file")
publish_changes :: proc(watch: ^Watch) -> bool {
	paths, _ := slice.map_keys(watch.paths, context.temp_allocator)
	slice.sort(paths)
	named := make([]json.Value, len(paths), context.temp_allocator)
	for path, i in paths {
		named[i] = lossy(transmute([]byte)path)
	}
	kinds := make([dynamic]json.Value, context.temp_allocator)
	for kind in watch.kinds {
		context.allocator = context.temp_allocator
		append(&kinds, wire.encode(kind))
	}
	payload := json.Object{{"paths", json.Array(named)}, {"kinds", json.Array(kinds[:])}}
	event := events.New_Event {
		topic   = watch.changed,
		source  = watch.name,
		payload = payload,
		trust   = watch.trust,
	}
	taken := watch.publisher.publish(watch.publisher.data, event)
	for path in paths {
		delete(path)
	}
	clear(&watch.paths)
	watch.kinds = {}
	return taken
}

@(private = "file")
wake_watch :: proc(data: rawptr) {
	wake_watcher((^Watch)(data).watcher)
}

@(private = "file")
release_watch :: proc(data: rawptr, allocator: mem.Allocator) {
	context.allocator = allocator
	watch := (^Watch)(data)
	if watch.watcher != nil {
		close_watcher(watch.watcher)
	}
	for path in watch.paths {
		delete(path)
	}
	delete(watch.paths)
	if glob, given := watch.glob.?; given {
		wire.destroy(&glob)
	}
	delete(watch.root)
	delete(string(watch.changed))
	delete(string(watch.failed))
	delete(watch.name)
	free(watch)
}
