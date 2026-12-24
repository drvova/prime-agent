package telemetry

import "core:log"
import "core:os"
import "core:strings"
import "pa:json"

MIRROR_FILE :: "telemetry.jsonl"
MIRROR_MAX_BYTES :: 5 * 1024 * 1024

@(private)
OWNER_ONLY :: os.Permissions{.Read_User, .Write_User}

// Writes every event where the user can read it: a line of JSON each, exactly
// what leaves the machine plus the installation's id as `distinct_id`.
Mirror :: struct {
	// `MIRROR_FILE` in the agent directory. Only its owner can read it.
	path:      string,
	// A file this large is renamed to `<path>.1`, over the one before it, and a
	// new one begun.
	max_bytes: i64,
}

mirror_sink :: proc(mirror: ^Mirror) -> Sink {
	return {proc(data: rawptr, install_id: string, events: []Event) -> Outcome {
			mirror := (^Mirror)(data)
			if err := write_lines(mirror, install_id, events); err != nil {
				log.warnf("telemetry: %s not written: %v", mirror.path, err)
				return .Dropped
			}
			return .Sent
		}, mirror}
}

@(private = "file")
write_lines :: proc(mirror: ^Mirror, install_id: string, events: []Event) -> os.Error {
	lines := strings.builder_make()
	for event in events {
		members := make([dynamic]json.Member)
		append(&members, ..([]json.Member)(event_document(event)))
		append(&members, json.Member{"distinct_id", install_id})
		json.write(&lines, json.Object(members[:]))
		strings.write_byte(&lines, '\n')
	}
	info, missing := os.stat(mirror.path, context.allocator)
	if missing == nil && info.size >= mirror.max_bytes {
		os.rename(mirror.path, strings.concatenate({mirror.path, ".1"})) or_return
	}
	file := os.open(mirror.path, {.Write, .Create, .Append}, OWNER_ONLY) or_return
	defer os.close(file)
	when ODIN_OS != .Windows {
		// A file that was there may have been open to others. On Windows the
		// agent directory's access list decides.
		os.fchmod(file, OWNER_ONLY) or_return
	}
	_ = os.write_string(file, strings.to_string(lines)) or_return
	return nil
}
