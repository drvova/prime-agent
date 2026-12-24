#+private
package sources

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"
import "core:time"

/*
inotify watches one folder at a time, so a watch of a tree is one on each folder
in it. A folder made later is watched as it appears and read right after, so that
what was put in it before the watch is reported all the same. Links to folders
are followed.
*/
Watcher :: struct {
	inotify:   linux.Fd,
	// Written to, the pipe ends a wait.
	woken:     [2]linux.Fd,
	recursive: bool,
	root:      linux.Wd,
	// The path of each watch. A folder reached by two ways has one, by the first.
	folders:   map[linux.Wd]string,
	allocator: mem.Allocator,
	buffer:    [32 * 1024]byte `align:"8"`,
}

@(private = "file")
CHANGES :: linux.Inotify_Event_Mask {
	.ATTRIB,
	.CREATE,
	.DELETE,
	.MODIFY,
	.MOVED_FROM,
	.MOVED_TO,
	// A folder two paths lead to keeps what each asked for.
	.MASK_ADD,
}

open_watcher :: proc(root: string, recursive: bool) -> (watcher: ^Watcher, problem: string) {
	watcher = new(Watcher)
	watcher.allocator = context.allocator
	watcher.recursive = recursive
	watcher.inotify = -1
	watcher.woken = {-1, -1}
	defer if problem != "" {
		close_watcher(watcher)
		watcher = nil
	}
	errno: linux.Errno
	if watcher.inotify, errno = linux.inotify_init1({.NONBLOCK, .CLOEXEC}); errno != .NONE {
		return watcher, watch_error_text(errno)
	}
	if errno = linux.pipe2(&watcher.woken, {.NONBLOCK, .CLOEXEC}); errno != .NONE {
		return watcher, watch_error_text(errno)
	}
	path := strings.clone_to_cstring(root, context.temp_allocator)
	watcher.root, errno = linux.inotify_add_watch(
		watcher.inotify,
		path,
		CHANGES + {.DELETE_SELF, .MOVE_SELF},
	)
	if errno != .NONE {
		return watcher, watch_error_text(errno)
	}
	watcher.folders[watcher.root] = strings.clone(root)
	if recursive {
		problem = watch_subfolders(watcher, root, nil)
	}
	return watcher, problem
}

next_changes :: proc(
	watcher: ^Watcher,
	timeout: Maybe(time.Duration),
) -> (
	reports: []Watch_Report,
	problem: string,
) {
	waits := [2]linux.Poll_Fd {
		{fd = watcher.inotify, events = {.IN}},
		{fd = watcher.woken[0], events = {.IN}},
	}
	milliseconds: i32 = -1
	if left, bounded := timeout.?; bounded {
		milliseconds = i32(min(left / time.Millisecond + 1, 1_000_000))
	}
	if _, errno := linux.poll(waits[:], milliseconds); errno != .NONE && errno != .EINTR {
		return nil, watch_error_text(errno)
	}
	if .IN in waits[1].revents {
		linux.read(watcher.woken[0], watcher.buffer[:])
	}
	found := make([dynamic]Watch_Report, context.temp_allocator)
	size, errno := linux.read(watcher.inotify, watcher.buffer[:])
	if errno != .NONE && errno != .EAGAIN && errno != .EINTR {
		return nil, watch_error_text(errno)
	}
	for at := 0; at < size; {
		event := (^linux.Inotify_Event)(&watcher.buffer[at])
		name := watcher.buffer[at + size_of(linux.Inotify_Event):][:event.len]
		at += size_of(linux.Inotify_Event) + int(event.len)
		report_event(watcher, event^, string(cstring(raw_data(name))), &found)
	}
	return found[:], ""
}

wake_watcher :: proc(watcher: ^Watcher) {
	// A full pipe wakes as well.
	linux.write(watcher.woken[1], {0})
}

close_watcher :: proc(watcher: ^Watcher) {
	for fd in ([3]linux.Fd{watcher.inotify, watcher.woken[0], watcher.woken[1]}) {
		if fd >= 0 {
			linux.close(fd)
		}
	}
	for _, folder in watcher.folders {
		delete(folder, watcher.allocator)
	}
	delete(watcher.folders)
	free(watcher, watcher.allocator)
}

@(private = "file")
report_event :: proc(
	watcher: ^Watcher,
	event: linux.Inotify_Event,
	name: string,
	found: ^[dynamic]Watch_Report,
) {
	if .Q_OVERFLOW in event.mask {
		append(found, Watch_Failure("changes came faster than they were read, and some are lost"))
		return
	}
	folder, is_watched := watcher.folders[event.wd]
	if !is_watched {
		return
	}
	if .IGNORED in event.mask {
		delete_key(&watcher.folders, event.wd)
		delete(folder, watcher.allocator)
		if event.wd == watcher.root {
			append(found, Watch_Failure("the watched path is gone, and nothing more is reported"))
		}
		return
	}
	path := name == "" ? folder : child_of(folder, name)
	path = strings.clone(path, context.temp_allocator)
	KINDS := [?]struct {
		bit:  linux.Inotify_Event_Bits,
		kind: Change_Kind,
	} {
		{.MOVED_FROM, .Rename},
		{.MOVED_TO, .Rename},
		{.MOVE_SELF, .Rename},
		{.CREATE, .Create},
		{.DELETE, .Remove},
		{.DELETE_SELF, .Remove},
		{.MODIFY, .Modify},
		{.ATTRIB, .Modify},
	}
	for entry in KINDS {
		if entry.bit in event.mask {
			append(found, Change{entry.kind, path})
		}
	}
	if !watcher.recursive || .ISDIR not_in event.mask {
		return
	}
	switch {
	case .MOVED_FROM in event.mask:
		forget(watcher, path)
	case .MOVED_TO in event.mask:
		watch_folder(watcher, path, nil, found)
	case .CREATE in event.mask:
		watch_folder(watcher, path, found, found)
	}
}

@(private = "file")
child_of :: proc(folder, name: string) -> string {
	separator := strings.has_suffix(folder, "/") ? "" : "/"
	return strings.concatenate({folder, separator, name}, context.temp_allocator)
}

// Watches the folder and all below it. What it holds is reported to `made`
// unless that is nil, and a folder that cannot be watched to `failed`.
@(private = "file")
watch_folder :: proc(watcher: ^Watcher, path: string, made, failed: ^[dynamic]Watch_Report) {
	problem := add_folder(watcher, path, made)
	if problem != "" {
		append(failed, Watch_Failure(problem))
	}
}

@(private = "file")
add_folder :: proc(
	watcher: ^Watcher,
	path: string,
	made: ^[dynamic]Watch_Report,
) -> (
	problem: string,
) {
	watch, errno := linux.inotify_add_watch(
		watcher.inotify,
		strings.clone_to_cstring(path, context.temp_allocator),
		CHANGES + {.ONLYDIR},
	)
	#partial switch errno {
	case .NONE:
	case .ENOENT, .ENOTDIR, .ELOOP:
		// Gone already, or a link to something else.
		return ""
	case:
		return fmt.tprintf("%s: %s", path, watch_error_text(errno))
	}
	if watch in watcher.folders {
		// Reached another way, by a link or a report that came late; a link to a
		// folder above ends here too.
		return ""
	}
	watcher.folders[watch] = strings.clone(path, watcher.allocator)
	return watch_subfolders(watcher, path, made)
}

@(private = "file")
watch_subfolders :: proc(
	watcher: ^Watcher,
	path: string,
	made: ^[dynamic]Watch_Report,
) -> (
	problem: string,
) {
	folder, errno := linux.open(
		strings.clone_to_cstring(path, context.temp_allocator),
		{.DIRECTORY, .CLOEXEC},
	)
	#partial switch errno {
	case .NONE:
	case .ENOENT, .ENOTDIR:
		return ""
	case:
		return fmt.tprintf("%s: %s", path, watch_error_text(errno))
	}
	// Named first and entered after, so that a deep tree holds one folder open.
	subfolders := make([dynamic]string, context.temp_allocator)
	entries := make([]byte, 16 * 1024, context.temp_allocator)
	for {
		size: int
		if size, errno = linux.getdents(folder, entries); errno != .NONE || size == 0 {
			break
		}
		offset := 0
		for entry in linux.dirent_iterate_buf(entries[:size], &offset) {
			name := linux.dirent_name(entry)
			if name == "." || name == ".." {
				continue
			}
			child := child_of(path, name)
			if made != nil {
				append(made, Change{.Create, child})
			}
			if entry.type == .DIR || entry.type == .LNK || entry.type == .UNKNOWN {
				append(&subfolders, child)
			}
		}
	}
	linux.close(folder)
	if errno != .NONE && errno != .ENOENT {
		return fmt.tprintf("%s: %s", path, watch_error_text(errno))
	}
	for subfolder in subfolders {
		if problem = add_folder(watcher, subfolder, made); problem != "" {
			return problem
		}
	}
	return ""
}

// Ends the watches of a folder that left the tree and of all below it.
@(private = "file")
forget :: proc(watcher: ^Watcher, path: string) {
	below := strings.concatenate({path, "/"}, context.temp_allocator)
	gone := make([dynamic]linux.Wd, context.temp_allocator)
	for watch, folder in watcher.folders {
		if folder == path || strings.has_prefix(folder, below) {
			append(&gone, watch)
		}
	}
	for watch in gone {
		linux.inotify_rm_watch(watcher.inotify, watch)
		_, folder := delete_key(&watcher.folders, watch)
		delete(folder, watcher.allocator)
	}
}

@(private = "file")
watch_error_text :: proc(errno: linux.Errno) -> string {
	if errno == .ENOSPC {
		return "the system's limit of file watches is reached (fs.inotify.max_user_watches)"
	}
	return error_text(posix.Errno(errno))
}
