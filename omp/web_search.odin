package main

// The keys of OMP's web search providers (agent/omp-web-search.janet), bound at startup
// like every credential (credentials.odin): each to its provider's origin and, for keys
// that serve search alone, to the one header the provider reads. Only these names may
// ride on a cell's web request (web.odin web_request, capability "web-api"), so a cell
// granted the web cannot send a model provider's key anywhere.
// Self-hosted search: SEARXNG_ENDPOINT binds SEARXNG_TOKEN to its origin and
// FIRECRAWL_BASE_URL (or FIRECRAWL_API_URL) binds FIRECRAWL_API_KEY to its origin (HTTPS
// or loopback only, as every binding); either origin may resolve to a private address,
// which a web request may otherwise never reach. Read once here, before any Janet runs.
import "core:os"
import "core:strings"

@(private = "file")
Search_Key :: struct {
	name, url, header: string, // header "": the key also serves a model provider; any auth header
}

@(private = "file")
SEARCH_KEYS := [?]Search_Key {
	{"PARALLEL_API_KEY", "https://api.parallel.ai", "x-api-key"},
	{"EXA_API_KEY", "https://api.exa.ai", "x-api-key"},
	{"FIRECRAWL_API_KEY", "https://api.firecrawl.dev", "authorization"},
	{"BRAVE_API_KEY", "https://api.search.brave.com", "x-subscription-token"},
	{"TAVILY_API_KEY", "https://api.tavily.com", "authorization"},
	{"KAGI_API_KEY", "https://kagi.com", "authorization"},
	{"JINA_API_KEY", "https://s.jina.ai", "authorization"},
	{"PERPLEXITY_API_KEY", "https://api.perplexity.ai", "authorization"},
	{"TINYFISH_API_KEY", "https://api.search.tinyfish.ai", "x-api-key"},
	{"KEENABLE_API_KEY", "https://api.keenable.ai", "x-api-key"},
	{"SOFYA_API_KEY", "https://sofya.co", "authorization"},
	{"SYNTHETIC_API_KEY", "https://api.synthetic.new", ""},
	{"DEEPSEEK_API_KEY", "https://api.deepseek.com", ""},
	{"SEARXNG_TOKEN", "", "authorization"},
}

@(private = "file")
self_hosted: [dynamic]string

// Called by load_credential_bindings before secrets are read from the environment.
load_search_bindings :: proc() {
	for key in SEARCH_KEYS do if key.url != "" do bind_credential_header(key.name, key.url, key.header)
	self_host :: proc(variables: []string, key: string) {
		for variable in variables {
			endpoint := strings.trim_space(os.get_env(variable, context.temp_allocator))
			if endpoint == "" do continue
			origin, ok := url_origin(endpoint, context.allocator)
			if !ok do return
			append(&self_hosted, origin)
			if origin_allowed(origin) do bind_credential_header(key, endpoint, "authorization")
			return
		}
	}
	self_host({"SEARXNG_ENDPOINT"}, "SEARXNG_TOKEN")
	self_host({"FIRECRAWL_BASE_URL", "FIRECRAWL_API_URL"}, "FIRECRAWL_API_KEY")
}

search_credential :: proc(name: string) -> bool {
	for key in SEARCH_KEYS do if key.name == name do return true
	return false
}

// The header a search credential is sent in.
search_credential_header :: proc(name: string) -> string {
	for key in SEARCH_KEYS do if key.name == name && key.header != "" do return key.header
	return "authorization"
}

self_hosted_search_origin :: proc(origin: string) -> bool {
	for known in self_hosted do if known == origin do return true
	return false
}

// Whether a search credential's secret is held (capability "web-key"); never the secret.
search_key_set :: proc(name: string) -> bool {
	if !search_credential(name) do return false
	_, found := credential_secret(name)
	return found
}
