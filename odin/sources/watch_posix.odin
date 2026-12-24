#+private
#+build linux, darwin
package sources

import "core:c/libc"
import "core:strings"
import "core:sys/posix"

canonical :: proc(path: string) -> (absolute: string, problem: string) {
	resolved := posix.realpath(strings.clone_to_cstring(path, context.temp_allocator))
	if resolved == nil {
		return "", error_text(posix.errno())
	}
	defer libc.free(rawptr(resolved))
	return strings.clone(string(resolved), context.temp_allocator), ""
}

error_text :: proc(errno: posix.Errno) -> string {
	return strings.clone(string(posix.strerror(errno)), context.temp_allocator)
}
