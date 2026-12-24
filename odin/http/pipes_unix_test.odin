#+build linux, darwin, freebsd, openbsd, netbsd
package http

import "core:sys/posix"
import "core:testing"

// It would end the process.
@(test)
a_broken_pipe_is_survived :: proc(t: ^testing.T) {
	start()
	testing.expect_value(t, posix.raise(.SIGPIPE), posix.result.OK)
}
