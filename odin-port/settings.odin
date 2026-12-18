package main

// Rust's global settings file (pa-core settings/storage.rs): <agent dir>/settings.json, the
// agent dir being $PRIME_AGENT_CODING_AGENT_DIR (a leading ~/ is the home directory) or
// ~/.prime/agent. It is read once here, at startup, before Janet runs, for two owners:
//   - MCP servers: its "mcpServers" (execution reads them from the global scope only, as
//     Rust does) merged with $PRIME_DATA/mcp.json's, an mcp.json entry replacing the
//     settings entry of the same name. This merged object is the one MCP configuration:
//     credentials.odin binds from it and Janet's client reads it (native/mcp-servers).
//   - Janet (agent/settings.janet) interprets the rest (native/settings): the document as
//     parsed, with "web" emptied ("web.crawl" carries the user's site credentials, cookies
//     and proxies, none of which the port uses) and "mcpServers" emptied when it is an
//     object (its servers are above).
// A document that is not strict JSON (Rust's serde_json: a byte order mark, a trailing
// comma, a comment) yields an error and nothing else, as Rust loads such a scope as empty.
// The project scope (<cwd>/.prime/agent/settings.json) is Janet's: it depends on each
// session's directory, and Rust never takes MCP servers from it.
import "base:runtime"
import "core:encoding/json"
import "core:os"
import "core:strings"

@(private = "file")
settings_dir: string
@(private = "file")
settings_text: string // the redacted document, "" when absent or malformed
@(private = "file")
settings_error: string
@(private = "file")
mcp_servers_text: string = "{}"
@(private = "file")
mcp_error: string // mcp.json that is not strict JSON (an error where the servers are used)

@(private = "file")
agent_dir :: proc() -> string {
	dir := os.get_env("PRIME_AGENT_CODING_AGENT_DIR", context.temp_allocator)
	home := os.get_env("HOME", context.temp_allocator)
	if dir != "" {
		if dir == "~" && home != "" do return home
		if strings.has_prefix(dir, "~/") && home != "" do return strings.concatenate({home, dir[1:]}, context.temp_allocator)
		return dir
	}
	if home == "" do return ""
	return strings.concatenate({home, "/.prime/agent"}, context.temp_allocator)
}

// Strict JSON (serde_json's grammar: no byte order mark, which the Odin parser skips).
@(private = "file")
parse_strict :: proc(text: []u8) -> (json.Value, string) {
	if len(text) >= 3 && text[0] == 0xEF && text[1] == 0xBB && text[2] == 0xBF {
		return nil, "expected value at line 1 column 1 (a byte order mark)"
	}
	value, err := json.parse(text, .JSON, true, context.temp_allocator)
	#partial switch err {
	case .None: return value, ""
	case .Duplicate_Object_Key: return nil, "not valid JSON (a duplicate object key)"
	case .EOF: return nil, "not valid JSON (it ends early)"
	}
	return nil, "not valid JSON"
}

// The mcpServers object of a parsed document, or nil.
@(private = "file")
servers_of :: proc(value: json.Value) -> json.Object {
	root, ok := value.(json.Object)
	if !ok do return nil
	servers, servers_ok := root["mcpServers"].(json.Object)
	return servers if servers_ok else nil
}

// Startup: reads the global settings and mcp.json (see the top of this file).
load_settings :: proc() {
	merged := make(json.Object, context.temp_allocator)
	if dir := agent_dir(); dir != "" {
		settings_dir = strings.clone(dir)
		path := strings.concatenate({dir, "/settings.json"}, context.temp_allocator)
		if text, err := os.read_entire_file(path, context.temp_allocator); err == nil {
			value, failure := parse_strict(text)
			if failure != "" {
				settings_error = strings.concatenate({path, ": ", failure})
			} else {
				for name, server in servers_of(value) do merged[name] = server
				if root, ok := value.(json.Object); ok {
					if "web" in root do root["web"] = json.Object{}
					if _, servers := root["mcpServers"].(json.Object); servers do root["mcpServers"] = json.Object{}
				}
				out, marshal_err := json.marshal(value, {}, context.temp_allocator)
				if marshal_err != nil {
					settings_error = strings.concatenate({path, ": not valid JSON (a number out of range)"})
					clear(&merged)
				} else {
					settings_text = strings.clone(string(out))
				}
			}
		} else if os.exists(path) {
			settings_error = strings.concatenate({path, ": cannot be read"})
		}
	}
	if data := data_dir(); data != "" {
		path := strings.concatenate({data, "/mcp.json"}, context.temp_allocator)
		if text, err := os.read_entire_file(path, context.temp_allocator); err == nil {
			value, failure := parse_strict(text)
			if failure != "" do mcp_error = strings.concatenate({path, ": ", failure})
			for name, server in servers_of(value) do merged[name] = server
		}
	}
	if out, err := json.marshal(merged, {}, context.temp_allocator); err == nil {
		mcp_servers_text = strings.clone(string(out))
	}
}

// The merged mcpServers object (JSON text) the MCP credentials are bound from.
mcp_servers_json :: proc() -> string {
	return mcp_servers_text
}

native_settings :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 0)
	result := janet_table(4)
	if settings_dir != "" do janet_table_put(result, jkeyword("dir"), jstring(settings_dir))
	if settings_text != "" do janet_table_put(result, jkeyword("text"), jstring(settings_text))
	if settings_error != "" do janet_table_put(result, jkeyword("error"), jstring(settings_error))
	return janet_wrap_table(result)
}

native_mcp_servers :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 0)
	result := janet_table(3)
	janet_table_put(result, jkeyword("servers"), jstring(mcp_servers_text))
	janet_table_put(result, jkeyword("credentials"), mcp_credentials_janet())
	if mcp_error != "" do janet_table_put(result, jkeyword("error"), jstring(mcp_error))
	return janet_wrap_table(result)
}
