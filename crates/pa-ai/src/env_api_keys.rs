//! Environment variable API key resolution.

use std::path::PathBuf;

#[must_use]
pub fn get_api_key_env_vars(provider: &str) -> Option<Vec<&'static str>> {
    match provider {
        "github-copilot" => Some(vec!["COPILOT_GITHUB_TOKEN", "GH_TOKEN", "GITHUB_TOKEN"]),
        // ANTHROPIC_OAUTH_TOKEN takes precedence over ANTHROPIC_API_KEY.
        "anthropic" => Some(vec!["ANTHROPIC_OAUTH_TOKEN", "ANTHROPIC_API_KEY"]),
        "charm-hyper" => Some(vec!["CHARM_HYPER_API_KEY", "HYPER_API_KEY"]),
        // MODEL_API_KEY is Meta's documented name; META_API_KEY is the explicit alternative.
        "meta" => Some(vec!["MODEL_API_KEY", "META_API_KEY"]),
        "sakana" => Some(vec!["SAKANA_API_KEY", "FUGU_API_KEY"]),
        "umans" => Some(vec!["UMANS_AI_CODING_PLAN_API_KEY", "UMANS_AI_API_KEY"]),
        // SCW_SECRET_KEY is Scaleway's documented name; SCW_API_KEY is the legacy one.
        "scaleway" => Some(vec!["SCW_SECRET_KEY", "SCW_API_KEY"]),
        other => {
            let env_var = match other {
                "openai" => "OPENAI_API_KEY",
                "azure-openai-responses" => "AZURE_OPENAI_API_KEY",
                "prime-inference" => "PRIME_API_KEY",
                "deepseek" => "DEEPSEEK_API_KEY",
                "google" => "GEMINI_API_KEY",
                "google-vertex" => "GOOGLE_CLOUD_API_KEY",
                "groq" => "GROQ_API_KEY",
                "cerebras" => "CEREBRAS_API_KEY",
                "xai" => "XAI_API_KEY",
                "openrouter" => "OPENROUTER_API_KEY",
                "vercel-ai-gateway" => "AI_GATEWAY_API_KEY",
                "zai" => "ZAI_API_KEY",
                "mistral" => "MISTRAL_API_KEY",
                "minimax" => "MINIMAX_API_KEY",
                "minimax-cn" => "MINIMAX_CN_API_KEY",
                "moonshotai" | "moonshotai-cn" => "MOONSHOT_API_KEY",
                "huggingface" => "HF_TOKEN",
                "fireworks" => "FIREWORKS_API_KEY",
                "opencode" | "opencode-go" => "OPENCODE_API_KEY",
                "kimi-coding" => "KIMI_API_KEY",
                "cloudflare-workers-ai" | "cloudflare-ai-gateway" => "CLOUDFLARE_API_KEY",
                "xiaomi" => "XIAOMI_API_KEY",
                "xiaomi-token-plan-cn" => "XIAOMI_TOKEN_PLAN_CN_API_KEY",
                "xiaomi-token-plan-ams" => "XIAOMI_TOKEN_PLAN_AMS_API_KEY",
                "xiaomi-token-plan-sgp" => "XIAOMI_TOKEN_PLAN_SGP_API_KEY",
                "aiand" => "AIAND_API_KEY",
                "aimlapi" => "AIMLAPI_API_KEY",
                "alibaba-coding-plan" => "ALIBABA_CODING_PLAN_API_KEY",
                "alibaba-coding-plan-cn" => "ALIBABA_CODING_PLAN_CN_API_KEY",
                "baseten" => "BASETEN_API_KEY",
                "chutes" => "CHUTES_API_KEY",
                "deepinfra" => "DEEPINFRA_API_KEY",
                "firepass" => "FIREPASS_API_KEY",
                "gmi-cloud" => "GMI_API_KEY",
                "nanogpt" => "NANO_GPT_API_KEY",
                "novita" => "NOVITA_API_KEY",
                "nvidia" => "NVIDIA_API_KEY",
                "qianfan" => "QIANFAN_API_KEY",
                "sambanova" => "SAMBANOVA_API_KEY",
                "siliconflow" => "SILICONFLOW_API_KEY",
                "siliconflow-cn" => "SILICONFLOW_CN_API_KEY",
                "stepfun" => "STEPFUN_API_KEY",
                "together" => "TOGETHER_API_KEY",
                "venice" => "VENICE_API_KEY",
                "zhipu-coding-plan" => "ZHIPU_API_KEY",
                "minimax-code" => "MINIMAX_CODE_API_KEY",
                "minimax-code-cn" => "MINIMAX_CODE_CN_API_KEY",
                "synthetic" => "SYNTHETIC_API_KEY",
                _ => return None,
            };
            Some(vec![env_var])
        }
    }
}

/// The variable that holds a key pool for the key variable `name`: the same name with an `S`
/// (`OPENAI_API_KEYS` beside `OPENAI_API_KEY`), comma-separated keys served in rotation.
fn pool_var(name: &str) -> String {
    format!("{name}S")
}

/// Find configured env vars for a provider: its single-key variables, else the key-pool variables
/// ([`get_env_api_key_pool`]). Ambient credential sources (AWS profiles, Google ADC) are
/// intentionally excluded; see `get_env_api_key`.
pub fn find_env_keys(provider: &str) -> Option<Vec<String>> {
    let env_vars = get_api_key_env_vars(provider)?;
    let set = |name: &str| pa_types::session_scope::var_os(name).is_some_and(|v| !v.is_empty());
    let found: Vec<String> = env_vars
        .iter()
        .filter(|env_var| set(env_var))
        .map(std::string::ToString::to_string)
        .collect();
    let found = if found.is_empty() {
        env_vars
            .iter()
            .map(|env_var| pool_var(env_var))
            .filter(|env_var| set(env_var))
            .collect()
    } else {
        found
    };
    if found.is_empty() {
        None
    } else {
        Some(found)
    }
}

/// The provider's key pool: the first of its key variables whose pool variable (the name plus
/// `S`, e.g. `ANTHROPIC_API_KEYS`) holds keys, split on commas, trimmed, empty entries and
/// repeats dropped. Empty when no pool is set. Request admission serves a pool's keys in
/// rotation ([`crate::admission`]).
#[must_use]
pub fn get_env_api_key_pool(provider: &str) -> Vec<String> {
    for env_var in get_api_key_env_vars(provider).into_iter().flatten() {
        let Ok(raw) = pa_types::session_scope::var(pool_var(env_var)) else {
            continue;
        };
        let mut keys: Vec<String> = Vec::new();
        for key in raw.split(',').map(str::trim).filter(|key| !key.is_empty()) {
            if !keys.iter().any(|kept| kept == key) {
                keys.push(key.to_string());
            }
        }
        if !keys.is_empty() {
            return keys;
        }
    }
    Vec::new()
}

/// Get an API key for a provider from known environment variables. Returns the sentinel
/// "<authenticated>" for ambient credential sources (Google Vertex ADC, Amazon Bedrock profiles).
#[must_use]
pub fn get_env_api_key(provider: &str) -> Option<String> {
    for env_var in get_api_key_env_vars(provider).into_iter().flatten() {
        if let Ok(value) = pa_types::session_scope::var(env_var) {
            if !value.is_empty() {
                return Some(value);
            }
        }
    }
    // A provider with only a key pool sends the pool's first key; admission rotates from it.
    if let Some(first) = get_env_api_key_pool(provider).into_iter().next() {
        return Some(first);
    }

    if provider == "google-vertex" {
        let has_credentials = has_vertex_adc_credentials();
        let has_project = ["GOOGLE_CLOUD_PROJECT", "GCLOUD_PROJECT"]
            .iter()
            .any(|var| pa_types::session_scope::var(var).is_ok_and(|v| !v.is_empty()));
        let has_location =
            pa_types::session_scope::var("GOOGLE_CLOUD_LOCATION").is_ok_and(|v| !v.is_empty());
        if has_credentials && has_project && has_location {
            return Some("<authenticated>".to_string());
        }
    }

    if provider == "amazon-bedrock" {
        let env = |name: &str| pa_types::session_scope::var(name).is_ok_and(|v| !v.is_empty());
        if env("AWS_PROFILE")
            || (env("AWS_ACCESS_KEY_ID") && env("AWS_SECRET_ACCESS_KEY"))
            || env("AWS_BEARER_TOKEN_BEDROCK")
            || env("AWS_CONTAINER_CREDENTIALS_RELATIVE_URI")
            || env("AWS_CONTAINER_CREDENTIALS_FULL_URI")
            || env("AWS_WEB_IDENTITY_TOKEN_FILE")
        {
            return Some("<authenticated>".to_string());
        }
    }

    None
}

fn has_vertex_adc_credentials() -> bool {
    if let Ok(gac_path) = pa_types::session_scope::var("GOOGLE_APPLICATION_CREDENTIALS") {
        if !gac_path.is_empty() {
            return std::path::Path::new(&gac_path).exists();
        }
    }
    default_adc_path().exists()
}

fn default_adc_path() -> PathBuf {
    let home = pa_types::platform::home_dir().unwrap_or_else(|| PathBuf::from("/"));
    home.join(".config")
        .join("gcloud")
        .join("application_default_credentials.json")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn maps_provider_env_vars() {
        assert_eq!(
            get_api_key_env_vars("prime-inference").unwrap(),
            vec!["PRIME_API_KEY"]
        );
        assert_eq!(
            get_api_key_env_vars("anthropic").unwrap(),
            vec!["ANTHROPIC_OAUTH_TOKEN", "ANTHROPIC_API_KEY"]
        );
        assert!(get_api_key_env_vars("unknown-provider").is_none());
    }
}
