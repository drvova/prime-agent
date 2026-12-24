package http

import "core:sync"
import "vendor:curl"

// Readies curl, once for the process, for every package that uses it.
start :: proc() {
	@(static) started: sync.Once
	sync.once_do(&started, proc() {
		survive_broken_pipes()
		curl.global_init(curl.GLOBAL_DEFAULT)
	})
}
