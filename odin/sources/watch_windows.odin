#+private
package sources

import "core:fmt"
import "core:mem"
import "core:strings"
import win32 "core:sys/windows"
import "core:time"

// One read of a folder's changes is always waiting, filling `buffer`. A single
// file is watched as its folder, reporting only the file.
Watcher :: struct {
	folder:     win32.HANDLE,
	stopped:    win32.HANDLE,
	overlapped: win32.OVERLAPPED,
	reading:    bool,
	recursive:  bool,
	path:       string,
	only:       string,
	allocator:  mem.Allocator,
	buffer:     [16 * 1024]byte `align:"8"`,
}

open_watcher :: proc(root: string, recursive: bool) -> (watcher: ^Watcher, problem: string) {
	watcher = new(Watcher)
	watcher.allocator = context.allocator
	watcher.recursive = recursive
	watcher.folder = win32.INVALID_HANDLE_VALUE
	defer if problem != "" {
		close_watcher(watcher)
		watcher = nil
	}
	folder := root
	attributes := win32.GetFileAttributesW(win32.utf8_to_wstring(root, context.temp_allocator))
	if attributes != win32.INVALID_FILE_ATTRIBUTES &&
	   attributes & win32.FILE_ATTRIBUTE_DIRECTORY == 0 {
		folder = root[:strings.last_index_byte(root, '\\') + 1]
		watcher.only = strings.clone(root)
		watcher.recursive = false
	}
	watcher.path = strings.clone(folder)
	watcher.stopped = win32.CreateEventW(nil, false, false, nil)
	watcher.overlapped.hEvent = win32.CreateEventW(nil, true, false, nil)
	watcher.folder = win32.CreateFileW(
		win32.utf8_to_wstring(folder, context.temp_allocator),
		win32.FILE_LIST_DIRECTORY,
		win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE | win32.FILE_SHARE_DELETE,
		nil,
		win32.OPEN_EXISTING,
		win32.FILE_FLAG_BACKUP_SEMANTICS | win32.FILE_FLAG_OVERLAPPED,
		nil,
	)
	if watcher.stopped == nil ||
	   watcher.overlapped.hEvent == nil ||
	   watcher.folder == win32.INVALID_HANDLE_VALUE ||
	   !read_changes(watcher) {
		return watcher, last_error_text()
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
	milliseconds := win32.INFINITE
	if left, bounded := timeout.?; bounded {
		milliseconds = win32.DWORD(min(left / time.Millisecond + 1, 1_000_000))
	}
	// Once the folder is gone, only the end of the watch is waited for.
	handles := [2]win32.HANDLE{watcher.stopped, watcher.overlapped.hEvent}
	count: win32.DWORD = watcher.reading ? 2 : 1
	switch win32.WaitForMultipleObjects(count, &handles[0], false, milliseconds) {
	case win32.WAIT_OBJECT_0, win32.WAIT_TIMEOUT:
		return nil, ""
	case win32.WAIT_OBJECT_0 + 1:
	case:
		return nil, last_error_text()
	}
	found := make([dynamic]Watch_Report, context.temp_allocator)
	size: win32.DWORD
	watcher.reading = false
	if !win32.GetOverlappedResult(watcher.folder, &watcher.overlapped, &size, false) {
		append(&found, Watch_Failure(fmt.tprintf("nothing more is reported: %s", last_error_text())))
		return found[:], ""
	}
	if size == 0 {
		append(
			&found,
			Watch_Failure("changes came faster than they were read, and some are lost"),
		)
	}
	for at := 0; at < int(size); {
		entry := (^win32.FILE_NOTIFY_INFORMATION)(&watcher.buffer[at])
		name, _ := win32.utf16_to_utf8(
			([^]u16)(&entry.FileName)[:entry.FileNameLength / 2],
			context.temp_allocator,
		)
		separator := strings.has_suffix(watcher.path, "\\") ? "" : "\\"
		path := strings.concatenate({watcher.path, separator, name}, context.temp_allocator)
		kind: Change_Kind
		switch entry.Action {
		case win32.FILE_ACTION_ADDED:
			kind = .Create
		case win32.FILE_ACTION_REMOVED:
			kind = .Remove
		case win32.FILE_ACTION_MODIFIED:
			kind = .Modify
		case win32.FILE_ACTION_RENAMED_OLD_NAME, win32.FILE_ACTION_RENAMED_NEW_NAME:
			kind = .Rename
		}
		if watcher.only == "" || watcher.only == path {
			append(&found, Change{kind, path})
		}
		if entry.NextEntryOffset == 0 {
			break
		}
		at += int(entry.NextEntryOffset)
	}
	if !read_changes(watcher) {
		append(&found, Watch_Failure(fmt.tprintf("nothing more is reported: %s", last_error_text())))
	}
	return found[:], ""
}

wake_watcher :: proc(watcher: ^Watcher) {
	win32.SetEvent(watcher.stopped)
}

close_watcher :: proc(watcher: ^Watcher) {
	if watcher.reading {
		// The system writes to the buffer until the read it cancels has ended.
		win32.CancelIoEx(watcher.folder, &watcher.overlapped)
		size: win32.DWORD
		win32.GetOverlappedResult(watcher.folder, &watcher.overlapped, &size, true)
	}
	if watcher.folder != win32.INVALID_HANDLE_VALUE {
		win32.CloseHandle(watcher.folder)
	}
	for event in ([2]win32.HANDLE{watcher.stopped, watcher.overlapped.hEvent}) {
		if event != nil {
			win32.CloseHandle(event)
		}
	}
	delete(watcher.path, watcher.allocator)
	delete(watcher.only, watcher.allocator)
	free(watcher, watcher.allocator)
}

@(private = "file")
read_changes :: proc(watcher: ^Watcher) -> bool {
	watcher.overlapped = {
		hEvent = watcher.overlapped.hEvent,
	}
	watcher.reading = bool(
		win32.ReadDirectoryChangesW(
			watcher.folder,
			&watcher.buffer[0],
			len(watcher.buffer),
			win32.BOOL(watcher.recursive),
			win32.FILE_NOTIFY_CHANGE_FILE_NAME |
			win32.FILE_NOTIFY_CHANGE_DIR_NAME |
			win32.FILE_NOTIFY_CHANGE_ATTRIBUTES |
			win32.FILE_NOTIFY_CHANGE_SIZE |
			win32.FILE_NOTIFY_CHANGE_LAST_WRITE |
			win32.FILE_NOTIFY_CHANGE_CREATION |
			win32.FILE_NOTIFY_CHANGE_SECURITY,
			nil,
			&watcher.overlapped,
			nil,
		),
	)
	return watcher.reading
}

// Links are followed, and the `\\?\` the system answers with is dropped.
canonical :: proc(path: string) -> (absolute: string, problem: string) {
	file := win32.CreateFileW(
		win32.utf8_to_wstring(path, context.temp_allocator),
		0,
		win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE | win32.FILE_SHARE_DELETE,
		nil,
		win32.OPEN_EXISTING,
		win32.FILE_FLAG_BACKUP_SEMANTICS,
		nil,
	)
	if file == win32.INVALID_HANDLE_VALUE {
		return "", last_error_text()
	}
	defer win32.CloseHandle(file)
	size := win32.GetFinalPathNameByHandleW(file, nil, 0, 0)
	buffer := make([]u16, size, context.temp_allocator)
	written := win32.GetFinalPathNameByHandleW(file, cstring16(raw_data(buffer)), size, 0)
	if written == 0 || written >= size {
		return "", last_error_text()
	}
	absolute, _ = win32.utf16_to_utf8(buffer[:written], context.temp_allocator)
	if strings.has_prefix(absolute, `\\?\UNC\`) {
		return strings.concatenate({`\\`, absolute[8:]}, context.temp_allocator), ""
	}
	return strings.trim_prefix(absolute, `\\?\`), ""
}

@(private = "file")
last_error_text :: proc() -> string {
	return fmt.tprintf("%v", win32.System_Error(win32.GetLastError()))
}
