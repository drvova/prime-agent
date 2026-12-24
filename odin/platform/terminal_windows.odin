package platform

import "base:runtime"
import "core:os"
import "core:strings"
import win "core:sys/windows"
import "core:time"

// The console's mode for output before `prepare_console` changed it.
@(private = "file")
original_mode: Maybe(win.DWORD)

@(private = "file")
console_mode :: proc(which: win.DWORD) -> (console: win.HANDLE, mode: win.DWORD, ok: bool) {
	console = win.GetStdHandle(which)
	ok = bool(win.GetConsoleMode(console, &mode))
	return
}

// Has the console act on the escape sequences written to it. Output that goes
// elsewhere is left alone, and so are the code pages, which others at the console
// share. Called by one thread, as the terminal is first used.
prepare_console :: proc() {
	console, mode, is_console := console_mode(win.STD_OUTPUT_HANDLE)
	if !is_console {
		return
	}
	if original_mode == nil {
		original_mode = mode
	}
	win.SetConsoleMode(console, mode | win.ENABLE_VIRTUAL_TERMINAL_PROCESSING)
}

// Undoes what `prepare_console` did and nothing else.
restore_console :: proc() {
	original, was_prepared := original_mode.?
	if !was_prepared || original & win.ENABLE_VIRTUAL_TERMINAL_PROCESSING != 0 {
		return
	}
	if console, mode, is_console := console_mode(win.STD_OUTPUT_HANDLE); is_console {
		win.SetConsoleMode(console, mode &~ win.ENABLE_VIRTUAL_TERMINAL_PROCESSING)
	}
}

// Whether the input is a terminal no key can be read from: the pipe that Git Bash's
// own window gives a program. It counts as a terminal but is no console.
is_input_unreadable :: proc() -> bool {
	_, _, is_console := console_mode(win.STD_INPUT_HANDLE)
	return !is_console && is_msys_pipe(win.GetStdHandle(win.STD_INPUT_HANDLE))
}

// Such a pipe is told by its name alone: `\msys-...-pty0-from-master`.
@(private = "file")
is_msys_pipe :: proc(handle: win.HANDLE) -> bool {
	Name :: struct {
		size:  win.DWORD,
		units: [win.MAX_PATH]u16,
	}
	name: Name
	if win.GetFileType(handle) != win.FILE_TYPE_PIPE ||
	   !win.GetFileInformationByHandleEx(handle, .FileNameInfo, &name, size_of(name)) {
		return false
	}
	units := name.units[:min(int(name.size) / 2, len(name.units))]
	text, _ := win.utf16_to_utf8(units, context.temp_allocator)
	return(
		(strings.contains(text, "msys-") || strings.contains(text, "cygwin-")) &&
		strings.contains(text, "-pty") \
	)
}

// No terminal here stops its output or is left without its line editing.

restart_output :: proc() {}

repair_terminal :: proc() -> Terminal_Repair {
	return .Unavailable
}

// Fails when another program holds the clipboard for longer than a moment. What it
// gives is freed with `destroy_clipboard_image`.
clipboard_image :: proc(
	allocator := context.allocator,
) -> (
	image: Clipboard_Image,
	err: os.Error,
) {
	png := win.RegisterClipboardFormatW("PNG")
	open_clipboard() or_return
	defer win.CloseClipboard()
	if png != 0 {
		image.png = clipboard_bytes(png, allocator)
	}
	if image.png == nil {
		image.bitmap_v5 = clipboard_bytes(win.CF_DIBV5, allocator)
		image.bitmap = clipboard_bytes(win.CF_DIB, allocator)
	}
	image.files = clipboard_files(allocator)
	return image, nil
}

// Fails as `clipboard_image` does.
clipboard_text :: proc(
	allocator := context.allocator,
) -> (
	text: string,
	has_text: bool,
	err: os.Error,
) {
	open_clipboard() or_return
	defer win.CloseClipboard()
	bytes := clipboard_bytes(win.CF_UNICODETEXT, context.temp_allocator)
	if bytes == nil {
		return "", false, nil
	}
	units := make([dynamic]u16, 0, len(bytes) / 2, context.temp_allocator)
	for i := 0; i + 1 < len(bytes); i += 2 {
		unit := u16(bytes[i]) | u16(bytes[i + 1]) << 8
		if unit == 0 {
			break
		}
		append(&units, unit)
	}
	text = win.utf16_to_utf8(units[:], allocator) or_return
	return text, true, nil
}

@(private = "file")
open_clipboard :: proc() -> os.Error {
	ATTEMPTS :: 10
	for attempt in 1 ..= ATTEMPTS {
		if win.OpenClipboard(nil) {
			return nil
		}
		if attempt < ATTEMPTS {
			time.sleep(20 * time.Millisecond)
		}
	}
	return last_error()
}

// A copy of what the open clipboard has in `format`, or nil.
@(private = "file")
clipboard_bytes :: proc(format: win.UINT, allocator: runtime.Allocator) -> []byte {
	if !win.IsClipboardFormatAvailable(format) {
		return nil
	}
	// The clipboard's own: locked and read, never freed.
	block := win.HGLOBAL(win.GetClipboardData(format))
	if block == nil {
		return nil
	}
	data := win.GlobalLock(block)
	if data == nil {
		return nil
	}
	defer win.GlobalUnlock(block)
	size := int(win.GlobalSize(win.LPVOID(block)))
	if size == 0 {
		return nil
	}
	bytes := make([]byte, size, allocator)
	copy(bytes, ([^]byte)(data)[:size])
	return bytes
}

@(private = "file")
clipboard_files :: proc(allocator: runtime.Allocator) -> []string {
	COUNT :: 0xffff_ffff
	if !win.IsClipboardFormatAvailable(win.CF_HDROP) {
		return nil
	}
	dropped := win.HDROP(win.GetClipboardData(win.CF_HDROP))
	if dropped == nil {
		return nil
	}
	files := make([dynamic]string, allocator)
	for index in 0 ..< win.DragQueryFileW(dropped, COUNT, nil, 0) {
		size := win.DragQueryFileW(dropped, index, nil, 0) + 1
		units := make([]u16, size, context.temp_allocator)
		written := win.DragQueryFileW(dropped, index, raw_data(units), size)
		if written > 0 {
			path, _ := win.utf16_to_utf8(units[:written], allocator)
			append(&files, path)
		}
	}
	return files[:]
}
