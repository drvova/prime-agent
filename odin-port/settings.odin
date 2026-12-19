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
		load_models(dir)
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

// Rust's models.json (pa-core models/custom.rs, registry.rs): <agent dir>/models.json, the
// user's custom providers and models and their overrides, read once here at startup. Like
// Rust, only the agent dir's file is read (there is no project models.json), so a checkout can
// neither add a provider nor point one somewhere else. Comments ("//") and trailing commas
// are stripped first, as Rust's strip_json_comments does. Two owners:
//   - credentials.odin binds each provider's "apiKey" (load_models_credentials): the key (an
//     environment variable's value, else the literal text) is sent only to the origins this
//     file names for that provider, under the credential "models:<provider>".
//   - Janet (agent/settings.janet models-config) interprets the document without its secrets
//     (native/models-config): each provider's "apiKey" is replaced by the name of the
//     credential it is bound as, an "auth" block by true, and headers that would carry a
//     credential (AUTH_HEADERS, cookies, proxy headers) are removed and named.
@(private = "file")
models_text: string // the redacted document, "" when absent or malformed
@(private = "file")
models_error: string
@(private = "file")
models_dropped: [dynamic]string // "provider: header" names removed from the document

// A provider's key and the base URLs the document names for it (credentials.odin).
Models_Key :: struct {
	key:     string,
	origins: [dynamic]string,
}
models_keys: map[string]Models_Key

// Rust's strip_json_comments: "//" comments to the end of the line, then a comma followed
// only by whitespace before a "}" or "]", both outside strings.
@(private = "file")
strip_json_comments :: proc(text: string, allocator := context.temp_allocator) -> string {
	pass :: proc(text: string, comments: bool, allocator := context.temp_allocator) -> string {
		out := strings.builder_make(allocator)
		in_string, escaped := false, false
		for i := 0; i < len(text); i += 1 {
			c := text[i]
			if in_string {
				strings.write_byte(&out, c)
				if escaped do escaped = false
				else if c == '\\' do escaped = true
				else if c == '"' do in_string = false
				continue
			}
			if c == '"' {
				in_string = true
			} else if comments && c == '/' && i + 1 < len(text) && text[i + 1] == '/' {
				for i < len(text) && text[i] != '\n' do i += 1
				i -= 1
				continue
			} else if !comments && c == ',' {
				j := i + 1
				for j < len(text) && strings.is_space(rune(text[j])) do j += 1
				if j < len(text) && (text[j] == '}' || text[j] == ']') do continue
			}
			strings.write_byte(&out, c)
		}
		return strings.to_string(out)
	}
	return pass(pass(text, true, allocator), false, allocator)
}

// A header name that carries a credential: only "apiKey" may (bound natively).
@(private = "file")
credential_header_name :: proc(name: string) -> bool {
	lower := strings.to_lower(name, context.temp_allocator)
	for h in AUTH_HEADERS do if lower == h do return true
	return lower == "cookie" || strings.has_prefix(lower, "proxy-")
}

// holder without the headers that would carry a credential (named in models_dropped).
@(private = "file")
without_credential_headers :: proc(provider, at: string, holder: json.Object) -> json.Object {
	out := make(json.Object, context.temp_allocator)
	for key, value in holder do out[key] = value
	headers, ok := holder["headers"].(json.Object)
	if !ok do return out
	kept := make(json.Object, context.temp_allocator)
	for name, value in headers {
		if credential_header_name(name) {
			append(&models_dropped, strings.concatenate({provider, at, ": ", name}))
		} else {
			kept[name] = value
		}
	}
	out["headers"] = kept
	return out
}

@(private = "file")
load_models :: proc(dir: string) {
	path := strings.concatenate({dir, "/models.json"}, context.temp_allocator)
	text, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		if os.exists(path) do models_error = strings.concatenate({path, ": cannot be read"})
		return
	}
	value, failure := parse_strict(transmute([]u8)strip_json_comments(string(text)))
	if failure != "" {
		models_error = strings.concatenate({path, ": ", failure})
		return
	}
	// The shape is Janet's to check (and Rust's errors are its); here only what holds a
	// secret is taken out, wherever it is, in a copy of the document.
	root, root_ok := value.(json.Object)
	providers, providers_ok := root["providers"].(json.Object)
	if root_ok && providers_ok {
		redacted := make(json.Object, context.temp_allocator)
		for provider, entry in providers {
			config, config_ok := entry.(json.Object)
			if !config_ok {
				redacted[provider] = entry
				continue
			}
			out := without_credential_headers(provider, "", config)
			if key, given := config["apiKey"].(json.String); given {
				k := Models_Key{key = strings.clone(key)}
				if base, base_ok := config["baseUrl"].(json.String); base_ok do append(&k.origins, strings.clone(base))
				if models, models_ok := config["models"].(json.Array); models_ok {
					for m in models {
						if model, model_ok := m.(json.Object); model_ok {
							if base, base_ok := model["baseUrl"].(json.String); base_ok do append(&k.origins, strings.clone(base))
						}
					}
				}
				models_keys[strings.clone(provider)] = k
				out["apiKey"] = json.String(strings.concatenate({"models:", provider}, context.temp_allocator))
			} else if "apiKey" in config {
				out["apiKey"] = json.Boolean(true)
			}
			if "auth" in config do out["auth"] = json.Boolean(true)
			if models, models_ok := config["models"].(json.Array); models_ok {
				list := make(json.Array, 0, len(models), context.temp_allocator)
				for m in models {
					model, model_ok := m.(json.Object)
					id, _ := model["id"].(json.String)
					if !model_ok {
						append(&list, m)
						continue
					}
					append(&list, json.Value(without_credential_headers(provider, strings.concatenate({" model ", id}, context.temp_allocator), model)))
				}
				out["models"] = list
			}
			if overrides, overrides_ok := config["modelOverrides"].(json.Object); overrides_ok {
				kept := make(json.Object, context.temp_allocator)
				for id, o in overrides {
					model, model_ok := o.(json.Object)
					kept[id] = json.Value(without_credential_headers(provider, strings.concatenate({" model ", id}, context.temp_allocator), model)) if model_ok else o
				}
				out["modelOverrides"] = kept
			}
			redacted[provider] = out
		}
		copy := make(json.Object, context.temp_allocator)
		for key, v in root do copy[key] = v
		copy["providers"] = redacted
		value = copy
	}
	out, marshal_err := json.marshal(value, {}, context.temp_allocator)
	if marshal_err != nil {
		models_error = strings.concatenate({path, ": not valid JSON (a number out of range)"})
		return
	}
	models_text = strings.clone(string(out))
}

native_models_config :: proc "c" (argc: i32, argv: [^]Janet) -> Janet {
	context = runtime.default_context()
	janet_fixarity(argc, 0)
	result := janet_table(5)
	if settings_dir != "" do janet_table_put(result, jkeyword("path"), jstring(strings.concatenate({settings_dir, "/models.json"}, context.temp_allocator)))
	if models_text != "" do janet_table_put(result, jkeyword("text"), jstring(models_text))
	if models_error != "" do janet_table_put(result, jkeyword("error"), jstring(models_error))
	dropped := janet_array(i32(len(models_dropped)))
	for d in models_dropped do janet_array_push(dropped, jstring(d))
	janet_table_put(result, jkeyword("dropped"), janet_wrap_array(dropped))
	janet_table_put(result, jkeyword("credentials"), models_credentials_janet())
	free_all(context.temp_allocator)
	return janet_wrap_table(result)
}
