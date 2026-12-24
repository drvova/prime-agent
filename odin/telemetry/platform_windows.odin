#+private
package telemetry

import "core:os"
import "core:time"

c_library :: proc() -> (family, version: string) {
	return "none", UNKNOWN
}

system_release :: proc() -> string {
	return UNKNOWN
}

// Another process that has the file open refuses the rename for a moment.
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
