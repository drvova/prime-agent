#+build linux, darwin, freebsd, openbsd, netbsd
#+private
package telemetry

import "core:os"
import "core:strings"
import "core:sys/posix"

// The C library the process runs on, and its version when it is glibc.
c_library :: proc() -> (family, version: string) {
	when ODIN_OS == .Linux {
		// Only glibc has this procedure.
		symbol := posix.dlsym(nil, "gnu_get_libc_version")
		if symbol == nil {
			return "musl", UNKNOWN
		}
		return "glibc", string((proc "c" () -> cstring)(symbol)())
	} else {
		return "none", UNKNOWN
	}
}

// The kernel's release, allocated in `context.temp_allocator`.
system_release :: proc() -> string {
	name: posix.utsname
	if posix.uname(&name) < 0 {
		return ""
	}
	return strings.clone(string(cstring(raw_data(name.release[:]))), context.temp_allocator)
}

rename_onto :: proc(from, to: string) -> os.Error {
	return os.rename(from, to)
}
