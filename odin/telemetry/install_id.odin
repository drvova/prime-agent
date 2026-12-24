package telemetry

import "base:runtime"
import "core:crypto"
import "core:encoding/uuid"
import "core:os"
import "core:strings"
import "pa:json"
import "pa:platform"
import "pa:wire"

/*
The installation's pseudonym: a random UUID in `<agent directory>/telemetry.json`.

The file is written whole beside its place and then linked there, which only one
of several callers can do, so all of them answer the same id. It is not synced:
after a crash that lost or tore it, the next call makes a new one.
*/

@(private = "file")
STATE_FILE :: "telemetry.json"
@(private = "file")
STATE_VERSION :: 1

@(private = "file")
Install_State :: struct {
	version:         i64,
	installation_id: string,
}

// The installation's id, made on first use. A file without a valid one is
// replaced. The id is allocated in `allocator`.
install_id :: proc(
	agent_directory: string,
	allocator := context.allocator,
) -> (
	id: string,
	err: os.Error,
) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	path := state_path(agent_directory) or_return
	if stored := read_id(path) or_return; stored != "" {
		return strings.clone(stored, allocator), nil
	}
	if made := os.make_directory_all(agent_directory); made != nil && made != .Exist {
		return "", made
	}
	fresh := random_uuid()
	state: string
	{
		context.allocator = context.temp_allocator
		state = json.to_string(wire.encode(Install_State{STATE_VERSION, fresh}), .Pretty)
	}
	if !(publish(path, state) or_return) {
		// Another caller's file is complete, so one without an id was invalid before.
		if theirs := read_id(path) or_return; theirs != "" {
			return strings.clone(theirs, allocator), nil
		}
		replace(path, state) or_return
	}
	// Another caller may have replaced the file since: the stored id is the one.
	stored := read_id(path) or_return
	return strings.clone(stored != "" ? stored : fresh, allocator), nil
}

// The stored id, without making one; false when there is no valid one.
existing_install_id :: proc(
	agent_directory: string,
	allocator := context.allocator,
) -> (
	id: string,
	ok: bool,
) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	path, joined := state_path(agent_directory)
	stored, err := read_id(path)
	if joined != nil || err != nil || stored == "" {
		return "", false
	}
	return strings.clone(stored, allocator), true
}

@(private = "file")
state_path :: proc(agent_directory: string) -> (path: string, err: os.Error) {
	return os.join_path({agent_directory, STATE_FILE}, context.temp_allocator)
}

@(private = "file")
random_uuid :: proc() -> string {
	context.random_generator = crypto.random_generator()
	return uuid.to_string(uuid.generate_v4(), context.temp_allocator)
}

// The valid id in the file at `path`, "" when it has none or there is no file.
@(private = "file")
read_id :: proc(path: string) -> (id: string, err: os.Error) {
	context.allocator = context.temp_allocator
	// Not blocking: a pipe put in the file's place must not hold the caller.
	file, opened := os.open(path, {.Read, .Non_Blocking})
	if opened == .Not_Exist {
		return "", nil
	} else if opened != nil {
		return "", opened
	}
	defer os.close(file)
	text := os.read_entire_file(file, context.allocator) or_return
	document, malformed := json.parse(string(text))
	state: Install_State
	if malformed != nil || !wire.decode(document, &state) || state.version != STATE_VERSION {
		return "", nil
	}
	return is_installation_id(state.installation_id) ? state.installation_id : "", nil
}

// A UUID of a version and the variant that RFC 9562 defines.
@(private)
is_installation_id :: proc(text: string) -> bool {
	is_uuid(text) or_return
	switch text[14] {
	case '1' ..= '8', 'a' ..= 'f', 'A' ..= 'F':
	case:
		return false
	}
	switch text[19] {
	case '8', '9', 'a', 'b', 'A', 'B':
		return true
	}
	return false
}

// Puts a complete file at `path`; false when one is there already.
@(private = "file")
publish :: proc(path, state: string) -> (won: bool, err: os.Error) {
	beside := sibling(path)
	linked := create_file(beside, state)
	if linked == nil {
		linked = os.link(beside, path)
	}
	os.remove(beside)
	if linked != nil && linked != .Exist {
		// The file system has no hard links. A caller that loses here may read a
		// file that is still being written.
		linked = create_file(path, state)
	}
	if linked == .Exist {
		return false, nil
	}
	return linked == nil, linked
}

@(private = "file")
replace :: proc(path, state: string) -> os.Error {
	beside := sibling(path)
	err := create_file(beside, state)
	if err == nil {
		err = platform.rename_onto(beside, path)
	}
	if err != nil {
		os.remove(beside)
	}
	return err
}

// A name of its own in the directory of `path`, so that a rename or a link stays
// on one file system.
@(private = "file")
sibling :: proc(path: string) -> string {
	return strings.concatenate({path, ".", random_uuid(), ".tmp"}, context.temp_allocator)
}

@(private = "file")
create_file :: proc(path, text: string) -> os.Error {
	file := os.open(path, {.Write, .Create, .Excl}, OWNER_ONLY) or_return
	defer os.close(file)
	_ = os.write_string(file, text) or_return
	return nil
}
