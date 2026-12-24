package platform

import "core:fmt"
import win "core:sys/windows"

foreign import kernel32 "system:Kernel32.lib"

@(default_calling_convention = "system", private = "file")
foreign kernel32 {
	QueryFullProcessImageNameW :: proc(process: win.HANDLE, flags: win.DWORD, name: [^]u16, size: ^win.DWORD) -> win.BOOL ---
}

@(private = "file")
NO_GROUP :: "suspend to background requires a POSIX process group"

// Tells a process from a later one with its number: when it was made, in ticks of
// 100 ns since 1601, as `win:<ticks>`. False for a process that is gone.
process_start_id :: proc(
	pid: u32,
	allocator := context.allocator,
) -> (
	id: string,
	ok: bool,
) {
	process := opened(pid) or_return
	defer win.CloseHandle(process)
	made, ended, in_kernel, in_user: win.FILETIME
	bool(win.GetProcessTimes(process, &made, &ended, &in_kernel, &in_user)) or_return
	ticks := u64(made.dwHighDateTime) << 32 | u64(made.dwLowDateTime)
	return fmt.aprintf("win:%d", ticks, allocator = allocator), true
}

@(private = "file")
opened :: proc(pid: u32) -> (process: win.HANDLE, ok: bool) {
	(pid != 0) or_return
	process = win.OpenProcess(win.PROCESS_QUERY_LIMITED_INFORMATION, false, pid)
	return process, process != nil
}

// Whether the process runs. One this user may not ask about does: whoever waits for
// it to end must not take it for gone.
is_process_alive :: proc(pid: u32) -> (is_alive: bool, problem: string) {
	STILL_ACTIVE :: 259
	process, is_open := opened(pid)
	if !is_open {
		return pid != 0 && win.GetLastError() == win.ERROR_ACCESS_DENIED, ""
	}
	defer win.CloseHandle(process)
	code: win.DWORD
	return bool(win.GetExitCodeProcess(process, &code)) && code == STILL_ACTIVE, ""
}

process_executable_path :: proc(
	pid: u32,
	allocator := context.allocator,
) -> (
	path: string,
	ok: bool,
) {
	process := opened(pid) or_return
	defer win.CloseHandle(process)
	units: [1024]u16
	count := win.DWORD(len(units))
	bool(QueryFullProcessImageNameW(process, 0, raw_data(units[:]), &count)) or_return
	text, err := win.utf16_to_utf8(units[:count], allocator)
	return text, err == nil
}

// A process whose rights cannot be read counts as having none.
process_elevation :: proc() -> Elevation {
	token: win.HANDLE
	if !win.OpenProcessToken(win.GetCurrentProcess(), win.TOKEN_QUERY, &token) {
		return .Standard
	}
	defer win.CloseHandle(token)
	is_elevated, size: win.DWORD
	is_read := win.GetTokenInformation(
		token,
		.TokenElevation,
		&is_elevated,
		size_of(is_elevated),
		&size,
	)
	return .Elevated if is_read && is_elevated != 0 else .Standard
}

stop_own_process_group :: proc() -> (problem: string) {
	return NO_GROUP
}

begin_interrupt_shield :: proc() -> (problem: string) {
	return NO_GROUP
}

end_interrupt_shield :: proc() -> (problem: string) {
	return NO_GROUP
}

// Not told here: no clock is shown on Windows.
local_time :: proc(unix_ms: i64) -> (local: Local_Time, ok: bool) {
	return {}, false
}

share_thread_heaps :: proc() {}

release_freed_memory :: proc() {}
