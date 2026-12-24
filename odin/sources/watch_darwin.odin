#+private
package sources

import "base:runtime"
import "core:c"
import "core:mem"
import "core:strings"
import "core:sync"
import CF "core:sys/darwin/CoreFoundation"
import FS "core:sys/darwin/FSEvents"
import "core:time"

foreign import system "system:System"

@(default_calling_convention = "c")
foreign system {
	dispatch_sync_f :: proc(queue: CF.dispatch_queue_t, data: rawptr, work: proc "c" (rawptr)) ---
}

// FSEvents reports a whole tree, on a queue of its own; what it reports waits in
// `inbox` until it is asked for.
Watcher :: struct {
	stream:    FS.EventStreamRef,
	queue:     CF.dispatch_queue_t,
	root:      string,
	recursive: bool,
	allocator: mem.Allocator,
	mutex:     sync.Mutex,
	changed:   sync.Cond,
	woken:     bool,
	inbox:     [dynamic]Watch_Report,
}

open_watcher :: proc(root: string, recursive: bool) -> (watcher: ^Watcher, problem: string) {
	watcher = new(Watcher)
	watcher.allocator = context.allocator
	watcher.root = strings.clone(root)
	watcher.recursive = recursive
	watcher.inbox.allocator = context.allocator
	defer if problem != "" {
		close_watcher(watcher)
		watcher = nil
	}
	path := rawptr(
		CF.StringCreateWithCString(
			nil,
			strings.clone_to_cstring(root, context.temp_allocator),
			CF.StringEncoding(CF.StringBuiltInEncodings.UTF8),
		),
	)
	if path == nil {
		return watcher, "its name is not UTF-8"
	}
	defer CF.Release(CF.TypeRef(path))
	paths := CF.ArrayCreate(nil, &path, 1, &CF.kTypeArrayCallBacks)
	defer CF.Release(CF.TypeRef(paths))
	information := FS.EventStreamContext {
		info = watcher,
	}
	watcher.stream = FS.EventStreamCreate(
		nil,
		report_events,
		&information,
		paths,
		FS.EventStreamEventIdSinceNow,
		0,
		{.FileEvents, .NoDefer},
	)
	if watcher.stream == nil {
		return watcher, "the system's file events are not available"
	}
	watcher.queue = CF.dispatch_queue_create("prime-agent.watch", nil)
	FS.EventStreamSetDispatchQueue(watcher.stream, watcher.queue)
	if !FS.EventStreamStart(watcher.stream) {
		return watcher, "the system's file events did not start"
	}
	return watcher, ""
}

next_changes :: proc(
	watcher: ^Watcher,
	timeout: Maybe(time.Duration),
) -> (
	reports: []Watch_Report,
	problem: string,
) {
	since := time.tick_now()
	sync.guard(&watcher.mutex)
	for !watcher.woken && len(watcher.inbox) == 0 {
		if whole, bounded := timeout.?; bounded {
			left := whole - time.tick_since(since)
			if left <= 0 {
				break
			}
			sync.cond_wait_with_timeout(&watcher.changed, &watcher.mutex, left)
		} else {
			sync.cond_wait(&watcher.changed, &watcher.mutex)
		}
	}
	watcher.woken = false
	reports = make([]Watch_Report, len(watcher.inbox), context.temp_allocator)
	for report, i in watcher.inbox {
		reports[i] = report
		if change, is_change := report.(Change); is_change {
			reports[i] = Change{change.kind, strings.clone(change.path, context.temp_allocator)}
			delete(change.path, watcher.allocator)
		}
	}
	clear(&watcher.inbox)
	return reports, ""
}

wake_watcher :: proc(watcher: ^Watcher) {
	sync.guard(&watcher.mutex)
	watcher.woken = true
	sync.cond_signal(&watcher.changed)
}

close_watcher :: proc(watcher: ^Watcher) {
	if watcher.stream != nil {
		FS.EventStreamStop(watcher.stream)
		FS.EventStreamInvalidate(watcher.stream)
		FS.EventStreamRelease(watcher.stream)
	}
	if watcher.queue != nil {
		// A report that was under way still uses the watcher.
		dispatch_sync_f(watcher.queue, nil, proc "c" (_: rawptr) {})
		CF.dispatch_release({_dq = watcher.queue})
	}
	for report in watcher.inbox {
		if change, is_change := report.(Change); is_change {
			delete(change.path, watcher.allocator)
		}
	}
	delete(watcher.inbox)
	delete(watcher.root, watcher.allocator)
	free(watcher, watcher.allocator)
}

@(private = "file")
report_events :: proc "c" (
	stream: FS.ConstFSEventStreamRef,
	info: rawptr,
	count: c.size_t,
	event_paths: rawptr,
	event_flags: ^FS.EventStreamEventFlags,
	event_ids: ^FS.EventStreamEventId,
) {
	watcher := (^Watcher)(info)
	context = runtime.default_context()
	context.allocator = watcher.allocator
	KINDS := [?]struct {
		flag: FS.EventStreamEventFlag,
		kind: Change_Kind,
	} {
		{.RootChanged, .Rename},
		{.Mount, .Create},
		{.Unmount, .Remove},
		{.ItemCreated, .Create},
		{.ItemRemoved, .Remove},
		{.ItemRenamed, .Rename},
		{.ItemInodeMetaMod, .Modify},
		{.ItemFinderInfoMod, .Modify},
		{.ItemChangeOwner, .Modify},
		{.ItemXattrMod, .Modify},
		{.ItemModified, .Modify},
	}
	sync.guard(&watcher.mutex)
	for i in 0 ..< count {
		flags := ([^]FS.EventStreamEventFlags)(event_flags)[i]
		if .HistoryDone in flags {
			continue
		}
		if .MustScanSubDirs in flags {
			append(
				&watcher.inbox,
				Watch_Failure("changes came faster than they were read, and some are lost"),
			)
		}
		path := string(([^]cstring)(event_paths)[i])
		parent := path[:max(0, strings.last_index_byte(path, '/'))]
		if !watcher.recursive && path != watcher.root && parent != watcher.root {
			continue
		}
		for entry in KINDS {
			if entry.flag in flags {
				append(&watcher.inbox, Change{entry.kind, strings.clone(path)})
			}
		}
	}
	sync.cond_signal(&watcher.changed)
}
