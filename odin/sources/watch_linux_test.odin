package sources

import "core:os"
import "core:slice"
import "core:testing"

@(private = "file")
watch_at :: proc(t: ^testing.T, inbox: ^Inbox, path: string) -> ^Source {
	options := DEFAULT_WATCH_OPTIONS
	options.path = path
	options.debounce_ms = 0
	return watch_for_test(t, inbox, options)
}

@(test)
what_a_new_folder_holds_is_reported :: proc(t: ^testing.T) {
	inbox := make_inbox()
	defer destroy_inbox(inbox)
	root := folder_for_test(t)
	source := watch_at(t, inbox, root)
	defer stop(source)
	// As fast as a program unpacks an archive: most of it before the watch of the
	// folder it is in.
	folder := below(root, "new")
	expected := make([dynamic]string, context.temp_allocator)
	for _ in 0 ..< 20 {
		make_folder(t, folder)
		write_file(t, below(folder, "file"))
		append(&expected, folder, below(folder, "file"))
		folder = below(folder, "new")
	}
	last := below(root, "last")
	write_file(t, last)
	paths := paths_until(t, inbox, last)
	for path in expected {
		testing.expectf(t, slice.contains(paths, path), "%q is not reported", path)
	}
	// It is watched from then on.
	seen := arrived(inbox)
	again := below(expected[len(expected) - 2], "later")
	write_file(t, again)
	paths_until(t, inbox, again, seen)
}

@(test)
links_to_folders_are_followed_and_may_loop :: proc(t: ^testing.T) {
	inbox := make_inbox()
	defer destroy_inbox(inbox)
	root, elsewhere := folder_for_test(t), folder_for_test(t)
	testing.expect_value(t, os.symlink(root, below(root, "loop")), nil)
	testing.expect_value(t, os.symlink(elsewhere, below(root, "link")), nil)
	testing.expect_value(t, os.symlink("nowhere", below(root, "broken")), nil)
	source := watch_at(t, inbox, root)
	defer stop(source)
	write_file(t, below(elsewhere, "file"))
	paths_until(t, inbox, below(root, "link", "file"))
}

@(test)
a_folder_that_left_is_not_watched_and_one_that_moved_is :: proc(t: ^testing.T) {
	inbox := make_inbox()
	defer destroy_inbox(inbox)
	root, outside := folder_for_test(t), folder_for_test(t)
	make_folder(t, below(root, "a"))
	make_folder(t, below(root, "b"))
	source := watch_at(t, inbox, root)
	defer stop(source)
	testing.expect_value(t, os.rename(below(root, "a"), below(outside, "a")), nil)
	testing.expect_value(t, os.rename(below(root, "b"), below(root, "c")), nil)
	paths_until(t, inbox, below(root, "c"))
	seen := arrived(inbox)
	write_file(t, below(outside, "a", "file"))
	write_file(t, below(root, "c", "file"))
	paths := paths_until(t, inbox, below(root, "c", "file"), seen)
	for path in paths {
		testing.expect(t, path != below(root, "a", "file") && path != below(root, "b", "file"))
	}
}

@(test)
a_watched_path_that_goes_away_is_an_error :: proc(t: ^testing.T) {
	inbox := make_inbox()
	defer destroy_inbox(inbox)
	file := below(folder_for_test(t), "file")
	write_file(t, file)
	source := watch_at(t, inbox, file)
	testing.expect_value(t, os.write_entire_file(file, "more"), nil)
	paths_until(t, inbox, file)
	testing.expect_value(t, os.remove(file), nil)
	GONE :: `{"topic":"source/inbox/error","source":"inbox","payload":{"error":"the watched path is gone, and nothing more is reported"},"trust":"owner"}`
	for index := 0; ; index += 1 {
		event := arrival(inbox, index)
		if event == GONE {
			break
		}
		if !testing.expect(t, event != "", "the watch does not say so") {
			break
		}
	}
	testing.expect_value(t, stop(source), "")
}
