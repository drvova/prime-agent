#+build linux, darwin, freebsd, openbsd, netbsd
package platform

import "core:os"
import "core:strings"
import "core:sys/posix"

// The one path of what `path` leads to.
canonical_path :: proc(path: string, allocator := context.allocator) -> (string, os.Error) {
	return os.get_absolute_path(path, allocator)
}

// Puts `from` in the place of `to`.
rename_onto :: proc(from, to: string) -> os.Error {
	return os.rename(from, to)
}

@(private)
sync_directory :: proc(path: string) -> os.Error {
	directory := os.open(path) or_return
	defer os.close(directory)
	return os.sync(directory)
}

// Of what is at `path` itself, a link not followed.
file_identity :: proc(path: string) -> (identity: File_Identity, ok: bool) {
	info: posix.stat_t
	name := strings.clone_to_cstring(path, context.temp_allocator)
	(posix.lstat(name, &info) == .OK) or_return
	return {u64(info.st_dev), u64(info.st_ino)}, true
}
