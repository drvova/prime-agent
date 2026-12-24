/*
What the product asks of the system it runs on, the same from every package: whole
replacements of files, the directories a user's state is in, what is known of a
process, the terminal, the clipboard, and the local streams between the product's
own processes.

What is wrong is told in words, in `context.temp_allocator`, or as core's error.
*/
package platform

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"

// How much of a replacement survives the machine going down.
Durability :: enum {
	// It may be lost, never torn.
	Unsynced,
	// The new file is never found empty.
	File,
	// Nor is the old one found in its place. Windows has only `File`.
	File_And_Name,
}

Replace_Options :: struct {
	durability:   Durability,
	// The file keeps the permissions it had, and a new one gets the usual ones. If
	// not, only its owner may read it: on Windows, who its directory lets.
	keeps_mode:   bool,
	// A link at the path stays, and what it leads to is replaced. If not, the link
	// is.
	follows_link: bool,
}

// A replacement being written: `file` lies beside the target, and takes its place at
// once in `commit`. A reader sees the old file or the new one, never a part.
Replacement :: struct {
	target:     string,
	beside:     string,
	file:       ^os.File,
	kept_mode:  Maybe(os.Permissions),
	durability: Durability,
}

// Ends in `commit` or `abandon`.
begin_replacement :: proc(
	path: string,
	options: Replace_Options,
	allocator := context.allocator,
) -> (
	replacement: Replacement,
	err: os.Error,
) {
	@(static) count: u64
	target := path
	if options.follows_link {
		resolved, unresolved := canonical_path(path, context.temp_allocator)
		if unresolved == nil {
			target = resolved
		} else if unresolved != .Not_Exist {
			return {}, unresolved
		}
	}
	if options.keeps_mode {
		info, unknown := os.stat(target, context.temp_allocator)
		if unknown == nil {
			replacement.kept_mode = info.mode
		} else if unknown != .Not_Exist {
			return {}, unknown
		}
	}
	directory, name := os.split_path(target)
	if name == "" || name == "." || name == ".." {
		return {}, .Invalid_Path
	}
	mode := os.Permissions_Default_File if options.keeps_mode else {.Read_User, .Write_User}
	for {
		// The process's id tells it from another's, the count from another thread's.
		beside := fmt.tprintf(".%s.%d-%d.tmp", name, os.get_pid(), sync.atomic_add(&count, 1))
		if directory != "" {
			beside, _ = os.join_path({directory, beside}, context.temp_allocator)
		}
		replacement.file, err = os.open(beside, {.Write, .Create, .Excl}, mode)
		if err == .Exist {
			// Left by a process of this id that crashed.
			continue
		}
		if err == nil {
			replacement.target = strings.clone(target, allocator)
			replacement.beside = strings.clone(beside, allocator)
			replacement.durability = options.durability
		}
		return replacement, err
	}
}

// Puts what was written in the target's place, or, failing that, removes it.
commit :: proc(replacement: ^Replacement, allocator := context.allocator) -> (err: os.Error) {
	defer abandon(replacement, allocator)
	if mode, is_kept := replacement.kept_mode.?; is_kept {
		os.fchange_mode(replacement.file, mode) or_return
	}
	if replacement.durability != .Unsynced {
		os.sync(replacement.file) or_return
	}
	// Windows renames only a closed file.
	file := replacement.file
	replacement.file = nil
	os.close(file) or_return
	rename_onto(replacement.beside, replacement.target) or_return
	delete(replacement.beside, allocator)
	replacement.beside = ""
	if replacement.durability == .File_And_Name {
		return sync_directory(os.dir(replacement.target))
	}
	return nil
}

// Removes what was written; the target is as it was. Nothing after a commit.
abandon :: proc(replacement: ^Replacement, allocator := context.allocator) {
	if replacement.file != nil {
		os.close(replacement.file)
	}
	if replacement.beside != "" {
		os.remove(replacement.beside)
	}
	delete(replacement.beside, allocator)
	delete(replacement.target, allocator)
	replacement^ = {}
}

replace_file :: proc(path: string, bytes: []byte, options: Replace_Options) -> (err: os.Error) {
	replacement := begin_replacement(path, options) or_return
	defer abandon(&replacement)
	_ = os.write(replacement.file, bytes) or_return
	return commit(&replacement)
}

// Which file a path leads to: another at the same path has another identity.
File_Identity :: struct {
	dev: u64,
	ino: u64,
}

// The path of a file on Windows as other programs take it, from the form the system
// gives (`\\?\C:\...`, `\\?\UNC\server\share\...`). False when `path` is not in that
// form or no other names the file: it is too long, or has a part the plain form
// reads as something else. Allocated in `allocator`.
@(private)
plain_windows_path :: proc(
	path: string,
	allocator := context.allocator,
) -> (
	plain: string,
	ok: bool,
) {
	LONGEST :: 259
	RESERVED := [?]string{"CON", "PRN", "AUX", "NUL"}
	NUMBERED := [?]string{"COM", "LPT"}
	strings.has_prefix(path, `\\?\`) or_return
	rest := path[len(`\\?\`):]
	start := ""
	if strings.has_prefix(rest, `UNC\`) {
		rest = rest[len(`UNC\`):]
		start = `\\`
	} else {
		(len(rest) >= 2 && rest[1] == ':' && (len(rest) == 2 || rest[2] == '\\')) or_return
		letter := rest[0] | 0x20
		('a' <= letter && letter <= 'z') or_return
		start, rest = rest[:2], rest[2:]
	}
	(len(start) + len(rest) <= LONGEST && !strings.contains(rest, "/")) or_return
	parts := rest
	for part in strings.split_iterator(&parts, `\`) {
		if part == "" {
			continue
		}
		(part[len(part) - 1] != '.' && part[len(part) - 1] != ' ') or_return
		stem, _, _ := strings.partition(part, ".")
		stem = strings.trim_right_space(stem)
		for name in RESERVED {
			(!strings.equal_fold(stem, name)) or_return
		}
		for name in NUMBERED {
			is_device :=
				len(stem) == 4 && strings.equal_fold(stem[:3], name) && '1' <= stem[3] && stem[3] <= '9'
			(!is_device) or_return
		}
	}
	return strings.concatenate({start, rest}, allocator), true
}
