#+build linux, darwin, freebsd, openbsd, netbsd
package http

import "core:sys/posix"

/*
Writing to a connection that the server has closed would end the process with SIGPIPE:
curl, asked to leave signals alone, as many threads need it to, leaves this one to the
program. It is caught, not ignored: a program that this one starts would stay without it
if it were ignored, and `yes | head` would not end.
*/
@(private)
survive_broken_pipes :: proc() {
	before: posix.sigaction_t
	posix.sigaction(.SIGPIPE, nil, &before)
	if before.sa_handler != auto_cast posix.SIG_DFL {
		return
	}
	action := posix.sigaction_t {
		sa_handler = proc "c" (_: posix.Signal) {},
		sa_flags = {.RESTART},
	}
	posix.sigaction(.SIGPIPE, &action, nil)
}
