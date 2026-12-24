package telemetry

// The vocabularies: words separated by spaces, so that one can be built from another.

ERROR_CATEGORIES ::
	"authentication rate_limit timeout context_limit network provider_unavailable other"

// The tools a run's events count one by one; `mcp` and `custom` count the rest.
FOLDED_TOOLS :: "read write edit bash grep find ls ipython"

ERROR_SUBTYPES ::
	"credential_missing credential_invalid credential_expired authentication_rejected " +
	"permission_denied model_access_denied insufficient_balance quota_exceeded rate_limited " +
	"network_error timeout provider_unavailable refusal malformed_response stream_drop " +
	"context_limit configuration_error filesystem_error session_unavailable cancelled unknown"

// How a provider auth descriptor resolved the session's request
// credentials (`agent session ended` `auth_strategy`).
AUTH_STRATEGIES :: "api_key token_exchange oauth unknown"

TERMINAL_OUTCOMES :: "success error cancelled shutdown_interrupted unknown"

RUN_TRIGGERS :: "prompt continuation unknown"

RUN_OUTCOMES :: "success error aborted"

STOP_REASONS :: "stop length toolUse error aborted unknown"

// How a run ended: `STOP_REASONS` plus a final answer with nothing in it,
// a loop-guard cut, and a stop because compaction could not reduce the
// context (pa-core `run_metrics::TurnEndReason`).
TURN_END_REASONS :: STOP_REASONS + " empty loop_guard context_unreducible turn_budget"

PROVIDER_CATEGORIES ::
	"anthropic openai google prime openrouter bedrock vertex mistral groq xai custom unknown"

MODEL_CATEGORIES :: "claude gpt o1 o3 o4 gemini glm kimi qwen deepseek llama mistral custom unknown"

AUTH_CATEGORIES ::
	"oauth api_key mcp_static_token runtime_api_key environment prime_cli models_json fallback " +
	"stale stored none unknown"

FEATURE_NAMES :: "model login logout effort goal new resume fork clone tree feedback rewind summary"

FEATURE_OUTCOMES :: "initiated completed failed canceled unavailable"

ONBOARDING_STAGES ::
	"entry provider_selection credential_discovery credential_validation model_access ready " +
	"exit"

ONBOARDING_OUTCOMES ::
	"initiated completed failed canceled skipped configured unavailable provider_switched"

ONBOARDING_ENTRY_REASONS :: "first_setup existing_configuration previously_shown reentered"

ACQUISITION_METHODS ::
	"existing_configuration prime_browser prime_key_entry oauth api_key_entry " +
	"external_credentials unknown"

VALIDATION_SCOPES :: "configuration identity_scope selected_context inference unchecked"

TIMING_SCOPES :: "system_work elapsed_including_user_wait"

INSTALLATION_STAGES ::
	"started requirements release_lookup download verification package_install daemon_restart " +
	"session_restore relaunch ready completed"

INSTALLATION_OUTCOMES :: "started success failed cancelled skipped unavailable"

INSTALLATION_REASONS ::
	"up_to_date unsupported_install declined requirements_unavailable release_lookup_failed " +
	"download_failed verification_failed install_failed daemon_restart_failed " +
	"session_restore_failed relaunch_failed version_mismatch interrupted unknown"

INSTALLATION_ACTIONS :: "install update"

INSTALLATION_SOURCES :: "shell_installer cli interactive"

READY_KINDS :: "interactive headless"

INPUT_STAGES ::
	"received queued preparation dispatch admitted terminal submitted rejected " +
	"first_visible_status cancellation_to_idle"

STARTUP_STAGES ::
	"ui_ready session_attach configuration_load credential_validation session_ui_rebind"

STARTUP_OUTCOMES :: "completed failed"

STARTUP_KINDS :: "cold warm_attach resumed unknown"

BUILD_CHANNELS :: "release prerelease development unknown"

WORKLOAD_ORIGINS :: "interactive automated internal test unknown"

// The size buckets of the bytes an import or export moved.
BYTES_BUCKETS :: "lt_1mb lt_100mb lt_1gb lt_10gb ge_10gb"
