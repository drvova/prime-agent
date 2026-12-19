package main

// The native side of OMP's coding tools (agent/coding-tools.janet, run in eval workers):
//   - pure natives any worker may call: (native/hashline-tag text), the 4-hex snapshot tag
//     of a text (XXH32, seed 0, over the text with trailing spaces, tabs and CRs stripped
//     from every line, low 16 bits), and (native/similarity a b), 1 - Levenshtein distance
//     over code points / the longer length (the edit tool's fuzzy matching);
//   - capability operations performed under the session's policy (capabilities.odin), all
//     reads beneath the root descriptor that never follow symlinks while walking:
//       "lines"  path start count   a file's line count, tag and lines start..start+count-1
//                                   (count "" for the whole file), or "dir" for a directory
//       "walk"   path globs excludes flags depth limit   entries under path, newest first
//       "search" regex path globs excludes flags keep    matching lines grouped per file
//     Globs (newline-separated, relative to path) match as git's wildmatch with "/" special
//     ("**" spans directories); flags: h hidden entries, g honour .gitignore and
//     .git/info/exclude (ignore.odin), d list directories too, i ignore case.
// Walks (walk_tree below, the one directory walk) stop at the cell's deadline, on
// cancellation, or after MAX_VISITED entries (checkpoint captures have their own limits).
import "base:runtime"
import "core:encoding/base64"
import "core:hash/xxhash"
import "core:mem/virtual"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"
import "core:text/regex"
import "core:time"
import "core:unicode/utf8"

MAX_SNAPSHOT_BYTES :: 32 * 1024 * 1024 // a whole file handed to a cell (edit, write)
MAX_LINES_OUTPUT :: 4 * 1024 * 1024    // lines of one range
MAX_WALK_ENTRIES :: 100_000
MAX_SEARCH_OUTPUT :: 1024 * 1024
SEARCH_TOTAL_CAP :: 2000 // matches counted before a search stops (OMP's INTERNAL_TOTAL_CAP)
SEARCH_LINE_BYTES :: 512 // a match row is cut to this many bytes, ending in "…"

// The hashline snapshot tag of text (OMP crates/edit store.rs file_hash).
hashline_tag :: proc(data: []u8) -> string {
	state: xxhash.XXH32_state
	_ = xxhash.XXH32_reset_state(&state, 0)
	run_start, line_start := 0, 0
	for line_start < len(data) {
		newline := slice.linear_search(data[line_start:], '\n') or_else -1
		line_end := len(data) if newline < 0 else line_start + newline
		kept := line_end
		for kept > line_start && (data[kept - 1] == ' ' || data[kept - 1] == '\t' || data[kept - 1] == '\r') do kept -= 1
		if kept < line_end {
			_ = xxhash.XXH32_update(&state, data[run_start:kept])
			run_start = line_end
		}
		line_start = len(data) if newline < 0 else line_end + 1
	}
	_ = xxhash.XXH32_update(&state, data[run_start:])
	digest := xxhash.XXH32_digest(&state) & 0xFFFF
	HEX := "0123456789ABCDEF"
	out := make([]u8, 4, context.temp_allocator)
	for i in 0 ..< 4 do out[i] = HEX[(digest >> uint(12 - 4 * i)) & 0xF]
	return string(out)
}

native_hashline_tag :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 1)
	text, ok := jbytes(argv[0])
	if !ok do janet_panic("native/hashline-tag: expected bytes")
	tag := jstring(hashline_tag(transmute([]u8)text))
	free_all(context.temp_allocator)
	return tag
}

native_similarity :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 2)
	a, a_ok := jbytes(argv[0])
	b, b_ok := jbytes(argv[1])
	if !a_ok || !b_ok do janet_panic("native/similarity: expected two strings")
	score := similarity(a, b)
	free_all(context.temp_allocator)
	return janet_wrap_number(score)
}

// OMP crates/edit fuzzy.rs similarity: 1 - distance / longer length, over code points.
similarity :: proc(a, b: string) -> f64 {
	if a == b do return 1
	if len(a) == 0 || len(b) == 0 do return 0
	ra := utf8.string_to_runes(a, context.temp_allocator)
	rb := utf8.string_to_runes(b, context.temp_allocator)
	previous := make([]int, len(rb) + 1, context.temp_allocator)
	current := make([]int, len(rb) + 1, context.temp_allocator)
	for j in 0 ..= len(rb) do previous[j] = j
	for i in 1 ..= len(ra) {
		current[0] = i
		for j in 1 ..= len(rb) {
			cost := 0 if ra[i - 1] == rb[j - 1] else 1
			current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
		}
		previous, current = current, previous
	}
	return 1 - f64(previous[len(rb)]) / f64(max(len(ra), len(rb)))
}

// "lines": "file <total> <tag> <0|1 ends with a newline>\n" then the selected lines as
// stored (each with its "\n"), at most MAX_LINES_OUTPUT bytes of them; "dir\n" for a
// directory.
read_snapshot :: proc(policy: Policy, path, start_text, count_text: string) -> (bool, string) {
	rel, err := relative(policy, path)
	if err != "" do return false, err
	fd, open_err := beneath(policy, rel, {.NONBLOCK})
	if open_err != "" do return false, open_err
	defer linux.close(fd)
	st, ok := file_stat(fd)
	if !ok do return false, "cannot open path"
	if linux.S_ISDIR(st.mode) do return true, "dir\n"
	whole := count_text == ""
	data, read_err := read_regular(fd, MAX_SNAPSHOT_BYTES if whole else MAX_READ_FILE)
	if read_err != "" do return false, read_err
	total := strings.count(string(data), "\n")
	terminated := len(data) == 0 || data[len(data) - 1] == '\n'
	if !terminated do total += 1
	out := strings.builder_make(context.temp_allocator)
	strings.write_string(&out, "file ")
	strings.write_int(&out, total)
	strings.write_byte(&out, ' ')
	strings.write_string(&out, hashline_tag(data))
	strings.write_string(&out, " 1\n" if terminated else " 0\n")
	if whole {
		strings.write_bytes(&out, data)
		return true, strings.to_string(out)
	}
	start := max(strconv.parse_int(start_text, 10) or_else 1, 1)
	count := max(strconv.parse_int(count_text, 10) or_else 0, 0)
	line, at := 1, 0
	for at < len(data) && line < start + count {
		newline := slice.linear_search(data[at:], '\n') or_else len(data) - at - 1
		piece := data[at:at + newline + 1]
		if line >= start {
			if strings.builder_len(out) + len(piece) > MAX_LINES_OUTPUT do break
			strings.write_bytes(&out, piece)
		}
		at += len(piece)
		line += 1
	}
	return true, strings.to_string(out)
}

// The one directory walk, for walk, search and the ast capability's files here and
// checkpoint captures (checkpoints.odin). Beneath an open
// directory, in name order: never ".", ".." or .git, no symlink followed, only directories
// and regular files, directories at most MAX_WALK_DEPTH deep. Every entry the walk or a
// visitor opens goes through open_entry, so the approval key and OMP's credential stores
// (store.odin) are never read here, whatever their name or link. With gitignore,
// .git/info/exclude and the .gitignore files from the root down apply (ignore.odin): each
// entry says whether they ignore it, and the visitor decides what that means. The visitor
// sees every entry and says whether to enter a directory. Before each entry (ignored ones
// too, but nothing under a directory the visitor does not enter) the walk stops (stopped)
// on cancellation, at the deadline, after max_visited entries when set (the listing walks:
// MAX_VISITED; a capture has only the checkpoint's own limits), when ignore matching runs
// out of steps, or when the visitor has set stopped. A strict walk (a checkpoint, which must be
// whole) also stops at a directory it cannot read or that is too deep, and at an ignore
// file over the budget, which other walks pass over.
Tree_Walk :: struct {
	visit:     proc(w: ^Tree_Walk, dir: linux.Fd, entry: ^Tree_Entry) -> (enter: bool),
	deadline:  time.Time,
	hidden:    bool, // dot entries too
	gitignore: bool,
	strict:    bool,
	max_visited: int, // entries before the walk stops; 0: no cap (a checkpoint has its own limits)
	visited:   int,
	stopped:   string,
	ignores:   [dynamic]Ignore_List, // in effect for the directory being walked
	ignore_bytes, ignore_patterns: int,
}

Tree_Entry :: struct {
	name:    string,
	cname:   cstring,
	path:    string, // relative to the root
	st:      linux.Stat,
	is_dir:  bool,
	ignored: bool,
	depth:   int, // of the directory holding it; the walk's start is 0
}

WALK_CANCELLED :: "cancelled"
WALK_TOO_MANY :: "too many entries; narrow the path"
WALK_TIMEOUT :: "the cell's time ran out"
WALK_IGNORE_SLOW :: "the ignore rules take too long to match"
// Strict walks only.
WALK_IGNORE_LARGE :: "an ignore file is over the budget"
WALK_UNREADABLE :: "a directory cannot be read"
WALK_TOO_DEEP :: "the tree is too deep"

// Opens name in dir without following a symlink: -1 if it cannot be opened or is the
// approval key file or OMP's credential store (store.odin).
open_entry :: proc(dir: linux.Fd, name: cstring, flags: linux.Open_Flags = {}) -> linux.Fd {
	fd, err := linux.openat(dir, name, flags + {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if err != .NONE do return -1
	if key_file_fd(posix.FD(fd)) {
		linux.close(fd)
		return -1
	}
	return fd
}

// Readies w (its options and deadline set) to walk from start, relative to the root ("" for
// the root): with gitignore, .git/info/exclude and the .gitignore of every directory above
// start apply (start's own is loaded by walk_tree).
walk_begin :: proc(w: ^Tree_Walk, policy: Policy, start: string) {
	w.ignores = make([dynamic]Ignore_List, context.temp_allocator)
	match_limits = {deadline = w.deadline, steps = MAX_MATCH_STEPS}
	if !w.gitignore do return
	if exclude, err := beneath(policy, ".git/info/exclude", {.NONBLOCK}); err == "" do walk_ignore(w, exclude, "")
	if start == "" do return
	parts := strings.split(start, "/", context.temp_allocator)
	prefix := ""
	for part, i in parts {
		dir, dir_err := beneath(policy, prefix if prefix != "" else ".", {.DIRECTORY, .NONBLOCK})
		if dir_err == "" {
			if fd := open_entry(dir, ".gitignore"); fd >= 0 do walk_ignore(w, fd, prefix)
			linux.close(dir)
		}
		if i < len(parts) - 1 do prefix = join_rel(prefix, part)
	}
}

// Puts an ignore file in effect for base (and closes it), within the walk's budget.
@(private = "file")
walk_ignore :: proc(w: ^Tree_Walk, fd: linux.Fd, base: string) {
	defer linux.close(fd)
	data, err := read_regular(fd, MAX_IGNORE_FILE)
	if err != "" && err != "file is too large" do return
	patterns: []Ignore_Pattern
	ok := err == "" && w.ignore_bytes + len(data) <= MAX_IGNORE_BYTES
	if ok do patterns, ok = parse_ignore(string(data), MAX_IGNORE_PATTERNS - w.ignore_patterns)
	if !ok {
		if w.strict do w.stopped = WALK_IGNORE_LARGE
		return
	}
	w.ignore_bytes += len(data)
	w.ignore_patterns += len(patterns)
	append(&w.ignores, Ignore_List{base, patterns, string(data)})
}

@(private = "file")
walk_stop :: proc(w: ^Tree_Walk) -> bool {
	w.visited += 1
	switch {
	case w.stopped != "":
	case interrupted(): w.stopped = WALK_CANCELLED
	case w.max_visited > 0 && w.visited > w.max_visited: w.stopped = WALK_TOO_MANY
	case time.diff(time.now(), w.deadline) <= 0: w.stopped = WALK_TIMEOUT
	case match_limits.stopped: w.stopped = WALK_IGNORE_SLOW
	}
	return w.stopped != ""
}

join_rel :: proc(prefix, name: string) -> string {
	return strings.clone(name, context.temp_allocator) if prefix == "" else strings.concatenate({prefix, "/", name}, context.temp_allocator)
}

// Walks the directory dir, at rel from the root, depth levels below the walk's start.
walk_tree :: proc(w: ^Tree_Walk, dir: linux.Fd, rel: string, depth: int) {
	// This directory's rules apply beneath it only.
	outer := len(w.ignores)
	defer resize(&w.ignores, outer)
	if w.gitignore {
		if fd := open_entry(dir, ".gitignore"); fd >= 0 do walk_ignore(w, fd, rel)
		if w.stopped != "" do return
	}
	names := make([dynamic]string, context.temp_allocator)
	buffer: [32 * 1024]u8
	for {
		n, err := linux.getdents(dir, buffer[:])
		if err != .NONE && w.strict {
			w.stopped = WALK_UNREADABLE
			return
		}
		if err != .NONE || n <= 0 do break
		offset := 0
		for entry in linux.dirent_iterate_buf(buffer[:n], &offset) {
			name := linux.dirent_name(entry)
			if name == "." || name == ".." || name == ".git" do continue
			if !w.hidden && strings.has_prefix(name, ".") do continue
			append(&names, strings.clone(name, context.temp_allocator))
		}
	}
	slice.sort(names[:])
	for name in names {
		if walk_stop(w) do return
		e := Tree_Entry{name = name, cname = strings.clone_to_cstring(name, context.temp_allocator), path = join_rel(rel, name), depth = depth}
		if linux.fstatat(dir, e.cname, &e.st, {.SYMLINK_NOFOLLOW}) != .NONE do continue
		e.is_dir = linux.S_ISDIR(e.st.mode)
		if !e.is_dir && !linux.S_ISREG(e.st.mode) do continue
		e.ignored = w.gitignore && ignored(w.ignores[:], e.path, name, e.is_dir)
		if match_limits.stopped {
			w.stopped = WALK_CANCELLED if interrupted() else WALK_IGNORE_SLOW
			return
		}
		enter := w.visit(w, dir, &e)
		if w.stopped != "" do return
		if !e.is_dir || !enter do continue
		if depth + 1 > MAX_WALK_DEPTH {
			if !w.strict do continue
			w.stopped = WALK_TOO_DEEP
			return
		}
		child := open_entry(dir, e.cname, {.DIRECTORY})
		if child < 0 do continue
		walk_tree(w, child, e.path, depth + 1)
		linux.close(child)
		if w.stopped != "" do return
	}
}

@(private = "file")
Walk_Entry :: struct {
	rel:   string, // relative to the root
	dir:   bool,
	size:  i64,
	mtime: i64, // ms
}

@(private = "file")
Walk :: struct {
	using tree: Tree_Walk,
	start:     string, // the walk's directory relative to the root ("" for the root)
	globs:     []string,
	excludes:  []string,
	dirs:      bool,
	max_depth: int, // 0: unbounded
	entries:   [dynamic]Walk_Entry,
	// search
	search:    bool,
	pattern:   regex.Regular_Expression,
	keep:      int,
	out:       strings.Builder,
	matched:   int,
	capped:    bool,
	scratch:   virtual.Arena,
}

@(private = "file")
split_globs :: proc(text: string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	for piece in strings.split(text, "\n", context.temp_allocator) do if piece != "" do append(&out, piece)
	return out[:]
}

@(private = "file")
any_glob :: proc(globs: []string, path: string) -> bool {
	for g in globs do if wildmatch(g, path, true) do return true
	return false
}

// An entry of a walk or search: filtered, recorded or searched.
@(private = "file")
walk_entry :: proc(tree: ^Tree_Walk, dir: linux.Fd, e: ^Tree_Entry) -> bool {
	w := (^Walk)(tree)
	// A newline would break the reply's rows; such names are not listed.
	if e.ignored || strings.contains_rune(e.name, '\n') do return false
	inner := e.path if w.start == "" else e.path[len(w.start) + 1:] // relative to the walk's directory
	if any_glob(w.excludes, inner) do return false
	selected := len(w.globs) == 0 || any_glob(w.globs, inner)
	if e.is_dir {
		if w.dirs && !w.search && selected do record(w, e.path, true, e.st)
		return w.max_depth == 0 || e.depth + 1 < w.max_depth
	}
	if !selected do return false
	if !w.search {
		record(w, e.path, false, e.st)
		return false
	}
	file := open_entry(dir, e.cname)
	if file < 0 do return false
	search_file(w, file, e.path, false)
	linux.close(file)
	return false
}

@(private = "file")
record :: proc(w: ^Walk, path: string, dir: bool, st: linux.Stat) {
	if len(w.entries) >= MAX_WALK_ENTRIES {
		w.stopped = "too many entries; narrow the path"
		return
	}
	append(&w.entries, Walk_Entry{path, dir, i64(st.size), i64(st.mtime.time_sec) * 1000 + i64(st.mtime.time_nsec) / 1_000_000})
}

// Greps one file: "#<count> <tag> <path>\n" then up to keep rows "<line>:<text>\n".
// Unless named directly, a file with a NUL byte in its first 8 KB is binary and skipped.
@(private = "file")
search_file :: proc(w: ^Walk, fd: linux.Fd, path: string, named: bool) {
	// Each file's content is released after it is searched: in the request's temporary
	// memory, a walk would keep every file it read until the reply.
	data, err := read_regular(fd, MAX_GREP_FILE, runtime.heap_allocator())
	if err != "" do return
	defer delete(data, runtime.heap_allocator())
	if !named && slice.contains(data[:min(len(data), 8192)], 0) do return
	scratch := virtual.arena_allocator(&w.scratch)
	capture := regex.preallocate_capture(context.temp_allocator)
	rows := strings.builder_make(context.temp_allocator)
	count := 0
	line, at := 0, 0
	for at < len(data) {
		// A costly pattern over a large file must not outlive the cell's time or a cancel.
		if line % 256 == 255 {
			if interrupted() do w.stopped = "cancelled"
			else if time.diff(time.now(), w.deadline) <= 0 do w.stopped = "the cell's time ran out"
			if w.stopped != "" do break
		}
		newline := slice.linear_search(data[at:], '\n') or_else len(data) - at
		text := string(data[at:at + newline])
		at += newline + 1
		line += 1
		text = strings.trim_suffix(text, "\r")
		_, matched := regex.match_with_preallocated_capture(w.pattern, text, &capture, scratch)
		virtual.arena_free_all(&w.scratch)
		if !matched do continue
		count += 1
		if count > w.keep do continue
		strings.write_int(&rows, line)
		strings.write_byte(&rows, ':')
		if len(text) > SEARCH_LINE_BYTES {
			cut := SEARCH_LINE_BYTES - 3
			for cut > 0 && !utf8.rune_start(text[cut]) do cut -= 1
			strings.write_string(&rows, text[:cut])
			strings.write_string(&rows, "…")
		} else {
			strings.write_string(&rows, text)
		}
		strings.write_byte(&rows, '\n')
	}
	if count == 0 do return
	strings.write_byte(&w.out, '#')
	strings.write_int(&w.out, count)
	strings.write_byte(&w.out, ' ')
	strings.write_string(&w.out, hashline_tag(data))
	strings.write_byte(&w.out, ' ')
	strings.write_string(&w.out, path)
	strings.write_byte(&w.out, '\n')
	strings.write_string(&w.out, strings.to_string(rows))
	w.matched += count
	if w.matched >= SEARCH_TOTAL_CAP || strings.builder_len(w.out) > MAX_SEARCH_OUTPUT {
		w.capped = true
		w.stopped = "cap"
	}
}

// Prepares a walk of path, returning its descriptor; a regular file is returned as such.
@(private = "file")
walk_open :: proc(policy: Policy, w: ^Walk, path, flags: string) -> (fd: linux.Fd, is_dir: bool, failure: string) {
	rel, err := relative(policy, path if path != "" else ".")
	if err != "" do return -1, false, err
	w.start = "" if rel == "." else rel
	w.visit = walk_entry
	w.max_visited = MAX_VISITED
	w.hidden = strings.contains_rune(flags, 'h')
	w.gitignore = strings.contains_rune(flags, 'g')
	w.dirs = strings.contains_rune(flags, 'd')
	w.entries = make([dynamic]Walk_Entry, context.temp_allocator)
	open_err: string
	fd, open_err = beneath(policy, rel, {.NONBLOCK})
	if open_err != "" do return -1, false, open_err
	st, ok := file_stat(fd)
	if !ok {
		linux.close(fd)
		return -1, false, "cannot open path"
	}
	is_dir = linux.S_ISDIR(st.mode)
	if is_dir do walk_begin(w, policy, w.start)
	return fd, is_dir, ""
}

// "walk": "<total> <now ms>\n" then up to limit entries, newest first (then by path):
// "<f|d> <size> <mtime ms> <path from the root>\n", then "?<why>\n" if the walk stopped
// early.
walk_paths :: proc(policy: Policy, path, globs, excludes, flags, depth_text, limit_text: string, deadline: time.Time) -> (bool, string) {
	w := Walk{tree = {deadline = deadline}, globs = split_globs(globs), excludes = split_globs(excludes)}
	w.max_depth = max(strconv.parse_int(depth_text, 10) or_else 0, 0)
	limit := max(strconv.parse_int(limit_text, 10) or_else 200, 1)
	fd, is_dir, failure := walk_open(policy, &w, path, flags)
	if failure != "" do return false, failure
	if is_dir {
		walk_tree(&w, fd, w.start, 0)
	} else {
		st, _ := file_stat(fd)
		if linux.S_ISREG(st.mode) do record(&w, w.start, false, st)
	}
	linux.close(fd)
	slice.sort_by(w.entries[:], proc(a, b: Walk_Entry) -> bool {
		return a.mtime > b.mtime || a.mtime == b.mtime && a.rel < b.rel
	})
	out := strings.builder_make(context.temp_allocator)
	strings.write_int(&out, len(w.entries))
	strings.write_byte(&out, ' ')
	strings.write_i64(&out, time.to_unix_nanoseconds(time.now()) / 1_000_000)
	strings.write_byte(&out, '\n')
	for e in w.entries[:min(limit, len(w.entries))] {
		strings.write_string(&out, "d " if e.dir else "f ")
		strings.write_i64(&out, e.size)
		strings.write_byte(&out, ' ')
		strings.write_i64(&out, e.mtime)
		strings.write_byte(&out, ' ')
		strings.write_string(&out, e.rel)
		strings.write_byte(&out, '\n')
	}
	if w.stopped != "" {
		strings.write_byte(&out, '?')
		strings.write_string(&out, w.stopped)
		strings.write_byte(&out, '\n')
	}
	return true, strings.to_string(out)
}

// The regular files under path (or path itself when it is a file), relative to the root
// and in path order, filtered as "walk" filters them: for the "ast" capability.
walk_files :: proc(policy: Policy, path, globs, excludes, flags: string, deadline: time.Time) -> (files: []string, stopped: string, failure: string, is_file: bool) {
	w := Walk{tree = {deadline = deadline}, globs = split_globs(globs), excludes = split_globs(excludes)}
	fd, is_dir, open_failure := walk_open(policy, &w, path, flags)
	if open_failure != "" do return nil, "", open_failure, false
	if is_dir {
		walk_tree(&w, fd, w.start, 0)
	} else if st, ok := file_stat(fd); ok && linux.S_ISREG(st.mode) {
		record(&w, w.start, false, st)
	}
	linux.close(fd)
	paths := make([]string, len(w.entries), context.temp_allocator)
	for e, i in w.entries do paths[i] = e.rel
	slice.sort(paths)
	return paths, w.stopped, "", !is_dir
}

// "search": per file with matches, in path order, "#<count> <tag> <path>\n" and its first
// keep rows "<line>:<text>\n"; "!\n" last when SEARCH_TOTAL_CAP matches (or the output
// cap) stopped the search, "?<why>\n" when the walk stopped otherwise.
search_files :: proc(policy: Policy, pattern, path, globs, excludes, flags, keep_text: string, deadline: time.Time) -> (bool, string) {
	regex_flags: regex.Flags
	if strings.contains_rune(flags, 'i') do regex_flags += {.Case_Insensitive}
	compiled, regex_ok := regex_compile(pattern, regex_flags)
	if !regex_ok do return false, "invalid pattern"
	w := Walk{tree = {deadline = deadline}, globs = split_globs(globs), excludes = split_globs(excludes), search = true, pattern = compiled}
	w.keep = max(strconv.parse_int(keep_text, 10) or_else 50, 0)
	w.out = strings.builder_make(context.temp_allocator)
	if virtual.arena_init_growing(&w.scratch) != nil do return false, "out of memory"
	defer virtual.arena_destroy(&w.scratch)
	fd, is_dir, failure := walk_open(policy, &w, path, strings.concatenate({flags, "h"}, context.temp_allocator))
	if failure != "" do return false, failure
	if is_dir do walk_tree(&w, fd, w.start, 0)
	else do search_file(&w, fd, w.start, true)
	linux.close(fd)
	if w.capped do strings.write_string(&w.out, "!\n")
	else if w.stopped != "" {
		strings.write_byte(&w.out, '?')
		strings.write_string(&w.out, w.stopped)
		strings.write_byte(&w.out, '\n')
	}
	return true, strings.to_string(w.out)
}

// Images for the read tool. A cell cannot hand the host more than MAX_REPLY bytes, so an
// image it reads stays here: "image" keeps the file as an attachment of the running cell
// and tells the cell its number, and host Janet takes it after the cell
// (native/session-attachment) to put it in the tool result as an image block.
MAX_IMAGE_BYTES :: 20 * 1024 * 1024 // OMP's MAX_IMAGE_INPUT_BYTES
MAX_ATTACHMENTS :: 8                // images one cell may read

Attachment :: struct {
	mime: string, // static
	data: []u8,   // heap, owned by the policy until taken
}

// The image format of a file's first bytes (PNG, JPEG, GIF, WebP: what OMP sends
// models), or "".
image_mime :: proc(head: []u8) -> string {
	h := string(head)
	switch {
	case strings.has_prefix(h, "\x89PNG\r\n\x1a\n"): return "image/png"
	case strings.has_prefix(h, "\xff\xd8\xff"): return "image/jpeg"
	case strings.has_prefix(h, "GIF87a"), strings.has_prefix(h, "GIF89a"): return "image/gif"
	case len(h) >= 12 && strings.has_prefix(h, "RIFF") && h[8:12] == "WEBP": return "image/webp"
	}
	return ""
}

// read_image_file, "image" path: "none" unless path is a regular file holding one of those images;
// "large <mime> <size>" past MAX_IMAGE_BYTES; else "<mime> <size> <n>", the image kept as
// the cell's attachment n (1-based).
read_image_file :: proc(policy: ^Policy, path: string) -> (bool, string) {
	rel, err := relative(policy^, path)
	if err != "" do return false, err
	fd, open_err := beneath(policy^, rel, {.NONBLOCK})
	if open_err != "" do return false, open_err
	defer linux.close(fd)
	st, ok := file_stat(fd)
	if !ok || !linux.S_ISREG(st.mode) do return true, "none"
	head: [16]u8
	n, read_err := linux.pread(fd, head[:], 0)
	if read_err != .NONE do return false, "cannot read file"
	mime := image_mime(head[:max(n, 0)])
	if mime == "" do return true, "none"
	size := strconv.write_int(make([]u8, 24, context.temp_allocator), i64(st.size), 10)
	if int(st.size) > MAX_IMAGE_BYTES do return true, strings.concatenate({"large ", mime, " ", size}, context.temp_allocator)
	if len(policy.attachments) >= MAX_ATTACHMENTS do return false, "too many images read in one cell"
	data: []u8
	{
		context.allocator = runtime.heap_allocator()
		data, err = read_regular(fd, MAX_IMAGE_BYTES)
	}
	if err != "" do return false, err
	append(&policy.attachments, Attachment{mime, data})
	index := strconv.write_int(make([]u8, 24, context.temp_allocator), i64(len(policy.attachments)), 10)
	return true, strings.concatenate({mime, " ", size, " ", index}, context.temp_allocator)
}

// Releases the images of the previous cell (each cell starts without any).
clear_attachments :: proc(policy: ^Policy) {
	for a in policy.attachments do delete(a.data, runtime.heap_allocator())
	clear(&policy.attachments)
}

// Attachment n as {:mime :data base64}, removed from the policy; nil if there is none.
take_attachment :: proc(policy: ^Policy, n: int) -> Janet {
	if n < 1 || n > len(policy.attachments) || policy.attachments[n - 1].data == nil do return janet_wrap_nil()
	a := &policy.attachments[n - 1]
	encoded := base64.encode(a.data, allocator = runtime.heap_allocator())
	defer delete(encoded, runtime.heap_allocator())
	delete(a.data, runtime.heap_allocator())
	a.data = nil
	result := janet_table(2)
	janet_table_put(result, jkeyword("mime"), jstring(a.mime))
	janet_table_put(result, jkeyword("data"), jstring(encoded))
	return janet_wrap_table(result)
}
