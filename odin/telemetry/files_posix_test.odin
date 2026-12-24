#+build linux, darwin, freebsd, openbsd, netbsd
package telemetry

import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

// `/telemetry` reads the id for its answer, so a pipe nobody writes to, put in
// the file's place, must not hold it.
@(test)
a_pipe_in_the_files_place_has_no_id :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 30 * time.Second)
	context.allocator = context.temp_allocator
	root, err := os.make_directory_temp("", "telemetry-*", context.allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(root)
	path := strings.concatenate({root, "/telemetry.json"})
	made := posix.mkfifo(strings.clone_to_cstring(path), {.IRUSR, .IWUSR})
	testing.expect_value(t, made, posix.result.OK)
	_, ok := existing_install_id(root)
	testing.expect(t, !ok)
}
