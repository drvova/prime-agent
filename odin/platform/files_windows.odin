package platform

import "core:os"
import "core:strings"
import win "core:sys/windows"
import "core:time"

// The one path of what `path` leads to, in the form other programs take where one
// names it.
canonical_path :: proc(
	path: string,
	allocator := context.allocator,
) -> (
	canonical: string,
	err: os.Error,
) {
	file := win.CreateFileW(
		win.utf8_to_wstring(path, context.temp_allocator),
		0,
		win.FILE_SHARE_READ | win.FILE_SHARE_WRITE | win.FILE_SHARE_DELETE,
		nil,
		win.OPEN_EXISTING,
		win.FILE_FLAG_BACKUP_SEMANTICS,
		nil,
	)
	if file == win.INVALID_HANDLE_VALUE {
		return "", last_error()
	}
	defer win.CloseHandle(file)
	size := win.GetFinalPathNameByHandleW(file, nil, 0, 0)
	units := make([]u16, size, context.temp_allocator)
	written := win.GetFinalPathNameByHandleW(file, cstring16(raw_data(units)), size, 0)
	if written == 0 || written >= size {
		return "", last_error()
	}
	verbatim, _ := win.utf16_to_utf8(units[:written], context.temp_allocator)
	if plain, has_plain := plain_windows_path(verbatim, allocator); has_plain {
		return plain, nil
	}
	return strings.clone(verbatim, allocator), nil
}

@(private)
last_error :: proc() -> os.Error {
	switch code := win.GetLastError(); code {
	case win.ERROR_FILE_NOT_FOUND, win.ERROR_PATH_NOT_FOUND:
		return .Not_Exist
	case win.ERROR_ACCESS_DENIED:
		return .Permission_Denied
	case:
		return os.Platform_Error(code)
	}
}

// Puts `from` in the place of `to`. Another process that has the file open refuses
// it for a moment.
rename_onto :: proc(from, to: string) -> (err: os.Error) {
	for attempt in 1 ..= 5 {
		err = os.rename(from, to)
		// A sharing violation is a refused permission to `core:os`.
		if code, _ := err.(os.Platform_Error); err != .Permission_Denied && code != .LOCK_VIOLATION {
			break
		}
		if attempt < 5 {
			time.sleep(time.Duration(attempt) * 10 * time.Millisecond)
		}
	}
	return err
}

@(private)
sync_directory :: proc(path: string) -> os.Error {
	return nil
}

// A pipe is no file.
file_identity :: proc(path: string) -> (identity: File_Identity, ok: bool) {
	return {}, false
}
