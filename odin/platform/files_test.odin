package platform

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

import "pa:scope"

@(private)
temporary_directory :: proc() -> string {
	path, err := os.make_directory_temp("", "prime-agent-platform-*", context.temp_allocator)
	assert(err == nil)
	resolved, unresolved := canonical_path(path, context.temp_allocator)
	assert(unresolved == nil)
	return resolved
}

@(private = "file")
content :: proc(path: string) -> string {
	bytes, err := os.read_entire_file(path, context.temp_allocator)
	return string(bytes) if err == nil else fmt.tprint(err)
}

@(private = "file")
names_in :: proc(directory: string) -> string {
	infos, _ := os.read_all_directory_by_path(directory, context.temp_allocator)
	names := make([dynamic]string, context.temp_allocator)
	for info in infos {
		append(&names, info.name)
	}
	return strings.join(names[:], " ", context.temp_allocator)
}

@(test)
a_file_is_replaced_whole :: proc(t: ^testing.T) {
	directory := temporary_directory()
	defer os.remove_all(directory)
	path := fmt.tprintf("%s/settings.json", directory)
	for durability in Durability {
		text := fmt.tprint(durability)
		err := replace_file(path, transmute([]byte)text, {durability = durability})
		testing.expect_value(t, err, nil)
		testing.expect_value(t, content(path), text)
	}
	testing.expect_value(t, names_in(directory), "settings.json")
}

@(test)
a_replacement_that_is_not_committed_leaves_nothing :: proc(t: ^testing.T) {
	directory := temporary_directory()
	defer os.remove_all(directory)
	path := fmt.tprintf("%s/settings.json", directory)
	testing.expect_value(t, replace_file(path, {'a'}, {}), nil)

	replacement, err := begin_replacement(path, {})
	testing.expect_value(t, err, nil)
	os.write(replacement.file, {'b'})
	testing.expect_value(t, content(path), "a")
	abandon(&replacement)
	testing.expect_value(t, names_in(directory), "settings.json")
	testing.expect_value(t, content(path), "a")

	// A directory cannot be replaced by a file.
	in_the_way := fmt.tprintf("%s/taken", directory)
	os.make_directory(in_the_way)
	os.make_directory(fmt.tprintf("%s/more", in_the_way))
	testing.expect(t, replace_file(in_the_way, {'b'}, {}) != nil)
	os.remove_all(in_the_way)
	testing.expect_value(t, names_in(directory), "settings.json")

	testing.expect_value(
		t,
		replace_file(fmt.tprintf("%s/..", directory), {'b'}, {}),
		os.General_Error.Invalid_Path,
	)
	testing.expect_value(
		t,
		replace_file(fmt.tprintf("%s/none/file", directory), {'b'}, {}),
		os.General_Error.Not_Exist,
	)
}

@(test)
one_file_has_one_identity_and_one_path :: proc(t: ^testing.T) {
	directory := temporary_directory()
	defer os.remove_all(directory)
	first, second := fmt.tprintf("%s/a", directory), fmt.tprintf("%s/b", directory)
	for path in ([]string{first, second}) {
		testing.expect_value(t, os.write_entire_file(path, "x"), nil)
	}
	identity, is_known := file_identity(first)
	testing.expect(t, is_known)
	again, _ := file_identity(first)
	testing.expect_value(t, again, identity)
	other, _ := file_identity(second)
	testing.expect(t, other != identity)
	_, is_known = file_identity(fmt.tprintf("%s/none", directory))
	testing.expect(t, !is_known)

	path, err := canonical_path(fmt.tprintf("%s/./x/../a", directory), context.temp_allocator)
	testing.expect_value(t, err, os.General_Error.Not_Exist)
	os.make_directory(fmt.tprintf("%s/x", directory))
	path, err = canonical_path(fmt.tprintf("%s/./x/../a", directory), context.temp_allocator)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, path, first)
}

@(test)
a_windows_path_is_plain_only_where_that_names_the_same_file :: proc(t: ^testing.T) {
	long := strings.concatenate(
		{`\\?\C:\`, strings.repeat("a", 257, context.temp_allocator)},
		context.temp_allocator,
	)
	cases := []struct {
		given: string,
		plain: string,
	} {
		{`\\?\C:\Users\me\repo`, `C:\Users\me\repo`},
		{`\\?\C:\`, `C:\`},
		{`\\?\C:`, `C:`},
		{`\\?\UNC\server\share\dir`, `\\server\share\dir`},
		{`\\?\C:\dir\nul.txt`, ""},
		{`\\?\C:\dir\COM1`, ""},
		{`\\?\C:\dir\lpt9.log`, ""},
		{`\\?\1:\dir`, ""},
		{`\\?\{:\dir`, ""},
		{`\\?\C:\dir\COM0`, `C:\dir\COM0`},
		{`\\?\C:\dir\trailing.`, ""},
		{`\\?\C:\dir\space `, ""},
		{`\\?\C:\dir\a/b`, ""},
		{`\\?\GLOBALROOT\Device\x`, ""},
		{`\\?\Volume{0}\x`, ""},
		{long, ""},
		{long[:len(long) - 1], long[len(`\\?\`):len(long) - 1]},
		{`C:\already\plain`, ""},
		{"/usr/lib", ""},
	}
	for c in cases {
		plain, ok := plain_windows_path(c.given, context.temp_allocator)
		testing.expect_value(t, ok, c.plain != "")
		testing.expect_value(t, plain, c.plain)
	}
}

@(test)
the_state_is_where_the_session_says :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	hidden := []string{"HOME", "USERPROFILE", "HOMEDRIVE", "HOMEPATH", AGENT_DIR_VARIABLE}
	Place :: struct {
		home:   string,
		chosen: string,
		agent:  string,
	}
	places := []Place {
		{"/home/u", "", "/home/u/.prime/agent"},
		{"/home/u", "/elsewhere", "/elsewhere"},
		{"/home/u", "~/other", "/home/u/other"},
		{"/home/u", "~", "/home/u"},
		{"/home/u", "~x", "~x"},
		{"", "", ""},
		{"", "~/other", "~/other"},
	}
	for place in places {
		session := scope.create(
			"s",
			"/",
			{{"HOME", place.home}, {AGENT_DIR_VARIABLE, place.chosen}},
			hidden,
		)
		scope.enter(session)
		home, has_home := home_dir()
		testing.expect_value(t, has_home, place.home != "")
		testing.expect_value(t, home, place.home)
		agent, has_agent := agent_dir()
		testing.expect_value(t, has_agent, place.agent != "")
		when ODIN_OS == .Windows {
			agent, _ = strings.replace_all(agent, `\`, "/")
		}
		testing.expect_value(t, agent, place.agent)
	}
}
