package sources

import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

import "pa:json"

// A folder for one test, as the canonical path events name, in
// `context.temp_allocator`.
folder_for_test :: proc(t: ^testing.T) -> string {
	made, err := os.make_directory_temp("", "watch-*", context.temp_allocator)
	assert(err == nil)
	path, problem := canonical(made)
	assert(problem == "")
	testing.cleanup(t, proc(data: rawptr) {
			path := (^string)(data)
			os.remove_all(path^)
			delete(path^)
			free(path)
		}, new_clone(strings.clone(path)))
	return path
}

below :: proc(folder: string, names: ..string) -> string {
	SEPARATOR :: "\\" when ODIN_OS == .Windows else "/"
	path := folder
	for name in names {
		path = strings.concatenate({path, SEPARATOR, name}, context.temp_allocator)
	}
	return path
}

write_file :: proc(t: ^testing.T, path: string) {
	testing.expect_value(t, os.write_entire_file(path, "text"), nil)
}

make_folder :: proc(t: ^testing.T, path: string) {
	testing.expect_value(t, os.make_directory(path), nil)
}

// The paths a watch's events name from event number `from` on, once `last` is
// among them, each once.
paths_until :: proc(t: ^testing.T, inbox: ^Inbox, last: string, from := 0) -> []string {
	paths := make([dynamic]string, context.temp_allocator)
	for index := from; ; index += 1 {
		event, err := parse_temporary(arrival(inbox, index))
		if !testing.expectf(t, err == nil, "%q is not reported after %q", last, paths) {
			return nil
		}
		testing.expect_value(t, json.get(event, "topic").(string), "source/inbox/changed")
		found := false
		reported: for path in json.get(json.get(event, "payload"), "paths").(json.Array) {
			found ||= path.(string) == last
			for known in paths {
				if known == path.(string) {
					continue reported
				}
			}
			append(&paths, path.(string))
		}
		if found {
			return paths[:]
		}
	}
}

@(private = "file")
parse_temporary :: proc(text: string) -> (json.Value, json.Error) {
	context.allocator = context.temp_allocator
	return json.parse(text)
}

watch_for_test :: proc(t: ^testing.T, inbox: ^Inbox, options: Watch_Options) -> ^Source {
	source, problem := start_watch("inbox", options, inbox_publisher(inbox))
	testing.expect_value(t, problem, "")
	return source
}

@(test)
a_burst_of_matching_changes_is_one_event :: proc(t: ^testing.T) {
	inbox := make_inbox()
	defer destroy_inbox(inbox)
	root := folder_for_test(t)
	make_folder(t, below(root, "sub"))
	options := json.Object{{"path", root}, {"glob", "*.txt"}, {"debounce_ms", i64(500)}}
	source, problem := start(.Watch, "inbox", options, inbox_publisher(inbox))
	testing.expect_value(t, problem, "")
	defer stop(source)
	first, second := below(root, "a.txt"), below(root, "sub", "c.txt")
	before := time.tick_now()
	write_file(t, second)
	write_file(t, below(root, "b.log"))
	write_file(t, first)

	event, _ := parse_temporary(arrival(inbox, 0))
	testing.expect(t, time.tick_since(before) >= 500 * time.Millisecond)
	payload := json.get(event, "payload")
	paths := json.Array{first, second}
	testing.expect(t, json.equal(json.get(payload, "paths"), paths))
	kinds := json.get(payload, "kinds").(json.Array)
	testing.expect(t, json.equal(kinds[0], "create"))
	testing.expect(t, json.equal(json.get(event, "trust"), "owner"))
}

@(test)
only_what_is_asked_for_is_reported :: proc(t: ^testing.T) {
	inbox := make_inbox()
	defer destroy_inbox(inbox)
	root := folder_for_test(t)
	make_folder(t, below(root, "sub"))
	options := DEFAULT_WATCH_OPTIONS
	options.path = root
	options.debounce_ms = 0
	{
		// A glob with a `/` is for the path below the folder.
		options.glob = "sub/*.md"
		source := watch_for_test(t, inbox, options)
		defer stop(source)
		write_file(t, below(root, "a.md"))
		write_file(t, below(root, "sub", "a.md"))
		paths := paths_until(t, inbox, below(root, "sub", "a.md"))
		testing.expect_value(t, len(paths), 1)
	}
	{
		options.glob = "*.md"
		options.recursive = false
		seen := arrived(inbox)
		source := watch_for_test(t, inbox, options)
		defer stop(source)
		write_file(t, below(root, "sub", "b.md"))
		write_file(t, below(root, "b.md"))
		paths := paths_until(t, inbox, below(root, "b.md"), seen)
		testing.expect_value(t, len(paths), 1)
	}
}

@(test)
changes_that_do_not_end_are_reported_all_the_same :: proc(t: ^testing.T) {
	inbox := make_inbox()
	defer destroy_inbox(inbox)
	options := DEFAULT_WATCH_OPTIONS
	options.path = folder_for_test(t)
	source := watch_for_test(t, inbox, options)
	defer stop(source)
	since := time.tick_now()
	for arrived(inbox) == 0 && time.tick_since(since) < 10 * time.Second {
		write_file(t, below(options.path, "file"))
		time.sleep(10 * time.Millisecond)
	}
	testing.expect(t, arrived(inbox) > 0)
}
