package main

// Tree-sitter (the C library) and OMP's structural search (crates/ast, ast-grep-core):
// the one owner of syntax trees in this program.
//
// Linking: libtree-sitter is linked (system:tree-sitter, like libcurl and SQLite); grammar
// parsers are loaded at run time with dlopen, in the host only. A grammar is a few MB of
// generated tables per language, versioned apart from the library, and users add
// languages by dropping a parser in a directory (OMP itself links 17 and fetches the rest
// as WebAssembly on demand); linking them would tie the build to a fixed set and its
// sources. Grammar files come only from trusted configuration, never from a project or a
// cell: $OMP_GRAMMAR_PATH (":"-separated directories), $OMP_DATA/grammars (default
// ~/.omp/native/grammars), then the system library path (libtree-sitter-<name>.so). In a
// directory a grammar is <name>.so, libtree-sitter-<name>.so, tree-sitter-<name>.so or
// <name>/parser (a Nix tree-sitter-grammars output), exporting tree_sitter_<name>.
//
// Where it runs: the "ast" capability (capabilities.odin) parses and matches in the host,
// under the session's policy: files are read beneath the root like every other read, and
// no grammar code is mapped into workers (a cell cannot choose what gets loaded). The
// matcher runs natively over the tree-sitter trees rather than in Janet over an exported
// tree: a repository scan parses thousands of files whose nodes would all have to be
// copied into Janet values only to be compared and dropped; here only the matches leave.
//
// Ownership: grammars stay loaded for the process (the cache below, behind a mutex, as
// cells of several sessions search at once). Parsers, trees and cursors are created and
// released by the procedure that uses them (defer); everything else a search allocates is
// in the temp allocator, which the capability's caller frees after replying.
//
//   "ast" path globs excludes flags lang patterns limit
//     -> JSON {"searched": n, "stopped": s?, "limit": bool, "warnings": [..], "missing": [languages without a grammar],
//              "files": [{"path", "lang", "tag", "matches": [{"p" pattern index, "s" "e"
//              bytes, "sl" "sc" "el" "ec" 1-based lines and character columns, "text",
//              "vars": [[name, [s, e, text]]], "multi": [[name, [[s, e, text]...]]]}]}]}
//     patterns are NUL-separated; lang "" infers each file's language from its name;
//     flags as for "walk" (h hidden, g gitignore).
import "base:runtime"
import "core:c"
import "core:dynlib"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:time"
import "core:unicode/utf8"

foreign import treesitter "system:tree-sitter"

TS_Language :: struct {}
TS_Parser :: struct {}
TS_Tree :: struct {}

TS_Point :: struct {
	row, column: u32,
}

TS_Node :: struct {
	ctx:  [4]u32,
	id:   rawptr,
	tree: rawptr,
}

TS_Tree_Cursor :: struct {
	tree: rawptr,
	id:   rawptr,
	ctx:  [3]u32,
}

TS_Input :: struct {
	payload:  rawptr,
	read:     proc "c" (payload: rawptr, byte_index: u32, position: TS_Point, bytes_read: ^u32) -> [^]u8,
	encoding: c.int, // 0: UTF-8
	decode:   rawptr,
}

TS_Parse_State :: struct {
	payload:             rawptr,
	current_byte_offset: u32,
	has_error:           bool,
}

TS_Parse_Options :: struct {
	payload:           rawptr,
	progress_callback: proc "c" (state: ^TS_Parse_State) -> bool,
}

@(default_calling_convention = "c")
foreign treesitter {
	ts_parser_new :: proc() -> ^TS_Parser ---
	ts_parser_delete :: proc(self: ^TS_Parser) ---
	ts_parser_set_language :: proc(self: ^TS_Parser, language: ^TS_Language) -> bool ---
	ts_parser_parse_with_options :: proc(self: ^TS_Parser, old_tree: ^TS_Tree, input: TS_Input, options: TS_Parse_Options) -> ^TS_Tree ---
	ts_tree_delete :: proc(self: ^TS_Tree) ---
	ts_tree_root_node :: proc(self: ^TS_Tree) -> TS_Node ---
	ts_node_symbol :: proc(self: TS_Node) -> u16 ---
	ts_node_type :: proc(self: TS_Node) -> cstring ---
	ts_node_start_byte :: proc(self: TS_Node) -> u32 ---
	ts_node_end_byte :: proc(self: TS_Node) -> u32 ---
	ts_node_start_point :: proc(self: TS_Node) -> TS_Point ---
	ts_node_end_point :: proc(self: TS_Node) -> TS_Point ---
	ts_node_is_named :: proc(self: TS_Node) -> bool ---
	ts_node_is_missing :: proc(self: TS_Node) -> bool ---
	ts_node_is_error :: proc(self: TS_Node) -> bool ---
	ts_node_has_error :: proc(self: TS_Node) -> bool ---
	ts_node_child_count :: proc(self: TS_Node) -> u32 ---
	ts_node_child :: proc(self: TS_Node, index: u32) -> TS_Node ---
	ts_node_is_extra :: proc(self: TS_Node) -> bool ---
	ts_tree_cursor_new :: proc(node: TS_Node) -> TS_Tree_Cursor ---
	ts_tree_cursor_delete :: proc(self: ^TS_Tree_Cursor) ---
	ts_tree_cursor_current_node :: proc(self: ^TS_Tree_Cursor) -> TS_Node ---
	ts_tree_cursor_goto_first_child :: proc(self: ^TS_Tree_Cursor) -> bool ---
	ts_tree_cursor_goto_next_sibling :: proc(self: ^TS_Tree_Cursor) -> bool ---
	ts_tree_cursor_goto_parent :: proc(self: ^TS_Tree_Cursor) -> bool ---
	ts_tree_cursor_current_field_name :: proc(self: ^TS_Tree_Cursor) -> cstring ---
	ts_language_abi_version :: proc(self: ^TS_Language) -> u32 ---
}

TS_MIN_ABI :: 13
TS_MAX_ABI :: 15
MAX_AST_FILE :: 8 * 1024 * 1024 // larger files are skipped with a warning
MAX_AST_MATCHES :: 10_000       // matches kept per search before it reports its limit
MAX_AST_OUTPUT :: 16 * 1024 * 1024
MAX_AST_STEPS :: 5_000_000      // matcher steps per file (backtracking over $$$ is bounded)

// A language: OMP's canonical name, its grammar's name (file and tree_sitter_<grammar>),
// the character its patterns write metavariables with (pre_process_pattern: languages
// whose identifiers cannot hold "$"), and the names and extensions that select it.
Ast_Language :: struct {
	name:       string,
	grammar:    string,
	expando:    rune,
	extensions: []string,
	aliases:    []string,
}

AST_LANGUAGES := [?]Ast_Language {
	{"bash", "bash", '$', {"bash", "bats", "cgi", "command", "env", "fcgi", "ksh", "sh", "tmux", "tool", "zsh"}, {"bash", "sh", "zsh", "ksh", "bats"}},
	{"c", "c", '𐀀', {"c", "h"}, {"c", "h"}},
	{"cpp", "cpp", '𐀀', {"cc", "hpp", "cpp", "c++", "hh", "cxx", "cu", "cuh", "ino"}, {"cpp", "c++", "cc", "cxx", "hh", "hpp", "cu", "cuh", "ino"}},
	{"css", "css", '_', {"css", "scss"}, {"css"}},
	{"go", "go", 'µ', {"go"}, {"go", "golang"}},
	{"html", "html", '$', {"html", "htm", "xhtml"}, {"html"}},
	{"java", "java", '$', {"java"}, {"java"}},
	{"javascript", "javascript", '$', {"cjs", "js", "mjs", "jsx"}, {"javascript", "js", "jsx", "mjs", "cjs"}},
	{"json", "json", '$', {"json"}, {"json"}},
	{"lua", "lua", '$', {"lua"}, {"lua"}},
	{"markdown", "markdown", '$', {"md", "markdown", "mdx"}, {"markdown", "md", "mdx"}},
	{"python", "python", 'µ', {"py", "py3", "pyi"}, {"python", "py"}},
	{"ruby", "ruby", 'µ', {"rb", "rbw", "gemspec"}, {"ruby", "rb"}},
	{"rust", "rust", 'µ', {"rs"}, {"rust", "rs"}},
	{"toml", "toml", '$', {"toml"}, {"toml"}},
	{"tsx", "tsx", '$', {"tsx"}, {"tsx"}},
	{"typescript", "typescript", '$', {"ts", "cts", "mts"}, {"typescript", "ts", "mts", "cts"}},
	{"yaml", "yaml", '$', {"yaml", "yml"}, {"yaml", "yml"}},
}

// The language an alias names (OMP's from_alias), or nil.
ast_language_by_alias :: proc(alias: string) -> ^Ast_Language {
	lowered := strings.to_lower(strings.trim_space(alias), context.temp_allocator)
	for &l in AST_LANGUAGES do for a in l.aliases do if a == lowered do return &l
	return nil
}

// The language of a file name (OMP's from_extension, for the languages above), or nil.
ast_language_by_path :: proc(path: string) -> ^Ast_Language {
	name := path[strings.last_index_byte(path, '/') + 1:]
	stem := strings.trim_prefix(name, ".")
	switch stem {
	case "zshrc", "zshenv", "zprofile", "zlogin", "zlogout", "zsh_aliases", "bashrc", "bash_profile", "bash_login", "bash_logout", "bash_aliases", "profile", "kshrc", "mkshrc", "shrc":
		return ast_language_by_alias("bash")
	}
	dot := strings.last_index_byte(name, '.')
	if dot <= 0 do return nil
	ext := name[dot + 1:]
	if ext == "C" || ext == "H" do return ast_language_by_alias("cpp")
	lowered := strings.to_lower(ext, context.temp_allocator)
	for &l in AST_LANGUAGES do for e in l.extensions do if e == lowered do return &l
	return nil
}

ast_supported_list :: proc() -> string {
	names := make([dynamic]string, context.temp_allocator)
	for l in AST_LANGUAGES do for a in l.aliases do append(&names, a)
	slice.sort(names[:])
	return strings.join(names[:], ", ", context.temp_allocator)
}

// ---------------------------------------------------------------------------
// Grammars

@(private = "file")
Grammar :: struct {
	language: ^TS_Language,
	failure:  string, // why it cannot be used (heap)
}

@(private = "file")
grammars: map[string]Grammar
@(private = "file")
grammars_lock: sync.Mutex

@(private = "file")
grammar_dirs :: proc() -> []string {
	dirs := make([dynamic]string, context.temp_allocator)
	for dir in strings.split(os.get_env("OMP_GRAMMAR_PATH", context.temp_allocator), ":", context.temp_allocator) {
		if dir != "" do append(&dirs, dir)
	}
	if data := omp_data_dir(); data != "" do append(&dirs, strings.concatenate({data, "/grammars"}, context.temp_allocator))
	return dirs[:]
}

// The first grammar file for name in the configured directories, or "".
@(private = "file")
grammar_file :: proc(name: string) -> string {
	for dir in grammar_dirs() {
		for candidate in ([?]string{
				strings.concatenate({dir, "/", name, ".so"}, context.temp_allocator),
				strings.concatenate({dir, "/libtree-sitter-", name, ".so"}, context.temp_allocator),
				strings.concatenate({dir, "/tree-sitter-", name, ".so"}, context.temp_allocator),
				strings.concatenate({dir, "/", name, "/parser"}, context.temp_allocator),
			}) {
			if os.exists(candidate) do return candidate
		}
	}
	return ""
}

// The tree-sitter language of l, loading its grammar on first use; nil and why not.
ast_grammar :: proc(l: ^Ast_Language) -> (^TS_Language, string) {
	sync.mutex_lock(&grammars_lock)
	defer sync.mutex_unlock(&grammars_lock)
	if g, cached := grammars[l.grammar]; cached do return g.language, g.failure
	h := runtime.heap_allocator()
	// The cache outlives the capability's context, whose allocator is freed after each reply.
	if grammars == nil do grammars = make(map[string]Grammar, h)
	g: Grammar
	path := grammar_file(l.grammar)
	library: dynlib.Library
	loaded := false
	if path != "" {
		library, loaded = dynlib.load_library(path)
	} else {
		library, loaded = dynlib.load_library(strings.concatenate({"libtree-sitter-", l.grammar, ".so"}, context.temp_allocator))
	}
	if !loaded {
		g.failure = strings.concatenate({"no ", l.name, " grammar is installed (see OMP_GRAMMAR_PATH)"}, h)
	} else {
		entry, found := dynlib.symbol_address(library, strings.concatenate({"tree_sitter_", l.grammar}, context.temp_allocator))
		if !found {
			g.failure = strings.concatenate({"the ", l.name, " grammar has no tree_sitter_", l.grammar}, h)
		} else {
			language := (proc "c" () -> ^TS_Language)(entry)()
			abi := ts_language_abi_version(language)
			if abi < TS_MIN_ABI || abi > TS_MAX_ABI {
				g.failure = strings.concatenate({"the ", l.name, " grammar's ABI version is not supported by this tree-sitter"}, h)
			} else {
				g.language = language
			}
		}
	}
	// A loaded library stays mapped for the process, whether or not it was usable.
	grammars[strings.clone(l.grammar, h)] = g
	return g.language, g.failure
}

// Whether a grammar for l is available, without loading it.
ast_grammar_present :: proc(l: ^Ast_Language) -> bool {
	sync.mutex_lock(&grammars_lock)
	g, cached := grammars[l.grammar]
	sync.mutex_unlock(&grammars_lock)
	if cached do return g.language != nil
	return grammar_file(l.grammar) != "" || ast_grammar_loads_from_system(l)
}

@(private = "file")
ast_grammar_loads_from_system :: proc(l: ^Ast_Language) -> bool {
	language, _ := ast_grammar(l)
	return language != nil
}

// (native/ast-languages): the canonical names of the languages whose grammar is available.
native_ast_languages :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 0)
	out := janet_array(i32(len(AST_LANGUAGES)))
	for &l in AST_LANGUAGES do if ast_grammar_present(&l) do janet_array_push(out, jstring(l.name))
	free_all(context.temp_allocator)
	return janet_wrap_array(out)
}

// ---------------------------------------------------------------------------
// Parsing

@(private = "file")
Parse_Input :: struct {
	data:     []u8,
	deadline: time.Time,
}

@(private = "file")
read_input :: proc "c" (payload: rawptr, byte_index: u32, position: TS_Point, bytes_read: ^u32) -> [^]u8 {
	input := (^Parse_Input)(payload)
	if int(byte_index) >= len(input.data) {
		bytes_read^ = 0
		return nil
	}
	bytes_read^ = u32(len(input.data) - int(byte_index))
	return &input.data[byte_index]
}

@(private = "file")
parse_progress :: proc "c" (state: ^TS_Parse_State) -> bool {
	input := (^Parse_Input)(state.payload)
	return interrupted() || time.diff(time.now(), input.deadline) <= 0
}

// The tree of data in language, or nil when parsing stopped (deadline, cancellation).
// The caller owns the tree (ts_tree_delete).
ast_parse :: proc(language: ^TS_Language, data: []u8, deadline: time.Time) -> ^TS_Tree {
	parser := ts_parser_new()
	defer ts_parser_delete(parser)
	if !ts_parser_set_language(parser, language) do return nil
	input := Parse_Input{data, deadline}
	return ts_parser_parse_with_options(parser, nil, TS_Input{payload = &input, read = read_input}, TS_Parse_Options{payload = &input, progress_callback = parse_progress})
}

@(private = "file")
read_heap :: proc(fd: linux.Fd) -> ([]u8, string) {
	context.allocator = runtime.heap_allocator()
	return read_regular(fd, MAX_AST_FILE)
}

// The children of node, in order.
@(private = "file")
children :: proc(node: TS_Node, allocator := context.temp_allocator) -> []TS_Node {
	out := make([dynamic]TS_Node, 0, ts_node_child_count(node), allocator)
	cursor := ts_tree_cursor_new(node)
	defer ts_tree_cursor_delete(&cursor)
	if ts_tree_cursor_goto_first_child(&cursor) {
		for {
			append(&out, ts_tree_cursor_current_node(&cursor))
			if !ts_tree_cursor_goto_next_sibling(&cursor) do break
		}
	}
	return out[:]
}

@(private = "file")
node_text :: proc(src: []u8, node: TS_Node) -> string {
	return string(src[ts_node_start_byte(node):ts_node_end_byte(node)])
}

// ---------------------------------------------------------------------------
// Patterns (ast-grep-core's Pattern: the snippet parsed in the file's language)

@(private = "file")
Pat_Kind :: enum u8 {
	Terminal, // a leaf: same kind and text
	Internal, // same kind, children matched in order
	Single,   // $NAME ($$NAME also unnamed nodes; $_ binds nothing)
	Multi,    // $$$NAME, $$$ (zero or more siblings)
}

@(private = "file")
Pat :: struct {
	kind:     Pat_Kind,
	symbol:   u16,
	named:    bool,
	text:     string,
	name:     string, // the captured name; "" binds nothing
	children: []Pat,
}

@(private = "file")
Compiled :: struct {
	root:    Pat,
	failure: string, // "Invalid pattern: ..." when it does not compile here
	warning: string, // compiled, but its tree holds an ERROR node
}

// $X with the language's metavariable character (OMP's pre_process_pattern).
@(private = "file")
pre_process :: proc(expando: rune, query: string) -> string {
	if expando == '$' do return query
	b := strings.builder_make(context.temp_allocator)
	dollars := 0
	sigils :: proc(b: ^strings.Builder, n: int, r: rune) {for _ in 0 ..< n do strings.write_rune(b, r)}
	for r in query {
		if r == '$' {
			dollars += 1
			continue
		}
		replace := r >= 'A' && r <= 'Z' || r == '_' || dollars == 3
		sigils(&b, dollars, expando if replace else '$')
		dollars = 0
		strings.write_rune(&b, r)
	}
	sigils(&b, dollars, expando if dollars == 3 else '$')
	return strings.to_string(b)
}

@(private = "file")
meta_char :: proc(r: rune) -> bool {return r >= 'A' && r <= 'Z' || r == '_' || r >= '0' && r <= '9'}

// The metavariable a pattern node's whole text spells (extract_meta_var), if any.
@(private = "file")
meta_var :: proc(text: string, sigil: rune) -> (kind: Pat_Kind, name: string, named: bool, ok: bool) {
	one := utf8.runes_to_string({sigil}, context.temp_allocator)
	ellipsis := strings.repeat(one, 3, context.temp_allocator)
	if text == ellipsis do return .Multi, "", false, true
	if strings.has_prefix(text, ellipsis) {
		rest := text[len(ellipsis):]
		for r in rest do if !meta_char(r) do return
		return .Multi, ("" if strings.has_prefix(rest, "_") else rest), false, true
	}
	if !strings.has_prefix(text, one) do return
	rest := text[len(one):]
	named = true
	if strings.has_prefix(rest, one) do rest, named = rest[len(one):], false
	if rest == "" || !(rest[0] >= 'A' && rest[0] <= 'Z' || rest[0] == '_') do return
	for r in rest do if !meta_char(r) do return
	return .Single, ("" if strings.has_prefix(rest, "_") else rest), named, true
}

@(private = "file")
convert :: proc(src: []u8, node: TS_Node, sigil: rune) -> Pat {
	text := node_text(src, node)
	if kind, name, named, is_var := meta_var(text, sigil); is_var {
		return Pat{kind = kind, name = name, named = named}
	}
	if ts_node_child_count(node) == 0 {
		return Pat{kind = .Terminal, symbol = ts_node_symbol(node), named = ts_node_is_named(node), text = text}
	}
	kids := make([dynamic]Pat, context.temp_allocator)
	for child in children(node) do if !ts_node_is_missing(child) do append(&kids, convert(src, child, sigil))
	return Pat{kind = .Internal, symbol = ts_node_symbol(node), named = ts_node_is_named(node), children = kids[:]}
}

// A node with one child, or a second one that is missing or kindless (is_single_node).
@(private = "file")
single_node :: proc(node: TS_Node) -> bool {
	switch ts_node_child_count(node) {
	case 1: return true
	case 2:
		second := ts_node_child(node, 1)
		return ts_node_is_missing(second) || len(string(ts_node_type(second))) == 0
	}
	return false
}

@(private = "file")
find_kind :: proc(node: TS_Node, kind: string) -> (TS_Node, bool) {
	if string(ts_node_type(node)) == kind do return node, true
	for child in children(node) do if found, ok := find_kind(child, kind); ok do return found, true
	return {}, false
}

// JSON fragments ("key": $V) wrapped in an object, bare metavariables quoted (ops.rs).
@(private = "file")
quote_bare_metavars :: proc(pattern: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	in_string := false
	i := 0
	for i < len(pattern) {
		ch := pattern[i]
		if ch == '"' && (i == 0 || pattern[i - 1] != '\\') {
			in_string = !in_string
			strings.write_byte(&b, '"')
			i += 1
			continue
		}
		if ch == '$' && !in_string {
			start := i
			i += 1
			if strings.has_prefix(pattern[i:], "$$") do i += 2
			for i < len(pattern) && (meta_char(rune(pattern[i])) || pattern[i] >= 'a' && pattern[i] <= 'z') do i += 1
			strings.write_byte(&b, '"')
			strings.write_string(&b, pattern[start:i])
			strings.write_byte(&b, '"')
			continue
		}
		strings.write_byte(&b, ch)
		i += 1
	}
	return strings.to_string(b)
}

// One line of at most 48 columns naming a pattern in a warning (error_node_warning).
@(private = "file")
pattern_preview :: proc(pattern: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	width := 0
	for r in pattern {
		escaped := r < ' ' || r == 0x7F
		piece := strings.concatenate({"\\u{", strconv.write_int(make([]u8, 16, context.temp_allocator), i64(r), 16), "}"}, context.temp_allocator) if escaped else utf8.runes_to_string({r}, context.temp_allocator)
		w := len(piece) if escaped else 1
		if width + w > 48 {
			strings.write_string(&b, "…")
			break
		}
		strings.write_string(&b, piece)
		width += w
	}
	return strings.to_string(b)
}

@(private = "file")
compile_pattern :: proc(pattern: string, l: ^Ast_Language, language: ^TS_Language, deadline: time.Time) -> Compiled {
	processed := pre_process(l.expando, pattern)
	data := transmute([]u8)processed
	tree := ast_parse(language, data, deadline)
	if tree == nil do return Compiled{failure = "Invalid pattern: Tree-Sitter fails to parse the pattern."}
	defer ts_tree_delete(tree)
	root := ts_tree_root_node(tree)
	if ts_node_child_count(root) == 0 {
		return Compiled{failure = strings.concatenate({"Invalid pattern: No AST root is detected. Please check the pattern source `", pattern, "`."}, context.temp_allocator)}
	}
	if !single_node(root) {
		if l.name == "json" {
			wrapped := strings.concatenate({"{ ", quote_bare_metavars(pattern), " }"}, context.temp_allocator)
			wrapped_data := transmute([]u8)wrapped
			wrapped_tree := ast_parse(language, wrapped_data, deadline)
			if wrapped_tree != nil {
				defer ts_tree_delete(wrapped_tree)
				if pair, found := find_kind(ts_tree_root_node(wrapped_tree), "pair"); found {
					return Compiled{root = convert(wrapped_data, pair, '$')}
				}
			}
		}
		return Compiled{failure = strings.concatenate({"Invalid pattern: Multiple AST nodes are detected. Please check the pattern source `", pattern, "`."}, context.temp_allocator)}
	}
	node := root
	for single_node(node) {
		// A metavariable stands for the whole node that spells it.
		if _, _, _, is_var := meta_var(node_text(data, node), l.expando); is_var do break
		node = ts_node_child(node, 0)
	}
	compiled := Compiled{root = convert(data, node, l.expando)}
	if ts_node_is_error(node) || ts_node_has_error(node) {
		compiled.warning = strings.concatenate({pattern_preview(pattern), ": pattern is not valid ", l.name, " on its own (contains an ERROR node); matches may be missing or unexpected"}, context.temp_allocator)
	}
	return compiled
}

// ---------------------------------------------------------------------------
// Matching (ast-grep-core's match_tree, "smart" strictness: every pattern node must
// match; unnamed nodes of the code may be skipped, and trailing ones are). Unlike
// ast-grep's single forward pass, $$$ backtracks: it takes as few siblings as lets the
// rest of the pattern match, so `f($$$A, $B)` binds the last argument to $B.

@(private = "file")
Binding :: struct {
	name:  string,
	node:  TS_Node,
	nodes: []TS_Node,
	multi: bool,
}

@(private = "file")
Matcher :: struct {
	src:     []u8,
	env:     [dynamic]Binding,
	steps:   int,
	scratch: virtual.Arena, // children lists of one attempt; freed after each
}

// Structural equality of two nodes (does_node_match_exactly): kinds, and texts of leaves.
@(private = "file")
same_tree :: proc(m: ^Matcher, a, b: TS_Node) -> bool {
	if a.id == b.id do return true
	if ts_node_symbol(a) != ts_node_symbol(b) do return false
	na, nb := ts_node_child_count(a), ts_node_child_count(b)
	if na != nb do return false
	if na == 0 do return node_text(m.src, a) == node_text(m.src, b)
	ka, kb := children(a, virtual.arena_allocator(&m.scratch)), children(b, virtual.arena_allocator(&m.scratch))
	for i in 0 ..< len(ka) do if !same_tree(m, ka[i], kb[i]) do return false
	return true
}

@(private = "file")
bind_single :: proc(m: ^Matcher, name: string, node: TS_Node) -> bool {
	if name == "" do return true
	for b in m.env do if b.name == name && !b.multi do return same_tree(m, b.node, node)
	append(&m.env, Binding{name = name, node = node})
	return true
}

@(private = "file")
bind_multi :: proc(m: ^Matcher, name: string, nodes: []TS_Node) -> bool {
	if name == "" do return true
	for b in m.env {
		if b.name != name || !b.multi do continue
		if len(b.nodes) != len(nodes) do return false
		for i in 0 ..< len(nodes) do if !same_tree(m, b.nodes[i], nodes[i]) do return false
		return true
	}
	append(&m.env, Binding{name = name, nodes = nodes, multi = true})
	return true
}

@(private = "file")
match_node :: proc(m: ^Matcher, p: ^Pat, node: TS_Node) -> bool {
	m.steps += 1
	if m.steps > MAX_AST_STEPS do return false
	switch p.kind {
	case .Single, .Multi:
		if p.kind == .Single && p.named && !ts_node_is_named(node) do return false
		return bind_single(m, p.name, node)
	case .Terminal:
		return ts_node_symbol(node) == p.symbol && node_text(m.src, node) == p.text
	case .Internal:
		if ts_node_symbol(node) != p.symbol do return false
		return match_seq(m, p.children, children(node, virtual.arena_allocator(&m.scratch)))
	}
	return false
}

@(private = "file")
match_seq :: proc(m: ^Matcher, goals: []Pat, cands: []TS_Node) -> bool {
	m.steps += 1
	if m.steps > MAX_AST_STEPS do return false
	if len(goals) == 0 do return true // trailing nodes of the code are skipped
	goal := &goals[0]
	if goal.kind == .Multi {
		// A final $$$ takes the rest (match_ellipsis with nothing after it).
		if len(goals) == 1 do return bind_multi(m, goal.name, cands)
		for k in 0 ..= len(cands) {
			mark := len(m.env)
			if bind_multi(m, goal.name, cands[:k]) && match_seq(m, goals[1:], cands[k:]) do return true
			resize(&m.env, mark)
			if m.steps > MAX_AST_STEPS do return false
		}
		return false
	}
	if len(cands) == 0 do return false
	mark := len(m.env)
	if match_node(m, goal, cands[0]) && match_seq(m, goals[1:], cands[1:]) do return true
	resize(&m.env, mark)
	// An unnamed node of the code (punctuation, keywords) may be skipped.
	return !ts_node_is_named(cands[0]) && match_seq(m, goals, cands[1:])
}

// ---------------------------------------------------------------------------
// The "ast" capability

// 1-based line and character column of a byte offset, from the node's point.
@(private = "file")
position :: proc(src: []u8, offset: u32, point: TS_Point) -> (line, column: int) {
	line_start := int(offset) - int(point.column)
	return int(point.row) + 1, utf8.rune_count(src[max(line_start, 0):offset]) + 1
}

@(private = "file")
write_capture :: proc(b: ^strings.Builder, src: []u8, node: TS_Node) {
	strings.write_byte(b, '[')
	strings.write_int(b, int(ts_node_start_byte(node)))
	strings.write_byte(b, ',')
	strings.write_int(b, int(ts_node_end_byte(node)))
	strings.write_byte(b, ',')
	write_json_string(b, node_text(src, node))
	strings.write_byte(b, ']')
}

@(private = "file")
write_match :: proc(b: ^strings.Builder, m: ^Matcher, index: int, node: TS_Node) {
	start, end := ts_node_start_byte(node), ts_node_end_byte(node)
	sl, sc := position(m.src, start, ts_node_start_point(node))
	el, ec := position(m.src, end, ts_node_end_point(node))
	strings.write_string(b, `{"p":`)
	strings.write_int(b, index)
	for field in ([?]struct {
			key:   string,
			value: int,
		}{{`,"s":`, int(start)}, {`,"e":`, int(end)}, {`,"sl":`, sl}, {`,"sc":`, sc}, {`,"el":`, el}, {`,"ec":`, ec}}) {
		strings.write_string(b, field.key)
		strings.write_int(b, field.value)
	}
	strings.write_string(b, `,"text":`)
	write_json_string(b, node_text(m.src, node))
	strings.write_string(b, `,"vars":[`)
	first := true
	for binding in m.env do if !binding.multi {
		if !first do strings.write_byte(b, ',')
		first = false
		strings.write_byte(b, '[')
		write_json_string(b, binding.name)
		strings.write_byte(b, ',')
		write_capture(b, m.src, binding.node)
		strings.write_byte(b, ']')
	}
	strings.write_string(b, `],"multi":[`)
	first = true
	for binding in m.env do if binding.multi {
		if !first do strings.write_byte(b, ',')
		first = false
		strings.write_byte(b, '[')
		write_json_string(b, binding.name)
		strings.write_string(b, ",[")
		for n, i in binding.nodes {
			if i > 0 do strings.write_byte(b, ',')
			write_capture(b, m.src, n)
		}
		strings.write_string(b, "]]")
	}
	strings.write_string(b, "]}")
}

// Every node of tree, in preorder, tried against each pattern; matches written to b.
@(private = "file")
match_tree :: proc(b: ^strings.Builder, src: []u8, tree: ^TS_Tree, patterns: []^Compiled, indexes: []int, found: ^int, deadline: time.Time) -> (exhausted: bool) {
	m := Matcher{src = src, env = make([dynamic]Binding, context.temp_allocator)}
	if virtual.arena_init_growing(&m.scratch) != nil do return true
	defer virtual.arena_destroy(&m.scratch)
	cursor := ts_tree_cursor_new(ts_tree_root_node(tree))
	defer ts_tree_cursor_delete(&cursor)
	visited := 0
	for {
		node := ts_tree_cursor_current_node(&cursor)
		visited += 1
		if visited % 4096 == 0 && (interrupted() || time.diff(time.now(), deadline) <= 0) do return true
		for compiled, k in patterns {
			root := &compiled.root
			if (root.kind == .Terminal || root.kind == .Internal) && ts_node_symbol(node) != root.symbol do continue
			clear(&m.env)
			matched := match_node(&m, root, node)
			if matched {
				if found^ > 0 do strings.write_byte(b, ',')
				write_match(b, &m, indexes[k], node)
				found^ += 1
			}
			virtual.arena_free_all(&m.scratch)
			if !matched do continue
			if found^ >= MAX_AST_MATCHES || strings.builder_len(b^) > MAX_AST_OUTPUT do return true
		}
		if m.steps > MAX_AST_STEPS do return true
		if ts_tree_cursor_goto_first_child(&cursor) do continue
		for !ts_tree_cursor_goto_next_sibling(&cursor) {
			if !ts_tree_cursor_goto_parent(&cursor) do return false
		}
	}
}

// crates/ast SupportLang::parses_as: whether files of a parse as explicit.
@(private = "file")
ast_parses_as :: proc(a, explicit: ^Ast_Language) -> bool {
	switch {
	case a.name == explicit.name: return true
	case a.name == "c": return explicit.name == "cpp"
	case a.name == "javascript": return explicit.name == "typescript" || explicit.name == "tsx"
	case a.name == "typescript": return explicit.name == "tsx"
	}
	return false
}

ast_search :: proc(policy: Policy, path, globs, excludes, flags, lang_name, pattern_text, limit_text: string, deadline: time.Time) -> (bool, string) {
	explicit: ^Ast_Language
	if strings.trim_space(lang_name) != "" {
		explicit = ast_language_by_alias(lang_name)
		if explicit == nil do return false, strings.concatenate({"Unsupported language '", strings.trim_space(lang_name), "'. Supported: ", ast_supported_list()}, context.temp_allocator)
	}
	patterns := strings.split(pattern_text, "\x00", context.temp_allocator)
	file_limit := max(strconv.parse_int(limit_text, 10) or_else 0, 0)
	files, stopped, failure, is_file := walk_files(policy, path, globs, excludes, flags, deadline)
	if failure != "" do return false, failure

	// Patterns compile once per language met; failures and ERROR-node warnings per pair.
	compiled := make(map[string][]Compiled, context.temp_allocator)
	warnings := make([dynamic]string, context.temp_allocator)
	compile_warnings := make([dynamic]string, context.temp_allocator)
	missing := make(map[string]bool, context.temp_allocator)
	out := strings.builder_make(context.temp_allocator)
	strings.write_string(&out, `{"files":[`)
	searched, found, with_matches := 0, 0, 0
	limited := false
	for rel in files {
		if limited || interrupted() || time.diff(time.now(), deadline) <= 0 {
			if !limited && stopped == "" do stopped = "the cell's time ran out" if !interrupted() else "cancelled"
			break
		}
		inferred := ast_language_by_path(rel)
		// An explicit language searches its own files, those it parses (a .js as TypeScript)
		// and files of no known language; a file named as the path is searched as given.
		if explicit != nil && inferred != nil && !is_file && !ast_parses_as(inferred, explicit) do continue
		l := explicit if explicit != nil else inferred
		if l == nil do continue
		// Files of a language without a grammar are skipped and reported once.
		language, _ := ast_grammar(l)
		if language == nil {
			missing[l.name] = true
			continue
		}
		searched += 1
		by_pattern, seen := compiled[l.name]
		if !seen {
			by_pattern = make([]Compiled, len(patterns), context.temp_allocator)
			for p, i in patterns {
				by_pattern[i] = compile_pattern(p, l, language, deadline)
				if by_pattern[i].warning != "" do append(&compile_warnings, by_pattern[i].warning)
			}
			compiled[l.name] = by_pattern
		}
		runnable := make([dynamic]^Compiled, context.temp_allocator)
		indexes := make([dynamic]int, context.temp_allocator)
		for &c, i in by_pattern {
			if c.failure != "" {
				append(&warnings, strings.concatenate({patterns[i], ": ", rel, ": ", c.failure}, context.temp_allocator))
			} else {
				append(&runnable, &c)
				append(&indexes, i)
			}
		}
		if len(runnable) == 0 do continue
		fd, open_err := beneath(policy, rel, {.NONBLOCK})
		if open_err != "" {
			for p in patterns do append(&warnings, strings.concatenate({p, ": ", rel, ": ", open_err}, context.temp_allocator))
			continue
		}
		// File contents are on the heap, released after each file: a scan does not keep them.
		data, read_err := read_heap(fd)
		linux.close(fd)
		if read_err != "" {
			for p in patterns do append(&warnings, strings.concatenate({p, ": ", rel, ": ", read_err}, context.temp_allocator))
			continue
		}
		defer delete(data, runtime.heap_allocator())
		tree := ast_parse(language, data, deadline)
		if tree == nil do continue
		if ts_node_has_error(ts_tree_root_node(tree)) {
			append(&warnings, strings.concatenate({rel, ": parse error (syntax tree contains error nodes)"}, context.temp_allocator))
		}
		entry := strings.builder_make(context.temp_allocator)
		before := found
		exhausted := match_tree(&entry, data, tree, runnable[:], indexes[:], &found, deadline)
		ts_tree_delete(tree)
		if found > before {
			if with_matches > 0 do strings.write_byte(&out, ',')
			with_matches += 1
			strings.write_string(&out, `{"path":`)
			write_json_string(&out, rel)
			strings.write_string(&out, `,"lang":`)
			write_json_string(&out, l.name)
			strings.write_string(&out, `,"tag":`)
			write_json_string(&out, hashline_tag(data))
			strings.write_string(&out, `,"matches":[`)
			// match_tree separates matches by the running count; the first of a file has none.
			text := strings.to_string(entry)
			strings.write_string(&out, strings.trim_prefix(text, ",") if before > 0 else text)
			strings.write_string(&out, "]}")
		}
		if exhausted || (file_limit > 0 && with_matches >= file_limit) do limited = true
	}
	slice.sort(compile_warnings[:])
	strings.write_string(&out, `],"searched":`)
	strings.write_int(&out, searched)
	strings.write_string(&out, `,"limit":`)
	strings.write_string(&out, "true" if limited else "false")
	if stopped != "" {
		strings.write_string(&out, `,"stopped":`)
		write_json_string(&out, stopped)
	}
	strings.write_string(&out, `,"missing":[`)
	names := make([dynamic]string, context.temp_allocator)
	for name in missing do append(&names, name)
	slice.sort(names[:])
	for name, i in names {
		if i > 0 do strings.write_byte(&out, ',')
		write_json_string(&out, name)
	}
	strings.write_string(&out, `],"warnings":[`)
	n := 0
	for list in ([?][]string{compile_warnings[:], warnings[:]}) {
		for w in list {
			if n > 0 do strings.write_byte(&out, ',')
			n += 1
			write_json_string(&out, w)
		}
	}
	strings.write_string(&out, "]}")
	return true, strings.to_string(out)
}

// ---------------------------------------------------------------------------
// The parse tree near given lines, for the edit tool's rules (agent/coding-tools.janet: the
// block a hashline `N*` locator names, the boundary lines an edit preview shows).
//
//   "syntax" path text lines -> "none" when path's language has no grammar or text is
//   empty; else JSON, the nodes in tree order: the root, every node whose lines meet one
//   of lines ("S-E ...", 1-based, inclusive), and every child of a node that meets one.
//   Anonymous leaves (tokens) are left out. A node is
//     [parent, named, extra, has_error, kind, child_fields, start_byte, end_byte,
//      start_row, start_column, end_row, end_column]
//   parent: its parent's index (-1 for the root); child_fields: the field names its
//   children have; rows and columns 0-based, columns in bytes, as tree-sitter gives them.
// The text is given, not read: the caller holds the tagged snapshot it is editing.

@(private = "file")
Line_Range :: struct {
	start, end: int,
}

@(private = "file")
Syntax_Export :: struct {
	out:    strings.Builder,
	ranges: []Line_Range,
	count:  int,
	over:   bool, // out passed MAX_AST_OUTPUT: the export stops
}

@(private = "file")
meets :: proc(ranges: []Line_Range, n: TS_Node) -> bool {
	start, end := int(ts_node_start_point(n).row) + 1, int(ts_node_end_point(n).row) + 1
	for r in ranges do if r.start <= end && r.end >= start do return true
	return false
}

// Writes the cursor's node with parent; its index.
@(private = "file")
export_row :: proc(e: ^Syntax_Export, cursor: ^TS_Tree_Cursor, parent: int) -> int {
	n := ts_tree_cursor_current_node(cursor)
	b := &e.out
	if e.count > 0 do strings.write_byte(b, ',')
	strings.write_byte(b, '[')
	strings.write_int(b, parent)
	for flag in ([?]bool{ts_node_is_named(n), ts_node_is_extra(n), ts_node_has_error(n)}) do strings.write_string(b, ",true" if flag else ",false")
	strings.write_byte(b, ',')
	write_json_string(b, string(ts_node_type(n)))
	fields := make([dynamic]string, context.temp_allocator)
	if ts_tree_cursor_goto_first_child(cursor) {
		for {
			if name := ts_tree_cursor_current_field_name(cursor); name != nil && !slice.contains(fields[:], string(name)) do append(&fields, string(name))
			if !ts_tree_cursor_goto_next_sibling(cursor) do break
		}
		ts_tree_cursor_goto_parent(cursor)
	}
	strings.write_byte(b, ',')
	write_json_string(b, strings.join(fields[:], " ", context.temp_allocator))
	start, end := ts_node_start_point(n), ts_node_end_point(n)
	for v in ([?]u32{ts_node_start_byte(n), ts_node_end_byte(n), start.row, start.column, end.row, end.column}) {
		strings.write_byte(b, ',')
		strings.write_int(b, int(v))
	}
	strings.write_byte(b, ']')
	e.count += 1
	e.over = strings.builder_len(e.out) > MAX_AST_OUTPUT
	return e.count - 1
}

// The cursor's node, and when it meets the lines its children (and theirs, for those that meet).
@(private = "file")
export_tree :: proc(e: ^Syntax_Export, cursor: ^TS_Tree_Cursor, parent: int) {
	index := export_row(e, cursor, parent)
	if e.over || !meets(e.ranges, ts_tree_cursor_current_node(cursor)) || !ts_tree_cursor_goto_first_child(cursor) do return
	for {
		child := ts_tree_cursor_current_node(cursor)
		if meets(e.ranges, child) do export_tree(e, cursor, index)
		else if ts_node_is_named(child) || ts_node_child_count(child) > 0 do export_row(e, cursor, index)
		if e.over || !ts_tree_cursor_goto_next_sibling(cursor) do break
	}
	ts_tree_cursor_goto_parent(cursor)
}

ast_syntax :: proc(path, text, lines: string, deadline: time.Time) -> (bool, string) {
	ranges := make([dynamic]Line_Range, context.temp_allocator)
	for w in strings.fields(lines, context.temp_allocator) {
		dash := strings.index_byte(w, '-')
		start, start_ok := strconv.parse_int(w[:max(dash, 0)], 10)
		end, end_ok := strconv.parse_int(w[dash + 1:], 10)
		if dash < 0 || !start_ok || !end_ok do return false, "lines are S-E ranges"
		append(&ranges, Line_Range{start, end})
	}
	l := ast_language_by_path(path)
	if l == nil || len(text) == 0 do return true, "none"
	language, _ := ast_grammar(l)
	if language == nil do return true, "none"
	tree := ast_parse(language, transmute([]u8)text, deadline)
	if tree == nil do return false, "cancelled" if interrupted() else "the cell's time ran out"
	defer ts_tree_delete(tree)
	e := Syntax_Export{out = strings.builder_make(context.temp_allocator), ranges = ranges[:]}
	strings.write_byte(&e.out, '[')
	cursor := ts_tree_cursor_new(ts_tree_root_node(tree))
	defer ts_tree_cursor_delete(&cursor)
	export_tree(&e, &cursor, -1)
	strings.write_byte(&e.out, ']')
	// Past this (checked as it grows) the edit tool treats the file as having no grammar.
	if e.over do return true, "none"
	return true, strings.to_string(e.out)
}
