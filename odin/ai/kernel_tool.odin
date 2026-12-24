package ai

import "core:fmt"
import "core:strconv"
import "core:strings"

// The one tool a model is given.
KERNEL_TOOL_NAME :: "eval"

Kernel_Language :: enum {
	Scheme,
	Python,
}

// What the cells of the tool `name` are written in. Sessions saved before the
// kernel moved to Scheme hold Python ones, under any of its names.
kernel_tool_language :: proc(name: string) -> (language: Kernel_Language, ok: bool) {
	switch name {
	case KERNEL_TOOL_NAME:
		return .Scheme, true
	case "python_repl", "python", "ipython":
		return .Python, true
	}
	return nil, false
}

// The row that ends a cell's edit diff that was cut short: how many added and
// removed lines it leaves out.
Diff_Cut :: struct {
	added:   u64,
	removed: u64,
}

@(private = "file")
CUT_PREFIX :: "\u2026 diff cut: "

diff_cut_text :: proc(cut: Diff_Cut, allocator := context.allocator) -> string {
	lines := cut.added + cut.removed
	return fmt.aprintf(
		"%s%d more %s (+%d -%d)",
		CUT_PREFIX,
		lines,
		"line" if lines == 1 else "lines",
		cut.added,
		cut.removed,
		allocator = allocator,
	)
}

// False for a row that is not exactly what `diff_cut_text` writes.
parse_diff_cut :: proc(row: string) -> (cut: Diff_Cut, ok: bool) {
	strings.has_prefix(row, CUT_PREFIX) or_return
	_, _, totals := strings.partition(row[len(CUT_PREFIX):], " (+")
	strings.has_suffix(totals, ")") or_return
	added, _, removed := strings.partition(totals[:len(totals) - 1], " -")
	cut.added = strconv.parse_u64_of_base(added, 10) or_return
	cut.removed = strconv.parse_u64_of_base(removed, 10) or_return
	return cut, diff_cut_text(cut, context.temp_allocator) == row
}
