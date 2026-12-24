package providers

import "core:os"
import "core:slice"
import "core:strings"

import "pa:platform"
import "pa:scope"
import "pa:text"

// The key of a provider that signs its requests with credentials it finds by itself.
AUTHENTICATED :: "<authenticated>"

@(private = "file")
Key_Variables :: struct {
	provider:  string,
	// The first that is set is taken.
	variables: []string,
}

@(private = "file", rodata)
KEY_VARIABLES := [?]Key_Variables {
	{"aiand", {"AIAND_API_KEY"}},
	{"aimlapi", {"AIMLAPI_API_KEY"}},
	{"alibaba-coding-plan", {"ALIBABA_CODING_PLAN_API_KEY"}},
	{"alibaba-coding-plan-cn", {"ALIBABA_CODING_PLAN_CN_API_KEY"}},
	{"anthropic", {"ANTHROPIC_OAUTH_TOKEN", "ANTHROPIC_API_KEY"}},
	{"azure-openai-responses", {"AZURE_OPENAI_API_KEY"}},
	{"baseten", {"BASETEN_API_KEY"}},
	{"cerebras", {"CEREBRAS_API_KEY"}},
	{"charm-hyper", {"CHARM_HYPER_API_KEY", "HYPER_API_KEY"}},
	{"chutes", {"CHUTES_API_KEY"}},
	{"cloudflare-ai-gateway", {"CLOUDFLARE_API_KEY"}},
	{"cloudflare-workers-ai", {"CLOUDFLARE_API_KEY"}},
	{"deepinfra", {"DEEPINFRA_API_KEY"}},
	{"deepseek", {"DEEPSEEK_API_KEY"}},
	{"firepass", {"FIREPASS_API_KEY"}},
	{"fireworks", {"FIREWORKS_API_KEY"}},
	{"github-copilot", {"COPILOT_GITHUB_TOKEN", "GH_TOKEN", "GITHUB_TOKEN"}},
	{"gmi-cloud", {"GMI_API_KEY"}},
	{"google", {"GEMINI_API_KEY"}},
	{"google-vertex", {"GOOGLE_CLOUD_API_KEY"}},
	{"groq", {"GROQ_API_KEY"}},
	{"huggingface", {"HF_TOKEN"}},
	{"kimi-coding", {"KIMI_API_KEY"}},
	// Meta's own name for it, and one that says whose it is.
	{"meta", {"MODEL_API_KEY", "META_API_KEY"}},
	{"minimax", {"MINIMAX_API_KEY"}},
	{"minimax-cn", {"MINIMAX_CN_API_KEY"}},
	{"minimax-code", {"MINIMAX_CODE_API_KEY"}},
	{"minimax-code-cn", {"MINIMAX_CODE_CN_API_KEY"}},
	{"mistral", {"MISTRAL_API_KEY"}},
	{"moonshotai", {"MOONSHOT_API_KEY"}},
	{"moonshotai-cn", {"MOONSHOT_API_KEY"}},
	{"nanogpt", {"NANO_GPT_API_KEY"}},
	{"novita", {"NOVITA_API_KEY"}},
	{"nvidia", {"NVIDIA_API_KEY"}},
	{"openai", {"OPENAI_API_KEY"}},
	{"opencode", {"OPENCODE_API_KEY"}},
	{"opencode-go", {"OPENCODE_API_KEY"}},
	{"openrouter", {"OPENROUTER_API_KEY"}},
	{"prime-inference", {"PRIME_API_KEY"}},
	{"qianfan", {"QIANFAN_API_KEY"}},
	{"sakana", {"SAKANA_API_KEY", "FUGU_API_KEY"}},
	{"sambanova", {"SAMBANOVA_API_KEY"}},
	// Scaleway's own name for it, and its older one.
	{"scaleway", {"SCW_SECRET_KEY", "SCW_API_KEY"}},
	{"siliconflow", {"SILICONFLOW_API_KEY"}},
	{"siliconflow-cn", {"SILICONFLOW_CN_API_KEY"}},
	{"stepfun", {"STEPFUN_API_KEY"}},
	{"synthetic", {"SYNTHETIC_API_KEY"}},
	{"together", {"TOGETHER_API_KEY"}},
	{"umans", {"UMANS_AI_CODING_PLAN_API_KEY", "UMANS_AI_API_KEY"}},
	{"venice", {"VENICE_API_KEY"}},
	{"vercel-ai-gateway", {"AI_GATEWAY_API_KEY"}},
	{"xai", {"XAI_API_KEY"}},
	{"xiaomi", {"XIAOMI_API_KEY"}},
	{"xiaomi-token-plan-ams", {"XIAOMI_TOKEN_PLAN_AMS_API_KEY"}},
	{"xiaomi-token-plan-cn", {"XIAOMI_TOKEN_PLAN_CN_API_KEY"}},
	{"xiaomi-token-plan-sgp", {"XIAOMI_TOKEN_PLAN_SGP_API_KEY"}},
	{"zai", {"ZAI_API_KEY"}},
	{"zhipu-coding-plan", {"ZHIPU_API_KEY"}},
}

// The environment variables that may hold the provider's key; none for one that is not
// known.
key_variables :: proc(provider: string) -> []string {
	for row in KEY_VARIABLES {
		if row.provider == provider {
			return row.variables
		}
	}
	return nil
}

// The variables that do hold a key of the provider's, or else a pool of them. What it
// finds elsewhere, such as an AWS profile, is not among them.
set_key_variables :: proc(provider: string) -> []string {
	found := make([dynamic]string)
	for name in key_variables(provider) {
		if is_set(name) {
			append(&found, name)
		}
	}
	if len(found) > 0 {
		return found[:]
	}
	for name in key_variables(provider) {
		if pool := pool_variable(name); is_set(pool) {
			append(&found, strings.clone(pool))
		}
	}
	return found[:]
}

/*
The provider's keys to serve in turn: of its first variable with an `S` added
(`OPENAI_API_KEYS`) that holds any, separated by commas.
*/
key_pool :: proc(provider: string) -> []string {
	for name in key_variables(provider) {
		raw := scope.variable(pool_variable(name), context.temp_allocator) or_else ""
		keys := make([dynamic]string)
		for entry in strings.split(raw, ",", context.temp_allocator) {
			key := text.trim(entry)
			if key != "" && !slice.contains(keys[:], key) {
				append(&keys, strings.clone(key))
			}
		}
		if len(keys) > 0 {
			return keys[:]
		}
		delete(keys)
	}
	return nil
}

// The provider's key as the environment has it, or `AUTHENTICATED` when it has other
// credentials there; the first of a pool.
environment_key :: proc(provider: string) -> (key: string, ok: bool) {
	for name in key_variables(provider) {
		if value := scope.variable(name) or_else ""; value != "" {
			return value, true
		}
	}
	if pool := key_pool(provider); len(pool) > 0 {
		return pool[0], true
	}
	switch provider {
	case "google-vertex":
		has_project := is_set("GOOGLE_CLOUD_PROJECT") || is_set("GCLOUD_PROJECT")
		ok = has_project && is_set("GOOGLE_CLOUD_LOCATION") && has_google_credentials()
	case "amazon-bedrock":
		ok =
			is_set("AWS_PROFILE") ||
			is_set("AWS_ACCESS_KEY_ID") && is_set("AWS_SECRET_ACCESS_KEY") ||
			is_set("AWS_BEARER_TOKEN_BEDROCK") ||
			is_set("AWS_CONTAINER_CREDENTIALS_RELATIVE_URI") ||
			is_set("AWS_CONTAINER_CREDENTIALS_FULL_URI") ||
			is_set("AWS_WEB_IDENTITY_TOKEN_FILE")
	}
	return AUTHENTICATED if ok else "", ok
}

@(private = "file")
is_set :: proc(name: string) -> bool {
	value := scope.variable(name, context.temp_allocator) or_else ""
	return value != ""
}

@(private = "file")
pool_variable :: proc(name: string) -> string {
	return strings.concatenate({name, "S"}, context.temp_allocator)
}

// Google's application default credentials, where its own tools leave them.
@(private = "file")
has_google_credentials :: proc() -> bool {
	context.allocator = context.temp_allocator
	if path := scope.variable("GOOGLE_APPLICATION_CREDENTIALS") or_else ""; path != "" {
		return os.exists(path)
	}
	home := platform.home_dir() or_else "/"
	path := strings.concatenate({home, "/.config/gcloud/application_default_credentials.json"})
	return os.exists(path)
}
