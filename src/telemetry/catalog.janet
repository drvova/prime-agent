# The versioned telemetry event catalog (`pa-telemetry` `catalog`): every
# product event's name and typed property rules.
#
# The catalog is the low-frequency set: per-run facts ride the one `agent
# run completed` per run, per-session facts ride `agent session ended` and
# the capability events beside it, the interactive client's counters ride
# its one `tui exit`; the rest are lifecycle moments (startup, onboarding,
# installation, update, daemon incidents). Schema version 2 is the #2117
# vocabulary.
#
# `sanitize` is the adjust layer every batch passes before any sink: each
# catalogued event's properties are normalized against its rule. Unknown
# keys are dropped, out-of-vocabulary enums fall back to the documented
# fallback, numbers are clamped to their caps, strings are capped. With the
# primitive-only boundary at `track` this is the privacy contract: no
# prompt, tool or provider text can ride a property, and no seam can invent
# a property name.
#
# Values: strings, numbers, booleans and :null (JSON null); a property map
# (`startup`'s phase timings) is a dictionary of those.

(def schema-version "The event schema's version." 2)

# ------------------------------------------------------------------
# Rule kinds

(defn- number-kind [max integer nullable] {:kind :number :max max :integer integer :nullable nullable})
(defn- enum-rule [values fallback] {:kind :enum :values values :fallback fallback :nullable false})
(defn- nullable-enum-rule [values fallback] {:kind :enum :values values :fallback fallback :nullable true})
(defn- counter [] (number-kind 1000000 true false))
(defn- tokens [] (number-kind 1000000000000 true false))
(defn- duration [] (number-kind 31536000000 true true))
(defn- percent [max] (number-kind max false false))
(defn- cost [] {:kind :cost :max 1000000 :nullable true})
(defn- boolean-kind [] {:kind :boolean :nullable false})
(defn- uuid-kind [] {:kind :uuid})
(defn- version-kind [] {:kind :version})
(defn- free-string [max] {:kind :string :max max})
(defn- primitive-map [] {:kind :map})
(defn- required [kind] (struct ;(kvs kind) :required true))
(defn- optional [kind] (struct ;(kvs kind) :required false))

(defn- rule
  "An event rule: its name, the schema version that added it, and its [key rule] properties."
  [name since properties]
  {:name name :since since :properties properties
   :by-key (struct ;(mapcat identity properties))})

# ------------------------------------------------------------------
# Shared vocabularies

(def error-categories ["authentication" "rate_limit" "timeout" "context_limit" "network" "provider_unavailable" "other"])

(def error-subtypes ["credential_missing" "credential_invalid" "credential_expired" "authentication_rejected" "permission_denied" "model_access_denied" "insufficient_balance" "quota_exceeded" "rate_limited" "network_error" "timeout" "provider_unavailable" "refusal" "malformed_response" "stream_drop" "context_limit" "configuration_error" "filesystem_error" "session_unavailable" "cancelled" "unknown"])

# The #2117 tool categories.
(def tool-categories ["read" "write" "edit" "bash" "grep" "find" "ls" "ipython" "scheme" "mcp" "custom" "unknown"])

# How a provider auth descriptor resolved the session's request
# credentials (`agent session ended` `auth_strategy`).
(def auth-strategies ["api_key" "token_exchange" "oauth" "unknown"])

(def terminal-outcomes ["success" "error" "cancelled" "shutdown_interrupted" "unknown"])

# The #2117 run triggers.
(def run-triggers ["prompt" "continuation" "unknown"])

(def run-outcomes ["success" "error" "aborted"])

(def stop-reasons ["stop" "length" "toolUse" "error" "aborted" "unknown"])

# How a run ended: [`STOP_REASONS`] plus a final answer with nothing in it,
# a loop-guard cut, and a stop because compaction could not reduce the
# context (pa-core `run_metrics::TurnEndReason`).
(def turn-end-reasons ["stop" "length" "toolUse" "error" "aborted" "unknown" "empty" "loop_guard" "context_unreducible" "turn_budget"])

(def provider-categories ["anthropic" "openai" "google" "prime" "openrouter" "bedrock" "vertex" "mistral" "groq" "xai" "custom" "unknown"])

(def model-categories ["claude" "gpt" "o1" "o3" "o4" "gemini" "glm" "kimi" "qwen" "deepseek" "llama" "mistral" "custom" "unknown"])

(def auth-categories ["oauth" "api_key" "mcp_static_token" "runtime_api_key" "environment" "prime_cli" "models_json" "fallback" "stale" "stored" "none" "unknown"])

(def feature-names ["model" "login" "logout" "effort" "goal" "new" "resume" "fork" "clone" "tree" "feedback" "rewind" "summary"])

(def feature-outcomes ["initiated" "completed" "failed" "canceled" "unavailable"])

# The #2117 onboarding stages.
(def onboarding-stages ["entry" "provider_selection" "credential_discovery" "credential_validation" "model_access" "ready" "exit"])

(def onboarding-outcomes ["initiated" "completed" "failed" "canceled" "skipped" "configured" "unavailable" "provider_switched"])

(def onboarding-entry-reasons ["first_setup" "existing_configuration" "previously_shown" "reentered"])

(def acquisition-methods ["existing_configuration" "prime_browser" "prime_key_entry" "oauth" "api_key_entry" "external_credentials" "unknown"])

(def validation-scopes ["configuration" "identity_scope" "selected_context" "inference" "unchecked"])

(def timing-scopes ["system_work" "elapsed_including_user_wait"])

(def installation-stages ["started" "requirements" "release_lookup" "download" "verification" "package_install" "daemon_restart" "session_restore" "relaunch" "ready" "completed"])

(def installation-outcomes ["started" "success" "failed" "cancelled" "skipped" "unavailable"])

(def installation-reasons ["up_to_date" "unsupported_install" "declined" "requirements_unavailable" "release_lookup_failed" "download_failed" "verification_failed" "install_failed" "daemon_restart_failed" "session_restore_failed" "relaunch_failed" "version_mismatch" "interrupted" "unknown"])

(def installation-actions ["install" "update"])

(def installation-sources ["shell_installer" "cli" "interactive"])

(def ready-kinds ["interactive" "headless"])

(def input-stages ["received" "queued" "preparation" "dispatch" "admitted" "terminal" "submitted" "rejected" "first_visible_status" "cancellation_to_idle"])

# The #2117 startup stages.
(def startup-stages ["ui_ready" "session_attach" "configuration_load" "credential_validation" "session_ui_rebind"])

(def startup-outcomes ["completed" "failed"])

(def startup-kinds ["cold" "warm_attach" "resumed" "unknown"])

(def build-channels ["release" "prerelease" "development" "unknown"])

(def workload-origins ["interactive" "automated" "internal" "test" "unknown"])

# The size buckets of the bytes an import or export moved.
(def bytes-buckets ["lt_1mb" "lt_100mb" "lt_1gb" "lt_10gb" "ge_10gb"])
# ------------------------------------------------------------------
# Base properties
(def base-properties
  "The platform properties every event carries, with their rules."
  [["version" (optional (version-kind))]
   ["schema_version" (required (number-kind 1000000 true false))]
   ["schema_revision" (optional (number-kind 10000 true false))]
   ["build_channel" (optional (enum-rule build-channels "unknown"))]
   ["workload_origin" (optional (enum-rule workload-origins "unknown"))]
   ["os_family" (optional (free-string 32))]
   ["architecture" (optional (free-string 32))]
   ["install_method" (optional (free-string 32))]
   ["execution_mode" (optional (free-string 32))]
   ["libc" (optional (enum-rule ["glibc" "musl" "none" "unknown"] "unknown"))]
   ["libc_version" (optional (free-string 32))]
   ["cpu_baseline" (optional (enum-rule ["avx2" "no_avx2" "avx2_assumed" "not_applicable" "unknown"] "unknown"))]
   ["os_release" (optional (free-string 64))]
   ["os_product_version" (optional (free-string 32))]])

# ------------------------------------------------------------------
# The events: every event the product emits has exactly one rule here.
# Session creation, depth-0 only.
(def- agent-started (rule "agent started" 1
  [["session_id" (required (uuid-kind))]
   ["skill_count" (optional (counter))]
   ["python_skill_count" (optional (counter))]
   ["scheme_skill_count" (optional (counter))]]))

# `agent run completed` (v1, enriched in v2): run finalize.
(def- agent-run-completed (rule "agent run completed" 1
  [["session_id" (required (uuid-kind))]
   ["outcome" (required (enum-rule run-outcomes "error"))]
   ["duration_ms" (required (duration))]
   ["visible_ttft_ms" (optional (duration))]
   ["first_model_event_ms" (optional (duration))]
   ["model_latency_ms" (optional (duration))]
   ["max_model_latency_ms" (optional (duration))]
   ["model_call_count" (optional (counter))]
   ["turn_count" (optional (counter))]
   ["tool_call_count" (optional (counter))]
   ["tool_error_count" (optional (counter))]
   ["input_tokens" (optional (tokens))]
   ["output_tokens" (optional (tokens))]
   ["cache_read_tokens" (optional (tokens))]
   ["cache_write_tokens" (optional (tokens))]
   ["total_tokens" (optional (tokens))]
   ["compaction_count" (optional (counter))]
   ["stub_compaction_count" (optional (counter))]
   ["background_compaction_started_count" (optional (counter))]
   ["background_compaction_used_count" (optional (counter))]
   ["background_compaction_discarded_count" (optional (counter))]
   ["idle_compaction_count" (optional (counter))]
   ["fast_model_summary_count" (optional (counter))]
   ["native_compaction_count" (optional (counter))]
   ["retry_count" (optional (counter))]
   ["loop_guard_trip_count" (optional (counter))]
   ["loop_guard_retry_count" (optional (counter))]
   ["loop_guard_tool_repeat_nudge_count" (optional (counter))]
   ["cache_prefix_break_count" (optional (counter))]
   ["cache_prefix_break_bytes" (optional (tokens))]
   ["provider_category" (optional (enum-rule provider-categories "custom"))]
   ["model_category" (optional (enum-rule model-categories "custom"))]
   ["error_category" (optional (nullable-enum-rule error-categories "other"))]
   ["run_id" (optional (uuid-kind))]
   ["run_index" (optional (counter))]
   ["trigger" (optional (enum-rule run-triggers "unknown"))]
   ["stop_reason" (optional (enum-rule stop-reasons "unknown"))]
   ["terminal_outcome" (optional (enum-rule terminal-outcomes "unknown"))]
   ["successful_model_call_count" (optional (counter))]
   ["usage_complete" (optional (boolean-kind))]
   ["estimated_cost_usd" (optional (cost))]
   ["error_subtype" (optional (enum-rule error-subtypes "unknown"))]
   ["first_reasoning_ms" (optional (duration))]
   ["run_to_first_text_ms" (optional (duration))]
   ["tool_duration_ms" (optional (duration))]
   ["retry_wait_ms" (optional (duration))]
   ["compaction_duration_ms" (optional (duration))]
   ["max_stream_gap_ms" (optional (duration))]
   ["model_latency_p50_ms" (optional (duration))]
   ["model_error_count" (optional (counter))]
   ["error_authentication_count" (optional (counter))]
   ["error_rate_limit_count" (optional (counter))]
   ["error_timeout_count" (optional (counter))]
   ["error_context_limit_count" (optional (counter))]
   ["error_network_count" (optional (counter))]
   ["error_provider_unavailable_count" (optional (counter))]
   ["error_other_count" (optional (counter))]
   ["tool_read_call_count" (optional (counter))]
   ["tool_read_error_count" (optional (counter))]
   ["tool_read_duration_ms" (optional (duration))]
   ["tool_read_max_duration_ms" (optional (duration))]
   ["tool_write_call_count" (optional (counter))]
   ["tool_write_error_count" (optional (counter))]
   ["tool_write_duration_ms" (optional (duration))]
   ["tool_write_max_duration_ms" (optional (duration))]
   ["tool_edit_call_count" (optional (counter))]
   ["tool_edit_error_count" (optional (counter))]
   ["tool_edit_duration_ms" (optional (duration))]
   ["tool_edit_max_duration_ms" (optional (duration))]
   ["tool_bash_call_count" (optional (counter))]
   ["tool_bash_error_count" (optional (counter))]
   ["tool_bash_duration_ms" (optional (duration))]
   ["tool_bash_max_duration_ms" (optional (duration))]
   ["tool_grep_call_count" (optional (counter))]
   ["tool_grep_error_count" (optional (counter))]
   ["tool_grep_duration_ms" (optional (duration))]
   ["tool_grep_max_duration_ms" (optional (duration))]
   ["tool_find_call_count" (optional (counter))]
   ["tool_find_error_count" (optional (counter))]
   ["tool_find_duration_ms" (optional (duration))]
   ["tool_find_max_duration_ms" (optional (duration))]
   ["tool_ls_call_count" (optional (counter))]
   ["tool_ls_error_count" (optional (counter))]
   ["tool_ls_duration_ms" (optional (duration))]
   ["tool_ls_max_duration_ms" (optional (duration))]
   ["tool_ipython_call_count" (optional (counter))]
   ["tool_ipython_error_count" (optional (counter))]
   ["tool_ipython_duration_ms" (optional (duration))]
   ["tool_ipython_max_duration_ms" (optional (duration))]
   # The Janet build's one model tool, `eval` (pa-telemetry's `scheme`
   # category, which pa-telemetry's own schema leaves out).
   ["tool_scheme_call_count" (optional (counter))]
   ["tool_scheme_error_count" (optional (counter))]
   ["tool_scheme_duration_ms" (optional (duration))]
   ["tool_scheme_max_duration_ms" (optional (duration))]
   ["mcp_tool_call_count" (optional (counter))]
   ["mcp_tool_error_count" (optional (counter))]
   ["mcp_tool_duration_ms" (optional (duration))]
   ["mcp_tool_max_duration_ms" (optional (duration))]
   ["custom_tool_call_count" (optional (counter))]
   ["custom_tool_error_count" (optional (counter))]
   ["custom_tool_duration_ms" (optional (duration))]
   ["custom_tool_max_duration_ms" (optional (duration))]
   ["bash_wait_completed_count" (optional (counter))]
   ["bash_wait_yielded_count" (optional (counter))]
   ["end_reason" (optional (enum-rule turn-end-reasons "unknown"))]
   ["eval_cell_count" (optional (counter))]
   ["output_limit_continuation_count" (optional (counter))]
   ["stalled_reply_recovery_count" (optional (counter))]
   ["stream_drop_continuation_count" (optional (counter))]
   ["eval_cell_duration_ms" (optional (duration))]
   ["subagent_spawn_count" (optional (counter))]
   ["cache_read_break_count" (optional (counter))]
   ["cache_hit_percent" (optional (percent 100))]
   ["compaction_context_percent_min" (optional (percent 1000))]
   ["compaction_context_percent_max" (optional (percent 1000))]]))

# Session dispose.
(def- agent-session-ended (rule "agent session ended" 1
  [["session_id" (required (uuid-kind))]
   ["duration_ms" (required (duration))]
   ["prompt_count" (optional (counter))]
   ["run_count" (optional (counter))]
   ["successful_run_count" (optional (counter))]
   ["failed_run_count" (optional (counter))]
   ["aborted_run_count" (optional (counter))]
   ["tool_call_count" (optional (counter))]
   ["compaction_count" (optional (counter))]
   ["model_call_count" (optional (counter))]
   ["input_tokens" (optional (tokens))]
   ["output_tokens" (optional (tokens))]
   ["cache_read_tokens" (optional (tokens))]
   ["cache_write_tokens" (optional (tokens))]
   ["total_tokens" (optional (tokens))]
   ["terminal_outcome" (optional (enum-rule terminal-outcomes "unknown"))]
   ["retry_count" (optional (counter))]
   ["model_error_count" (optional (counter))]
   ["skill_use_count" (optional (counter))]
   ["mcp_connector_use_count" (optional (counter))]
   ["kernel_bootstrap_count" (optional (counter))]
   ["kernel_bootstrap_cold_count" (optional (counter))]
   ["kernel_bootstrap_failed_count" (optional (counter))]
   ["kernel_bootstrap_max_ms" (optional (duration))]
   ["rlm_child_usage_count" (optional (counter))]
   ["rlm_child_input_tokens" (optional (tokens))]
   ["rlm_child_output_tokens" (optional (tokens))]
   ["rlm_child_cache_read_tokens" (optional (tokens))]
   ["rlm_child_cache_write_tokens" (optional (tokens))]
   ["rlm_child_cost" (optional (cost))]
   ["web_search_count" (optional (counter))]
   ["web_search_failed_count" (optional (counter))]
   ["web_search_fallback_count" (optional (counter))]
   ["web_search_keyless_count" (optional (counter))]
   ["web_search_result_count" (optional (counter))]
   ["web_search_max_ms" (optional (duration))]
   ["context_thinned_request_count" (optional (counter))]
   ["context_thinned_result_count" (optional (counter))]
   ["context_thinned_chars_saved" (optional (tokens))]
   ["context_thinned_tokens_saved" (optional (tokens))]
   ["cache_warm_sent_count" (optional (counter))]
   ["cache_warm_skipped_count" (optional (counter))]
   ["cache_warm_cost_usd" (optional (cost))]
   ["cache_savings_usd" (optional (cost))]
   ["nested_context_file_count" (optional (counter))]
   ["auth_strategy" (optional (enum-rule auth-strategies "unknown"))]
   ["auth_token_exchange_count" (optional (counter))]
   ["auth_refresh_failed_count" (optional (counter))]
   ["auth_rejected_retry_count" (optional (counter))]
   ["feature_model_initiated_count" (optional (counter))]
   ["feature_model_completed_count" (optional (counter))]
   ["feature_model_failed_count" (optional (counter))]
   ["feature_model_canceled_count" (optional (counter))]
   ["feature_model_unavailable_count" (optional (counter))]
   ["feature_login_initiated_count" (optional (counter))]
   ["feature_login_completed_count" (optional (counter))]
   ["feature_login_failed_count" (optional (counter))]
   ["feature_login_canceled_count" (optional (counter))]
   ["feature_login_unavailable_count" (optional (counter))]
   ["feature_logout_initiated_count" (optional (counter))]
   ["feature_logout_completed_count" (optional (counter))]
   ["feature_logout_failed_count" (optional (counter))]
   ["feature_logout_canceled_count" (optional (counter))]
   ["feature_logout_unavailable_count" (optional (counter))]
   ["feature_effort_initiated_count" (optional (counter))]
   ["feature_effort_completed_count" (optional (counter))]
   ["feature_effort_failed_count" (optional (counter))]
   ["feature_effort_canceled_count" (optional (counter))]
   ["feature_effort_unavailable_count" (optional (counter))]
   ["feature_goal_initiated_count" (optional (counter))]
   ["feature_goal_completed_count" (optional (counter))]
   ["feature_goal_failed_count" (optional (counter))]
   ["feature_goal_canceled_count" (optional (counter))]
   ["feature_goal_unavailable_count" (optional (counter))]
   ["feature_new_initiated_count" (optional (counter))]
   ["feature_new_completed_count" (optional (counter))]
   ["feature_new_failed_count" (optional (counter))]
   ["feature_new_canceled_count" (optional (counter))]
   ["feature_new_unavailable_count" (optional (counter))]
   ["feature_resume_initiated_count" (optional (counter))]
   ["feature_resume_completed_count" (optional (counter))]
   ["feature_resume_failed_count" (optional (counter))]
   ["feature_resume_canceled_count" (optional (counter))]
   ["feature_resume_unavailable_count" (optional (counter))]
   ["feature_fork_initiated_count" (optional (counter))]
   ["feature_fork_completed_count" (optional (counter))]
   ["feature_fork_failed_count" (optional (counter))]
   ["feature_fork_canceled_count" (optional (counter))]
   ["feature_fork_unavailable_count" (optional (counter))]
   ["feature_clone_initiated_count" (optional (counter))]
   ["feature_clone_completed_count" (optional (counter))]
   ["feature_clone_failed_count" (optional (counter))]
   ["feature_clone_canceled_count" (optional (counter))]
   ["feature_clone_unavailable_count" (optional (counter))]
   ["feature_tree_initiated_count" (optional (counter))]
   ["feature_tree_completed_count" (optional (counter))]
   ["feature_tree_failed_count" (optional (counter))]
   ["feature_tree_canceled_count" (optional (counter))]
   ["feature_tree_unavailable_count" (optional (counter))]
   ["feature_feedback_initiated_count" (optional (counter))]
   ["feature_feedback_completed_count" (optional (counter))]
   ["feature_feedback_failed_count" (optional (counter))]
   ["feature_feedback_canceled_count" (optional (counter))]
   ["feature_feedback_unavailable_count" (optional (counter))]
   ["feature_rewind_initiated_count" (optional (counter))]
   ["feature_rewind_completed_count" (optional (counter))]
   ["feature_rewind_failed_count" (optional (counter))]
   ["feature_rewind_canceled_count" (optional (counter))]
   ["feature_rewind_unavailable_count" (optional (counter))]
   ["feature_summary_initiated_count" (optional (counter))]
   ["feature_summary_completed_count" (optional (counter))]
   ["feature_summary_failed_count" (optional (counter))]
   ["feature_summary_canceled_count" (optional (counter))]
   ["feature_summary_unavailable_count" (optional (counter))]]))

# `agent command used` (v1): builtin command names only, never arguments.
# The TUI client sends it with the base properties and the command name
# alone (TS `captureAgentCommandUsed`), so it carries no session id.
(def- agent-command-used (rule "agent command used" 1
  [["command_name" (required (free-string 64))]]))

# Adoption of the automatic compaction percentage setting; no session content.
(def- autocompact-threshold-changed (rule "autocompact threshold changed" 2
  [["threshold_percent" (required (number-kind 100 false false))]]))

# The onboarding journey's real stages only.
(def- onboarding-stage (rule "onboarding stage" 2
  [["onboarding_id" (required (uuid-kind))]
   ["stage" (required (enum-rule onboarding-stages "unknown"))]
   ["outcome" (required (enum-rule onboarding-outcomes "unknown"))]
   ["duration_ms" (optional (duration))]
   ["auth_category" (optional (enum-rule auth-categories "none"))]
   ["acquisition_method" (optional (enum-rule acquisition-methods "unknown"))]
   ["validation_scope" (optional (enum-rule validation-scopes "unchecked"))]
   ["entry_reason" (optional (enum-rule onboarding-entry-reasons "unknown"))]
   ["timing_scope" (optional (enum-rule timing-scopes "system_work"))]]))

# The onboarding flow's terminal outcome.
(def- onboarding-completed (rule "onboarding completed" 1
  [["duration_ms" (required (duration))]
   ["outcome" (required (enum-rule run-outcomes "error"))]
   ["auth_category" (required (enum-rule auth-categories "none"))]
   ["provider_category" (optional (enum-rule provider-categories "unknown"))]
   ["onboarding_id" (optional (uuid-kind))]]))

# `agent startup stage` (v2): startup-phase timing per stage.
(def- agent-startup-stage (rule "agent startup stage" 2
  [["stage" (required (enum-rule startup-stages "unknown"))]
   ["outcome" (required (enum-rule startup-outcomes "failed"))]
   ["duration_ms" (required (duration))]
   ["startup_kind" (optional (enum-rule startup-kinds "unknown"))]
   ["timing_scope" (optional (enum-rule timing-scopes "system_work"))]]))

# `agent installation stage` (v2): installer/updater stage outcomes.
(def- agent-installation-stage (rule "agent installation stage" 2
  [["installation_attempt_id" (required (uuid-kind))]
   ["installation_action" (required (enum-rule installation-actions "update"))]
   ["installation_source" (required (enum-rule installation-sources "cli"))]
   ["stage" (required (enum-rule installation-stages "unknown"))]
   ["outcome" (required (enum-rule installation-outcomes "unknown"))]
   ["reason" (optional (enum-rule installation-reasons "unknown"))]
   ["from_version" (optional (version-kind))]
   ["target_version" (optional (version-kind))]
   ["observed_version" (optional (version-kind))]
   ["duration_ms" (optional (duration))]
   ["exit_code" (optional (number-kind 255 true true))]
   ["error_id" (optional (uuid-kind))]
   ["ready_kind" (optional (enum-rule ready-kinds "interactive"))]
   ["session_restore_total" (optional (counter))]
   ["session_restore_failed" (optional (counter))]]))

# `startup` (v1): process entry to ready interactive session environment.
(def- startup (rule "startup" 1
  [["duration_ms" (required (duration))]
   ["phase_timings" (required (primitive-map))]
   ["execution_mode" (required (free-string 32))]]))

# Supervision lifecycle, counts only. The runtime daemon's adoption counts ride its `count`
# once a window: kind `webhooks_delivered` (authenticated webhook `POST`s) and kind
# `subagent_slots_queued` (subagent turns that waited for a `subagentMaxConcurrent` run slot).
(def- daemon-event (rule "daemon event" 1
  [["kind" (required (free-string 64))]
   ["exit_reason" (optional (enum-rule ["normal" "crash"] "crash"))]
   ["count" (optional (counter))]
   ["source" (optional (free-string 32))]
   ["boot" (optional (enum-rule ["plain" "update"] "plain"))]
   ["adopted_live" (optional (counter))]
   ["revived" (optional (counter))]
   ["skipped_idle" (optional (counter))]
   ["stopped" (optional (counter))]
   ["failed" (optional (counter))]
   ["window_ms" (optional (duration))]
   ["worker_exited_normal_count" (optional (counter))]
   ["worker_exited_crash_count" (optional (counter))]
   ["worker_restarted_count" (optional (counter))]
   ["worker_overloaded_count" (optional (counter))]
   ["attach_count" (optional (counter))]
   ["reattach_count" (optional (counter))]
   ["detach_count" (optional (counter))]
   ["registration_refused_count" (optional (counter))]
   ["session_rebound_count" (optional (counter))]
   ["root_identity_persist_failed_count" (optional (counter))]
   ["saved_sessions_list_count" (optional (counter))]
   ["saved_sessions_usage_rows_max" (optional (counter))]
   ["daemon_kind" (optional (enum-rule ["old" "runtime"] "old"))]]))

# The settings allowlist guardrail.
(def- model-refused (rule "model refused" 1
  [["surface" (required (enum-rule ["set_model" "cycle_model" "spawn" "create_session" "session_start"] "session_start"))]
   ["provider_category" (optional (enum-rule provider-categories "custom"))]
   ["model_category" (optional (enum-rule model-categories "custom"))]]))

# `session archived` (v1): the daemon `kill` path.
(def- session-archived (rule "session archived" 1
  [["session_id" (required (uuid-kind))]
   ["duration_ms" (required (duration))]]))

# A settled ipython cell that rendered as bash (v2): its executed
# `bash()` line share and command count, never command text. One of the
# standalone TUI events (with `agent command used`),
# tracked per render by the upstream #3307
# addition and kept intact.
(def- tui-ipython-bash-rendered (rule "tui ipython bash rendered" 2
  [["bash_lines" (required (counter))]
   ["cell_lines" (required (counter))]
   ["count" (required (counter))]]))

# One resume-picker run ended (v2): the folder scope it ended on (for an
# opened session, the scope it was resumed from), the folder toggle's
# flips, and whether a session opened. Standalone because `tui exit`
# sits at the backend's 128-key cap. Never a path.
(def- tui-resume-picker-closed (rule "tui resume picker closed" 2
  [["scope" (required (enum-rule ["current_folder" "all_folders"] "current_folder"))]
   ["scope_toggle_count" (required (counter))]
   ["outcome" (required (enum-rule ["opened" "exited"] "exited"))]]))

# One image paste attempt (v2): where the image came from (clipboard data, a clipboard file
# copy, a pasted or dropped path), how it ended (`text`: Ctrl+V found no image and pasted the
# clipboard's text), and the attached format. Standalone because
# `tui exit` sits at the backend's 128-key cap (an attach also counts `tui_image_paste_count`
# there). Never a path, a size, or image content.
(def- tui-image-paste (rule "tui image paste" 2
  [["source" (required (enum-rule ["clipboard" "clipboard_file" "path"] "clipboard"))]
   ["outcome" (required (enum-rule ["attached" "text" "no_image" "too_large" "unreadable"] "no_image"))]
   ["format" (required (enum-rule ["png" "jpeg" "gif" "webp" "none"] "none"))]]))

# One crash notice shown in the interactive UI (v2): which fault the user was told about (a
# hosted session crashing, recovering or being given up on; the daemon's own death; the fault
# a reconnecting window found recorded on its session). Standalone because `tui exit` sits at
# the backend's 128-key cap. Never the fault's message, its location, or a session id.
(def- tui-crash-notice (rule "tui crash notice" 2
  [["kind" (required (enum-rule ["session_crashed" "session_recovered" "session_failed" "daemon_death" "session_last_crash"] "session_crashed"))]]))

# One `/login` settled a credential save (v2): the credential's kind, the slot it went to (the
# provider's default slot or a new named credential beside it), the surface that ran the login,
# and how it ended. Never a provider, a label, an account id, or any credential material.
(def- agent-credential-added (rule "agent credential added" 2
  [["kind" (required (enum-rule ["api_key" "oauth"] "api_key"))]
   ["slot" (required (enum-rule ["default" "named"] "default"))]
   ["surface" (required (enum-rule ["login" "model_picker" "onboarding"] "login"))]
   ["outcome" (required (enum-rule ["saved" "failed" "cancelled"] "failed"))]]))

# One interactive run started its session pinned to a stored named credential (v2): `source` is
# how the pin was chosen (`flag`: `--credential`). Never a provider, a label, or a credential id.
(def- agent-credential-pinned (rule "agent credential pinned" 2
  [["source" (required (enum-rule ["flag"] "flag"))]]))

# One interactive run's profile state (v2), at run start: whether the run creates sessions under
# a profile, and how many profiles the agent dir stores. Never a profile name.
(def- agent-profile-state (rule "agent profile state" 2
  [["profile_active" (required (boolean-kind))]
   ["profile_count" (required (counter))]]))

# One interactive run used the tray's pickers (v2), emitted at the run's exit when it did: the
# model and effort pickers a click on the tray's model id or thinking level opened, and the
# thinking levels applied that the model's catalog entry does not list. Standalone because
# `tui exit` sits at the backend's 128-key cap. Counts only.
(def- tui-toolbar-pickers-used (rule "tui toolbar pickers used" 2
  [["model_picker_open_count" (required (counter))]
   ["effort_picker_open_count" (required (counter))]
   ["unlisted_effort_count" (required (counter))]]))

# One interactive run rewound with the Esc Esc / `/tree` selector (v2), emitted at the run's
# exit when it did: the rewinds by choice (code and conversation, conversation only, code only),
# the files they restored, and the code restores that found no checkpoint or failed. Standalone
# because `tui exit` sits at the backend's 128-key cap. Counts only, never a path or an entry.
(def- tui-rewinds-used (rule "tui rewinds used" 2
  [["code_and_conversation_count" (required (counter))]
   ["conversation_only_count" (required (counter))]
   ["code_only_count" (required (counter))]
   ["files_restored_count" (required (counter))]
   ["no_checkpoint_count" (required (counter))]
   ["failed_count" (required (counter))]]))

# One interactive run showed inline transcript images (v2), emitted at the run's exit when
# any image was shown: the distinct images drawn per protocol, the protocol the terminal
# resolved to, how many times an image was opened full-screen with a click, and how many
# distinct images that viewer showed through Tern's own surface, and how many images' previews
# were zoomed onto their content past a uniform border. Standalone because `tui exit` sits at
# the backend's 128-key cap. Counts only, never image content, dimensions, or a path.
(def- tui-inline-images-rendered (rule "tui inline images rendered" 2
  [["protocol" (required (enum-rule ["kitty" "iterm2" "sixel" "half_block"] "half_block"))]
   ["kitty_count" (required (counter))]
   ["iterm2_count" (required (counter))]
   ["sixel_count" (required (counter))]
   ["half_block_count" (required (counter))]
   ["viewer_opened_count" (optional (counter))]
   ["tern_count" (optional (counter))]
   ["cropped_count" (optional (counter))]]))

# One interactive run used the todo tray or the kernel-question panel (v2), emitted at the
# run's exit when any count is nonzero. Standalone because `tui exit` sits at the backend's
# 128-key cap. Counts only: never item text, a question, a choice, or an answer.
(def- tui-todos-and-questions (rule "tui todos and questions" 2
  [["todo_tray_toggle_count" (required (counter))]
   ["question_answer_count" (required (counter))]
   ["question_digit_answer_count" (required (counter))]
   ["question_other_answer_count" (required (counter))]
   ["question_decline_count" (required (counter))]
   ["question_click_count" (required (counter))]]))

# One interactive run opened or closed transcript blocks with a click (v2), emitted at the
# run's exit when any count is nonzero: a tool card's output, an assistant thinking block, a
# cell card's edit diffs, a cell card's MCP text results; and how many MCP text results its
# cell cards rendered as Markdown. Standalone because `tui exit` sits at the backend's 128-key cap.
# Counts only: never a block's content.
(def- tui-blocks-toggled (rule "tui blocks toggled" 2
  [["card_toggle_count" (required (counter))]
   ["thinking_toggle_count" (required (counter))]
   ["diff_toggle_count" (required (counter))]
   ["mcp_text_toggle_count" (optional (counter))]
   ["mcp_text_shown_count" (optional (counter))]]))

# One `/usage` page run ended (v2): how each half landed (the quota cards and the local spend
# history), the card count, whether the details view opened, the refreshes, and the tray's
# rate-limit reset chips shown since the last close. Standalone
# because `tui exit` sits at the backend's 128-key cap. Never an account, an amount, or a URL.
(def- tui-usage-page-closed (rule "tui usage page closed" 2
  [["provider_count" (required (counter))]
   ["quotas" (required (enum-rule ["loaded" "partial" "failed" "empty" "loading"] "loading"))]
   ["spend" (required (enum-rule ["loaded" "failed" "empty" "loading"] "loading"))]
   ["details_opened" (required (boolean-kind))]
   ["refresh_count" (required (counter))]
   ["reset_chip_shown_count" (required (counter))]
   ["billed_call_count" (optional (counter))]
   ["plan_call_count" (optional (counter))]
   ["free_call_count" (optional (counter))]]))

# One context-window run ended (v2): where it opened from (the tray gauge's click, `/context`,
# or its key), how its breakdown request landed, and the category and subagent rows it showed.
# Standalone because `tui exit` sits at the backend's 128-key cap. Counts and enums only.
(def- tui-context-window-closed (rule "tui context window closed" 2
  [["source" (required (enum-rule ["click" "command" "shortcut"] "command"))]
   ["breakdown" (required (enum-rule ["loaded" "unavailable" "failed" "loading"] "loading"))]
   ["category_count" (required (counter))]
   ["subagent_count" (required (counter))]]))

# One `/model` picker run ended (v2): whether it switched models, the filter-chip and sort key
# presses, whether a chip was active at the close, the closing sort, and the action menu's use
# (opens, favorite toggles, defaults set, effort applies, details opens). Standalone because
# `tui exit` sits at the backend's 128-key cap. Counts and enums only: never a model, a
# provider, or the search text.
(def- tui-model-picker-closed (rule "tui model picker closed" 2
  [["outcome" (required (enum-rule ["switched" "closed"] "closed"))]
   ["chip_change_count" (required (counter))]
   ["sort_change_count" (required (counter))]
   ["filters_active" (required (boolean-kind))]
   ["sort" (required (enum-rule ["recent" "name" "price" "context"] "recent"))]
   ["action_menu_count" (required (counter))]
   ["favorite_toggle_count" (required (counter))]
   ["default_set_count" (required (counter))]
   ["effort_set_count" (required (counter))]
   ["details_count" (required (counter))]
   ["account_set_count" (required (counter))]]))

# `tui exit` (v1, enriched): one per interactive session run (each agents
# view handoff ends one), carrying that run's adoption counters (the TUI
# interactions, the client-side feature outcomes, the input-stage counts
# and maxima) instead of one event per interaction.
(def- tui-exit (rule "tui exit" 1
  [["exit_reason" (required (enum-rule ["ctrl_c_twice" "ctrl_d" "session_request" "daemon_closed"] "daemon_closed"))]
   ["turn_active" (required (boolean-kind))]
   ["tui_scroll_count" (optional (counter))]
   ["tui_live_tool_timer_count" (optional (counter))]
   ["tui_stall_shown_count" (optional (counter))]
   ["tui_mention_pill_count" (optional (counter))]
   ["tui_draft_recall_count" (optional (counter))]
   ["tui_selection_count" (optional (counter))]
   ["tui_click_count" (optional (counter))]
   ["tui_menu_open_count" (optional (counter))]
   ["tui_slash_accept_count" (optional (counter))]
   ["tui_menu_search_count" (optional (counter))]
   ["tui_activity_open_count" (optional (counter))]
   ["tui_subagents_open_count" (optional (counter))]
   ["tui_scoped_agent_count" (optional (counter))]
   ["tui_image_paste_count" (optional (counter))]
   ["tui_input_queued_count" (optional (counter))]
   ["tui_queue_edit_count" (optional (counter))]
   ["tui_queue_dispatch_count" (optional (counter))]
   ["tui_prompt_stash_count" (optional (counter))]
   ["tui_bash_shortcut_count" (optional (counter))]
   ["tui_bash_bang_count" (optional (counter))]
   ["tui_external_editor_count" (optional (counter))]
   ["tui_scoped_models_count" (optional (counter))]
   ["tui_suspend_count" (optional (counter))]
   ["tui_agents_action_count" (optional (counter))]
   ["tui_enhanced_keys_kitty" (optional (boolean-kind))]
   ["tui_enhanced_keys_modify_other_keys" (optional (boolean-kind))]
   ["tui_hyperlinks_enabled" (optional (boolean-kind))]
   ["feature_model_initiated_count" (optional (counter))]
   ["feature_model_completed_count" (optional (counter))]
   ["feature_model_failed_count" (optional (counter))]
   ["feature_model_canceled_count" (optional (counter))]
   ["feature_model_unavailable_count" (optional (counter))]
   ["feature_login_initiated_count" (optional (counter))]
   ["feature_login_completed_count" (optional (counter))]
   ["feature_login_failed_count" (optional (counter))]
   ["feature_login_canceled_count" (optional (counter))]
   ["feature_login_unavailable_count" (optional (counter))]
   ["feature_logout_initiated_count" (optional (counter))]
   ["feature_logout_completed_count" (optional (counter))]
   ["feature_logout_failed_count" (optional (counter))]
   ["feature_logout_canceled_count" (optional (counter))]
   ["feature_logout_unavailable_count" (optional (counter))]
   ["feature_effort_initiated_count" (optional (counter))]
   ["feature_effort_completed_count" (optional (counter))]
   ["feature_effort_failed_count" (optional (counter))]
   ["feature_effort_canceled_count" (optional (counter))]
   ["feature_effort_unavailable_count" (optional (counter))]
   ["feature_goal_initiated_count" (optional (counter))]
   ["feature_goal_completed_count" (optional (counter))]
   ["feature_goal_failed_count" (optional (counter))]
   ["feature_goal_canceled_count" (optional (counter))]
   ["feature_goal_unavailable_count" (optional (counter))]
   ["feature_new_initiated_count" (optional (counter))]
   ["feature_new_completed_count" (optional (counter))]
   ["feature_new_failed_count" (optional (counter))]
   ["feature_new_canceled_count" (optional (counter))]
   ["feature_new_unavailable_count" (optional (counter))]
   ["feature_resume_initiated_count" (optional (counter))]
   ["feature_resume_completed_count" (optional (counter))]
   ["feature_resume_failed_count" (optional (counter))]
   ["feature_resume_canceled_count" (optional (counter))]
   ["feature_resume_unavailable_count" (optional (counter))]
   ["feature_fork_initiated_count" (optional (counter))]
   ["feature_fork_completed_count" (optional (counter))]
   ["feature_fork_failed_count" (optional (counter))]
   ["feature_fork_canceled_count" (optional (counter))]
   ["feature_fork_unavailable_count" (optional (counter))]
   ["feature_clone_initiated_count" (optional (counter))]
   ["feature_clone_completed_count" (optional (counter))]
   ["feature_clone_failed_count" (optional (counter))]
   ["feature_clone_canceled_count" (optional (counter))]
   ["feature_clone_unavailable_count" (optional (counter))]
   ["feature_tree_initiated_count" (optional (counter))]
   ["feature_tree_completed_count" (optional (counter))]
   ["feature_tree_failed_count" (optional (counter))]
   ["feature_tree_canceled_count" (optional (counter))]
   ["feature_tree_unavailable_count" (optional (counter))]
   ["feature_feedback_initiated_count" (optional (counter))]
   ["feature_feedback_completed_count" (optional (counter))]
   ["feature_feedback_failed_count" (optional (counter))]
   ["feature_feedback_canceled_count" (optional (counter))]
   ["feature_feedback_unavailable_count" (optional (counter))]
   ["feature_rewind_initiated_count" (optional (counter))]
   ["feature_rewind_completed_count" (optional (counter))]
   ["feature_rewind_failed_count" (optional (counter))]
   ["feature_rewind_canceled_count" (optional (counter))]
   ["feature_rewind_unavailable_count" (optional (counter))]
   ["feature_summary_initiated_count" (optional (counter))]
   ["feature_summary_completed_count" (optional (counter))]
   ["feature_summary_failed_count" (optional (counter))]
   ["feature_summary_canceled_count" (optional (counter))]
   ["feature_summary_unavailable_count" (optional (counter))]
   ["input_received_count" (optional (counter))]
   ["input_queued_count" (optional (counter))]
   ["input_preparation_count" (optional (counter))]
   ["input_dispatch_count" (optional (counter))]
   ["input_admitted_count" (optional (counter))]
   ["input_terminal_count" (optional (counter))]
   ["input_submitted_count" (optional (counter))]
   ["input_rejected_count" (optional (counter))]
   ["input_first_visible_status_count" (optional (counter))]
   ["input_cancellation_to_idle_count" (optional (counter))]
   ["input_received_max_ms" (optional (duration))]
   ["input_queued_max_ms" (optional (duration))]
   ["input_preparation_max_ms" (optional (duration))]
   ["input_dispatch_max_ms" (optional (duration))]
   ["input_admitted_max_ms" (optional (duration))]
   ["input_terminal_max_ms" (optional (duration))]
   ["input_submitted_max_ms" (optional (duration))]
   ["input_rejected_max_ms" (optional (duration))]
   ["input_first_visible_status_max_ms" (optional (duration))]
   ["input_cancellation_to_idle_max_ms" (optional (duration))]]))

(def- update-completed (rule "update completed" 1
  [["outcome" (required (enum-rule ["complete" "skipped" "aborted" "failed"] "failed"))]
   ["sessions_total" (required (counter))]
   ["sessions_restored" (required (counter))]
   ["sessions_failed" (required (counter))]]))

(def- update-download-started (rule "update_download_started" 1
  [["phase" (required (free-string 64))]
   ["duration_ms" (required (duration))]
   ["sessions_total" (optional (counter))]
   ["sessions_restored" (optional (counter))]
   ["sessions_failed" (optional (counter))]]))

(def- update-staged (rule "update_staged" 1
  [["phase" (required (free-string 64))]
   ["duration_ms" (required (duration))]]))

(def- update-prepare-started (rule "update_prepare_started" 1
  [["phase" (required (free-string 64))]
   ["duration_ms" (required (duration))]]))

(def- update-prepared (rule "update_prepared" 1
  [["phase" (required (free-string 64))]
   ["duration_ms" (required (duration))]]))

(def- update-stopping (rule "update_stopping" 1
  [["phase" (required (free-string 64))]
   ["duration_ms" (required (duration))]]))

(def- update-restarting (rule "update_restarting" 1
  [["phase" (required (free-string 64))]
   ["duration_ms" (required (duration))]]))

(def- update-restoring (rule "update_restoring" 1
  [["phase" (required (free-string 64))]
   ["duration_ms" (required (duration))]]))

(def- update-complete (rule "update_complete" 1
  [["phase" (required (free-string 64))]
   ["duration_ms" (required (duration))]
   ["sessions_total" (optional (counter))]
   ["sessions_restored" (optional (counter))]
   ["sessions_failed" (optional (counter))]]))

(def- update-rollback (rule "update_rollback" 1
  [["phase" (required (free-string 64))]
   ["duration_ms" (required (duration))]
   ["sessions_total" (optional (counter))]
   ["sessions_restored" (optional (counter))]
   ["sessions_failed" (optional (counter))]]))

(def- update-homebrew-refusal (rule "update_homebrew_refusal" 2
  [["kind" (required (enum-rule ["formula" "cask"] "formula"))]]))

(def- update-aborted (rule "update_aborted" 1
  [["phase" (required (free-string 64))]
   ["duration_ms" (required (duration))]]))

(def- update-failed (rule "update_failed" 1
  [["phase" (required (free-string 64))]
   ["duration_ms" (required (duration))]]))

(def- harness-refinements-changed (rule "harness refinements changed" 2
  [["enabled" (required (boolean-kind))]]))

# Adoption of the web search provider setting: the chosen provider's id only.
(def- web-search-provider-changed (rule "web search provider changed" 2
  [["provider" (required (enum-rule ["auto" "serper" "eco" "brave" "tavily" "exa" "kagi" "perplexity" "parallel" "jina" "firecrawl" "searxng" "duckduckgo" "startpage" "mojeek" "ecosia" "hackernews" "public"] "auto"))]]))

# Provider request admission for one session's process (v2), emitted at session close beside
# `agent session ended` (which sits at the 128-key cap) when any request waited for a permit or
# a provider pushed back: requests that waited, their summed wait, throttled/overloaded
# responses seen, the adaptive controller's multiplicative decreases, requests queued for a
# slot under a configured `providerLimits` cap, waits for a pooled API key's cooldown, requests
# sent again with another pooled key, and pooled keys the provider rejected. Counts only: never
# a provider URL, model, key, or key index.
(def- agent-provider-admission (rule "agent provider admission" 2
  [["session_id" (required (uuid-kind))]
   ["admission_waited_count" (required (counter))]
   ["admission_wait_ms" (required (duration))]
   ["provider_throttled_count" (required (counter))]
   ["admission_decrease_count" (required (counter))]
   ["provider_slot_queued_count" (required (counter))]
   ["provider_key_cooldown_wait_count" (required (counter))]
   ["provider_key_rotation_count" (required (counter))]
   ["provider_bad_key_count" (required (counter))]]))

# The opt-in quota fallback for one session's process (v2), emitted at session close beside
# `agent session ended` (which sits at the 128-key cap) when a provider's declared
# `auth.fallback` was consulted: fallbacks chosen for a quota-exhausted request, and quota
# failures no fallback could serve. Counts only: never a provider, model, or credential.
(def- agent-quota-fallback (rule "agent quota fallback" 2
  [["session_id" (required (uuid-kind))]
   ["quota_fallback_chosen_count" (required (counter))]
   ["quota_fallback_exhausted_count" (required (counter))]]))

# Scraped web search engine limits for one session's process (v2), emitted at session close
# beside `agent session ended` (which sits at the 128-key cap) when an engine call was skipped
# (over its learned budget or cooling down after a block) or an engine answered with a block.
# Counts only: never a query, engine response, or URL.
(def- agent-web-search-engines (rule "agent web search engines" 2
  [["session_id" (required (uuid-kind))]
   ["web_search_engine_skipped_count" (required (counter))]
   ["web_search_engine_blocked_count" (required (counter))]]))

# Session-boot admission for one session's process (v2), emitted at session close beside
# `agent session ended` (which sits at the 128-key cap) when a session boot (a subagent's
# worker spawn or a kernel start) waited for the daemon-wide boot budget or finished under
# CPU or memory pressure: boots that waited, their summed wait, and boots under pressure.
# Counts only.
(def- agent-session-boot-admission (rule "agent session boot admission" 2
  [["session_id" (required (uuid-kind))]
   ["boot_admission_waited_count" (required (counter))]
   ["boot_admission_wait_ms" (required (duration))]
   ["boot_pressure_count" (required (counter))]]))

# Provider connection re-warm for one session's process (v2), emitted at session close beside
# `agent session ended` (which sits at the 128-key cap) when a turn start re-opened an idle
# provider connection: warm-ups sent, those that found the connection closed and reconnected
# (a handshake the turn's first request no longer paid), and the summed time of those
# reconnects. Counts only: never a provider URL or origin.
(def- agent-connection-rewarm (rule "agent connection rewarm" 2
  [["session_id" (required (uuid-kind))]
   ["connection_rewarm_count" (required (counter))]
   ["connection_rewarm_reopened_count" (required (counter))]
   ["connection_rewarm_reopened_ms" (required (duration))]]))

# Goal verification adoption for one session (v2), emitted at session end beside `agent session
# ended` only when a goal ran a verifier or hit a budget: `check` runs, failures, and dedupe skips
# (an unchanged workspace), judge calls and NOT MET verdicts, and token/dollar budget stops.
# Standalone because `agent session ended` sits near the backend's 128-key cap. Counts only:
# never a command, objective, or judge text.
(def- agent-goal-verification (rule "agent goal verification" 2
  [["session_id" (required (uuid-kind))]
   ["goal_check_run_count" (required (counter))]
   ["goal_check_failed_count" (required (counter))]
   ["goal_check_skipped_count" (required (counter))]
   ["goal_judge_call_count" (required (counter))]
   ["goal_judge_not_met_count" (required (counter))]
   ["goal_token_budget_stop_count" (required (counter))]
   ["goal_cost_budget_stop_count" (required (counter))]]))

# A distribution build's one-time history import (v2), emitted by the daemon once the import
# that copies the official build's chats into the build's own agent dir settles (its automatic
# run after boot, or `import-sessions`). Counts and a size bucket only: never a path, a session
# id, or a file name.
(def- agent-sessions-imported (rule "agent sessions imported" 2
  [["trigger" (required (enum-rule ["automatic" "command"] "automatic"))]
   ["outcome" (required (enum-rule ["completed" "failed"] "failed"))]
   ["sessions_imported_count" (required (counter))]
   ["sessions_kept_count" (required (counter))]
   ["files_imported_count" (required (counter))]
   ["config_entries_added_count" (required (counter))]
   ["bytes_bucket" (required (enum-rule ["lt_1mb" "lt_100mb" "lt_1gb" "lt_10gb" "ge_10gb"] "lt_1mb"))]
   ["duration_ms" (required (duration))]]))

# Responses transport adoption for one session (v2), emitted at session end beside `agent session
# ended` (which sits at the backend's 128-key cap) only when a request chose a Responses
# transport: WebSocket requests (continuation deltas vs full context), SSE fallbacks, dropped
# continuations resent in full, the `auto` choice by reason, endpoint capability probes, and
# WebSocket requests on providers without the mode. Counts only: never an endpoint or a body.
(def- agent-responses-transport (rule "agent responses transport" 2
  [["session_id" (required (uuid-kind))]
   ["responses_websocket_request_count" (required (counter))]
   ["responses_delta_request_count" (required (counter))]
   ["responses_full_context_request_count" (required (counter))]
   ["responses_sse_fallback_count" (required (counter))]
   ["responses_stale_continuation_retry_count" (required (counter))]
   ["responses_auto_websocket_count" (required (counter))]
   ["responses_auto_sse_one_shot_count" (required (counter))]
   ["responses_auto_sse_no_websocket_wire_count" (required (counter))]
   ["responses_auto_sse_unsupported_count" (required (counter))]
   ["responses_auto_sse_demoted_count" (required (counter))]
   ["responses_probe_count" (required (counter))]
   ["responses_probe_failed_count" (required (counter))]
   ["responses_websocket_without_wire_count" (required (counter))]]))

# Background endpoint discovery in the session's worker (v2), emitted at session end beside
# `agent session ended` only when discovery probed or moved an endpoint: zero-cost probes sent,
# probes that found the Responses route or its WebSocket mode, endpoints whose built-in models
# moved from Chat Completions to the Responses wire, and moved endpoints demoted after the route
# failed. Counts only: never a host or a URL.
(def- agent-endpoint-discovery (rule "agent endpoint discovery" 2
  [["session_id" (required (uuid-kind))]
   ["endpoint_probe_count" (required (counter))]
   ["endpoint_found_responses_count" (required (counter))]
   ["endpoint_found_websocket_count" (required (counter))]
   ["endpoint_upgrade_count" (required (counter))]
   ["endpoint_demotion_count" (required (counter))]]))

# How a session's recorded assistant calls are paid for (v2), emitted at session end beside
# `agent session ended` (which sits near the backend's 128-key cap) when the session recorded a
# classified call: the calls per billing mode. Counts only: never a cost, a provider, a model,
# or a credential.
(def- agent-billing-modes (rule "agent billing modes" 2
  [["session_id" (required (uuid-kind))]
   ["billing_pay_as_you_go_count" (required (counter))]
   ["billing_plan_count" (required (counter))]
   ["billing_flat_rate_count" (required (counter))]
   ["billing_free_count" (required (counter))]
   ["billing_unknown_count" (required (counter))]]))

# Agent-to-agent messaging (`agent_message.send`) for one session (v2), emitted at session end
# beside `agent session ended` (which sits near the backend's 128-key cap) only when a delivery
# was refused: by the sender's per-session rate bucket (`agent_message_throttled_count`) or by an
# idle receiver's per-sender wake budget (`agent_message_wake_refused_count`); a broadcast counts
# each refused recipient. Counts only: never a target, a name, or a message body.
(def- agent-messages (rule "agent messages" 2
  [["session_id" (required (uuid-kind))]
   ["agent_message_throttled_count" (required (counter))]
   ["agent_message_wake_refused_count" (required (counter))]]))

# Kernel `agent_message.wait` adoption for one session (v2), emitted at session end beside
# `agent session ended` (which sits near the backend's 128-key cap) only when the session waited:
# the waits by outcome (a message arrived, the timeout passed, the wait would have closed a
# cycle, no family member matched the sender). Counts only: never a sender, a name, or a body.
(def- agent-message-waits (rule "agent message waits" 2
  [["session_id" (required (uuid-kind))]
   ["agent_message_wait_message_count" (required (counter))]
   ["agent_message_wait_timeout_count" (required (counter))]
   ["agent_message_wait_cycle_count" (required (counter))]
   ["agent_message_wait_no_sender_count" (required (counter))]]))

# Error enrichment (v2), emitted at session end beside `agent session ended` (which sits near the
# backend's 128-key cap) only when a cell failed or awaited a failed `bash()` command: results that
# got the source lines around their error locations, the locations attached, the parsed locations
# left out (outside the workspace, unreadable, or past the cap), source reads that ran out of
# time, and the failed commands seen. Counts only: never a path, a line, a command, or output.
(def- agent-error-enrichment (rule "agent error enrichment" 2
  [["session_id" (required (uuid-kind))]
   ["error_enrichment_count" (required (counter))]
   ["error_location_count" (required (counter))]
   ["error_location_skipped_count" (required (counter))]
   ["error_enrichment_timeout_count" (required (counter))]
   ["error_failed_command_count" (required (counter))]]))

# One descriptor-driven provider sign-in settled (v2): a models.json provider whose `auth`
# block declares `oauth`, signed in through `login <provider>` (`surface` `cli`) or the TUI's
# `/login` picker (`tui`). The flow the sign-in ran (`none` when it never started), how it
# ended, and how long it took. Never a provider id, a URL, a client id, a code, or a token.
(def- agent-provider-oauth-login (rule "agent provider oauth login" 2
  [["surface" (required (enum-rule ["cli" "tui"] "cli"))]
   ["flow" (required (enum-rule ["browser" "device_code" "none"] "none"))]
   ["outcome" (required (enum-rule ["completed" "failed" "canceled"] "failed"))]
   ["duration_ms" (required (duration))]]))

(def- agent-connect-transport (rule "agent connect transport" 2
  [["session_id" (required (uuid-kind))]
   ["connect_request_count" (required (counter))]
   ["connect_trailer_error_count" (required (counter))]
   ["connect_gzip_frame_count" (required (counter))]
   ["connect_descriptor_error_count" (required (counter))]
   ["connect_generated_value_request_count" (required (counter))]
   ["connect_derived_header_request_count" (required (counter))]
   ["connect_field_type_request_count" (required (counter))]
   ["connect_body_value_request_count" (required (counter))]
   ["connect_signed_request_count" (required (counter))]
   ["connect_content_list_request_count" (required (counter))]
   ["connect_response_rule_request_count" (required (counter))]
   ["connect_protocol_request_count" (required (counter))]]))

(def- agent-gemini-cache (rule "agent gemini cache" 2
  [["session_id" (required (uuid-kind))]
   ["gemini_cache_created_count" (required (counter))]
   ["gemini_cache_hit_count" (required (counter))]
   ["gemini_cache_fallback_count" (required (counter))]]))

(def- kernel-deprecated-alias-used (rule "kernel deprecated alias used" 2
  [["alias" (required (free-string 64))]]))

(def- agent-reuse-listing (rule "agent reuse listing" 2
  [["action" (required (enum-rule ["list" "prune"] "list"))]
   ["entries" (required (counter))]
   ["reused" (required (counter))]
   ["used_once" (required (counter))]
   ["unused" (required (counter))]
   ["pruned" (required (counter))]]))

(def- agent-transcripts-imported (rule "agent transcripts imported" 2
  [["imported_count" (required (counter))]
   ["already_stored_count" (required (counter))]
   ["failed_count" (required (counter))]
   ["bytes_bucket" (required (enum-rule bytes-buckets "lt_1mb"))]
   ["duration_ms" (required (duration))]]))

(def- agent-sessions-exported (rule "agent sessions exported" 2
  [["scope" (required (enum-rule ["session" "all"] "all"))]
   ["written_count" (required (counter))]
   ["unchanged_count" (required (counter))]
   ["failed_count" (required (counter))]]))

(def- tui-shortcut-overlay-opened (rule "tui shortcut overlay opened" 2 []))

(def- tui-mouse-selection (rule "tui mouse selection" 2
  [["kind" (required (enum-rule ["drag" "word" "line"] "drag"))]]))

(def- tui-first-frames (rule "tui first frames" 2
  [["frames" (required (counter))]
   ["prepainted" (required (boolean-kind))]]))

(def- tui-keybinding-takeovers (rule "tui keybinding takeovers" 2
  [["takeovers" (required (counter))]]))

(def- tui-model-recent-used (rule "tui model recent used" 2
  [["action" (required (enum-rule ["cycle" "cycle_none" "recent_pick"] "cycle"))]]))

(def- tui-transcript-navigation (rule "tui transcript navigation" 2
  [["action" (required (enum-rule ["previous_prompt" "next_prompt" "follow_new_output"] "previous_prompt"))]]))

(def- tui-transcript-search (rule "tui transcript search" 2
  [["outcome" (required (enum-rule ["jumped" "cancelled" "no_match"] "cancelled"))]
   ["steps" (required (counter))]
   ["revealed" (required (boolean-kind))]
   ["history" (required (enum-rule ["complete" "loaded_only"] "complete"))]]))

(def- tui-session-changes (rule "tui session changes" 2
  [["action" (required (enum-rule ["open" "scope" "diff" "attach"] "open"))]
   ["files" (required (counter))]
   ["untested" (required (counter))]]))

(def- tui-unfocused-signal (rule "tui unfocused signal" 2
  [["reason" (required (enum-rule ["turn_end" "question"] "turn_end"))]
   ["mode" (required (enum-rule ["bell" "notification"] "bell"))]]))

# Typed test-run summaries (v2), emitted at session end beside `agent session ended` (which sits
# near the backend's 128-key cap) only when the kernel summarized an awaited test run (cargo test,
# pytest, unittest, go test, jest, vitest): runs summarized, runs with failures, the failed tests
# they counted, the failures that got their own output handle, and runs whose whole output got a
# handle. Counts only: never a test name, a path, a command, or output.
(def- agent-test-summaries (rule "agent test summaries" 2
  [["session_id" (required (uuid-kind))]
   ["test_summary_count" (required (counter))]
   ["test_summary_failing_count" (required (counter))]
   ["test_summary_failed_test_count" (required (counter))]
   ["test_summary_failure_handle_count" (required (counter))]
   ["test_summary_stored_count" (required (counter))]]))

# Condensed command outputs (v2), emitted at session end beside `agent session ended` (which
# sits near the backend's 128-key cap) only when the kernel condensed a waited command's long
# output (`git status`/`log`/`diff --stat`/`push`/`pull`, an `npm`/`pnpm`/`yarn` install, a
# `cargo build`/`check`/`clippy`) after keeping the whole output in the spill store. Counts only:
# never a command, a path, or output.
(def- agent-condensed-outputs (rule "agent condensed outputs" 2
  [["session_id" (required (uuid-kind))]
   ["condensed_output_count" (required (counter))]]))

# The kernel's read-only command cache (v2), emitted at session end beside `agent session ended`
# (which sits near the backend's 128-key cap) only when a lookup ran: allowlisted read-only
# `bash()` commands (`git status`/`log`/`diff`, `ls`, `rg`/`grep`, `cat`) answered from the cache
# or run, and `fs.read` calls answered from the cache or read. Counts only: never a command, a
# path, or output.
(def- agent-readonly-cache (rule "agent readonly cache" 2
  [["session_id" (required (uuid-kind))]
   ["readonly_cache_hit_count" (required (counter))]
   ["readonly_cache_miss_count" (required (counter))]
   ["readonly_cache_fs_read_hit_count" (required (counter))]
   ["readonly_cache_fs_read_miss_count" (required (counter))]]))

# The built-in shell (v2), emitted at session end beside `agent session ended` (which sits
# near the backend's 128-key cap) only when a `bash()` command ran on it: commands run, the
# utilities they ran inside the process, the programs they started as processes, the utilities
# that handed their command to the program of the same name (an option the built-in does not
# implement), and the ones that could do neither because the machine has no such program.
# Counts only: never a command, a path, or output.
(def- agent-builtin-shell (rule "agent builtin shell" 2
  [["session_id" (required (uuid-kind))]
   ["builtin_shell_command_count" (required (counter))]
   ["builtin_shell_in_process_count" (required (counter))]
   ["builtin_shell_spawned_count" (required (counter))]
   ["builtin_shell_handed_over_count" (required (counter))]
   ["builtin_shell_unavailable_count" (required (counter))]]))

# Elevated commands (v2), emitted at session end beside `agent session ended` (which sits near
# the backend's 128-key cap) only when the model asked for a `bash()` command with
# administrator or root rights (`'elevated #t`): commands asked for, by how their consent step
# ended (the user approved or no consent was needed, the user declined, or no consent prompt
# could be shown) and by the route that asked (UAC, `sudo` with a graphical askpass, `pkexec`,
# `sudo -n`, or a session already elevated), and the destructive git commands (`reset --hard`,
# `clean -f`, a forced push to the default branch, ...) the `bash` guard refused or ran under
# `allow-destructive:` after saving a snapshot. Counts only: never a command, output, or
# anything the user typed.
(def- agent-elevated-commands (rule "agent elevated commands" 2
  [["session_id" (required (uuid-kind))]
   ["elevated_command_count" (required (counter))]
   ["elevated_approved_count" (required (counter))]
   ["elevated_declined_count" (required (counter))]
   ["elevated_unavailable_count" (required (counter))]
   ["elevated_uac_count" (required (counter))]
   ["elevated_sudo_askpass_count" (required (counter))]
   ["elevated_pkexec_count" (required (counter))]
   ["elevated_sudo_noninteractive_count" (required (counter))]
   ["elevated_already_elevated_count" (required (counter))]
   ["git_guard_refused_count" (required (counter))]
   ["git_guard_overridden_count" (required (counter))]]))

# The `[bash-quiet]` notices (v2), emitted at session end beside `agent session ended` (which
# sits near the backend's 128-key cap) only when the kernel reported background commands that
# had all written nothing for a quiet period: notices that woke the idle session, notices dropped
# because a turn was running, the commands the notices named, and the notices by back-off step
# (the first, second and third quiet period of one silence). Counts only: never a command, a
# path, output, or a duration.
(def- agent-bash-quiet (rule "agent bash quiet" 2
  [["session_id" (required (uuid-kind))]
   ["bash_quiet_delivered_count" (required (counter))]
   ["bash_quiet_dropped_busy_count" (required (counter))]
   ["bash_quiet_job_count" (required (counter))]
   ["bash_quiet_step_1_count" (required (counter))]
   ["bash_quiet_step_2_count" (required (counter))]
   ["bash_quiet_step_3_count" (required (counter))]]))

# `/better` adoption for one session (v2), emitted at session end beside `agent session ended`
# (which sits near the backend's 128-key cap) only when a rewrite ran: runs and how each ended
# (completed, cancelled, failed), and what the user did with an inserted rewrite (sent as is,
# edited, discarded), the kernel's brief-mode runs and how many needed no fix, the refine passes verification ran,
# and the acceptance-check rounds run at turn end with their passed and failed checks. Counts only:
# never a prompt, a rewrite, or a path.
(def- agent-better-prompt (rule "agent better prompt" 2
  [["session_id" (required (uuid-kind))]
   ["better_run_count" (required (counter))]
   ["better_completed_count" (required (counter))]
   ["better_cancelled_count" (required (counter))]
   ["better_failed_count" (required (counter))]
   ["better_sent_as_is_count" (required (counter))]
   ["better_edited_count" (required (counter))]
   ["better_discarded_count" (required (counter))]
   ["better_brief_run_count" (required (counter))]
   ["better_brief_unchanged_count" (required (counter))]
   ["better_verification_pass_count" (required (counter))]
   ["better_check_round_count" (required (counter))]
   ["better_check_passed_count" (required (counter))]
   ["better_check_failed_count" (required (counter))]]))

# Python cells that continued in the background (v2), emitted at session end beside `agent
# session ended` (which sits near the backend's 128-key cap) only when a cell was armed with a
# yield window or outlived one: cells backgrounded, how they ended (value, exception,
# interrupted), and where each armed window came from (learned from the project's recent cells,
# the model's `timeout`, the user's `pythonCellTimeoutMs`, or the cold 60 s default). Counts only:
# never code, output, a value, a cell id, or a duration.
(def- agent-repl-background-cells (rule "agent repl background cells" 2
  [["session_id" (required (uuid-kind))]
   ["cell_backgrounded_count" (required (counter))]
   ["cell_background_ok_count" (required (counter))]
   ["cell_background_error_count" (required (counter))]
   ["cell_background_interrupted_count" (required (counter))]
   ["cell_window_learned_count" (required (counter))]
   ["cell_window_timeout_count" (required (counter))]
   ["cell_window_setting_count" (required (counter))]
   ["cell_window_default_count" (required (counter))]]))

# Kernel calls refused before the function ran (v2), emitted at session end beside `agent
# session ended` (which sits near the backend's 128-key cap) only when a call was refused: calls
# that named an option the function does not declare, gave an option twice, gave an option no
# value, passed too few or too many arguments, or passed an MCP tool an argument its schema does
# not declare. Counts only: never a function, an option's or argument's name, or a value.
(def- agent-kernel-call-refusals (rule "agent kernel call refusals" 2
  [["session_id" (required (uuid-kind))]
   ["call_refused_unknown_option_count" (required (counter))]
   ["call_refused_repeated_option_count" (required (counter))]
   ["call_refused_option_without_value_count" (required (counter))]
   ["call_refused_arity_count" (required (counter))]
   ["call_refused_tool_argument_count" (required (counter))]]))

# `job-wait until:` (formerly `wait-until`) waits inside the turn (v2), emitted at session end beside `agent session ended`
# (which sits near the backend's 128-key cap) only when a cell waited: waits started, and how
# many ended with their condition met or at their timeout (the rest were stopped with their
# cell). Counts only: never a condition, a command, a label, a value, or a duration.
(def- agent-kernel-waits (rule "agent kernel waits" 2
  [["session_id" (required (uuid-kind))]
   ["wait_until_count" (required (counter))]
   ["wait_until_met_count" (required (counter))]
   ["wait_until_timed_out_count" (required (counter))]]))

# Reads of the kernel API reference from cells (v2), emitted at session end beside `agent
# session ended` (which sits near the backend's 128-key cap) only when a cell read it:
# `api-help` calls, `api-help search:` calls, and the searches that matched no passage. Counts only:
# never a topic, a query, or what was printed.
(def- agent-kernel-reference-lookups (rule "agent kernel reference lookups" 2
  [["session_id" (required (uuid-kind))]
   ["api_help_count" (required (counter))]
   ["api_search_count" (required (counter))]
   ["api_search_miss_count" (required (counter))]]))

# Secret masking of cell results (v2), emitted at session end beside `agent session ended`
# (which sits near the backend's 128-key cap) only when a cell result had secret-like values
# masked before the model read it: the results masked, and the values masked by kind (a
# credential auth.json holds, a private key block, an AWS access key id, a GitHub token, an
# `sk-` API key, a Slack token, a Google API key, a JSON Web Token, an env-style secret line).
# Counts only: never a value, a variable's name, or output.
(def- agent-secret-masking (rule "agent secret masking" 2
  [["session_id" (required (uuid-kind))]
   ["secret_masked_result_count" (required (counter))]
   ["secret_masked_credential_count" (required (counter))]
   ["secret_masked_private_key_count" (required (counter))]
   ["secret_masked_aws_count" (required (counter))]
   ["secret_masked_github_count" (required (counter))]
   ["secret_masked_api_key_count" (required (counter))]
   ["secret_masked_slack_count" (required (counter))]
   ["secret_masked_google_count" (required (counter))]
   ["secret_masked_jwt_count" (required (counter))]
   ["secret_masked_env_count" (required (counter))]]))

# The kernel's per-cell step budget (v2), emitted at session end beside `agent session ended`
# (which sits near the backend's 128-key cap) only when a cell was stopped by its step budget
# or changed the budget (`session-info "step-budget"`). Counts only: never code, output, a
# limit, or a count of steps.
(def- agent-kernel-step-budget (rule "agent kernel step budget" 2
  [["session_id" (required (uuid-kind))]
   ["cell_step_budget_exhausted_count" (required (counter))]
   ["cell_step_budget_changed_count" (required (counter))]]))

# The kernel's fan-outs (v2), emitted at session end beside `agent session ended` (which sits
# near the backend's 128-key cap) only when a cell ran one: fan-outs run (`par-map`, `par`), the
# tasks they ran, their host requests sent while another of the same fan-out was in flight, the
# fan-outs a task's error stopped, and the fan-outs the kernel ran on its own (a `map` or
# `for-each` of a read-only host function), and the times a background cell parked off the
# engine to wait on the host, and the `[jobs-done]` notices that told of several background
# commands of one cell at once (and the commands they named), and the `eval` cells that started
# while the model still streamed their message (`speculativeLaunch`). Counts only: never code, a
# value, a request, or a duration.
(def- agent-kernel-concurrency (rule "agent kernel concurrency" 2
  [["session_id" (required (uuid-kind))]
   ["fan_out_count" (required (counter))]
   ["fan_out_task_count" (required (counter))]
   ["fan_out_overlapped_count" (required (counter))]
   ["fan_out_failed_count" (required (counter))]
   ["fan_out_automatic_count" (required (counter))]
   ["fan_out_stopped_task_count" (required (counter))]
   ["cell_parked_count" (required (counter))]
   ["jobs_done_notice_count" (required (counter))]
   ["jobs_done_job_count" (required (counter))]
   ["scoped_job_own_notice_count" (required (counter))]
   ["cell_early_start_count" (required (counter))]]))

# `autoDelegateLargeReads` for one session (v2), emitted at session end beside `agent session
# ended` only when the setting is on and a cell ended: results a read-only reader summarized,
# results at or under the threshold that reached the model whole, and readers that failed or a
# spending cap refused (their result reached the model whole). Counts only: never a result, a
# summary, or a size.
(def- agent-auto-delegations (rule "agent auto delegations" 2
  [["session_id" (required (uuid-kind))]
   ["auto_delegation_summary_count" (required (counter))]
   ["auto_delegation_below_threshold_count" (required (counter))]
   ["auto_delegation_failed_count" (required (counter))]
   ["auto_delegation_cost_refused_count" (required (counter))]]))

# Kernel workspace checkpoints (`checkpoint.create/list/restore`) adoption for one session (v2),
# emitted at session end beside `agent session ended` (which sits at the backend's 128-key cap)
# only when the session used them: checkpoints taken, listings, and restores by outcome
# (restored, declined or unanswered, refused because the user turned the setting off) plus failed calls.
# Counts only: never a label, an id, or a path.
(def- agent-repl-checkpoint (rule "agent repl checkpoint" 2
  [["session_id" (required (uuid-kind))]
   ["checkpoint_created_count" (required (counter))]
   ["checkpoint_list_count" (required (counter))]
   ["checkpoint_restored_count" (required (counter))]
   ["checkpoint_restore_declined_count" (required (counter))]
   ["checkpoint_restore_disabled_count" (required (counter))]
   ["checkpoint_failed_count" (required (counter))]]))

# Kernel `context-edit` adoption for one session (v2), emitted at session end beside `agent
# session ended` only when the session edited its context: results dropped from and restored to
# the model's request view, notes set or cleared, and refused calls. Counts only: never a
# handle, a note, or a result.
(def- agent-context-edits (rule "agent context edits" 2
  [["session_id" (required (uuid-kind))]
   ["context_edit_drop_count" (required (counter))]
   ["context_edit_restore_count" (required (counter))]
   ["context_edit_note_count" (required (counter))]
   ["context_edit_refused_count" (required (counter))]]))

# Kernel `rlm.abort` (stop a child's current turn, keep the child) adoption for one session
# (v2), emitted at session end beside `agent session ended` (which sits at the backend's 128-key
# cap) only when the session aborted a child: aborts that stopped a turn, aborts of an idle
# child, and failed calls. Counts only: never a child id or name.
(def- agent-rlm-child-abort (rule "agent rlm child abort" 2
  [["session_id" (required (uuid-kind))]
   ["rlm_abort_aborted_count" (required (counter))]
   ["rlm_abort_idle_count" (required (counter))]
   ["rlm_abort_failed_count" (required (counter))]]))

# The adaptive delegation depth bound for one session (v2), emitted at session end beside `agent
# session ended` (which sits near the backend's 128-key cap) only when the bound moved or a
# brief followed it: raises after children came back checked and passing, drops after failed
# or timed-out children, and brief-mode `better` runs scaled to the remaining bound. Counts
# only: never a child id, a name, or a brief.
(def- agent-rlm-delegation-depth (rule "agent rlm delegation depth" 2
  [["session_id" (required (uuid-kind))]
   ["rlm_depth_raised_count" (required (counter))]
   ["rlm_depth_lowered_count" (required (counter))]
   ["rlm_depth_scaled_brief_count" (required (counter))]]))

# `rlm.collect` rows that reported a child waiting on the collecting session (v2), emitted at
# session end beside `agent session ended` (which sits near the backend's 128-key cap) only when
# a collect returned such a row: the child was parked in an `agent_message.wait` for its
# parent's message, so the collect did not wait for it. Counts only: never a child id or name.
(def- agent-rlm-collect-waits (rule "agent rlm collect waits" 2
  [["session_id" (required (uuid-kind))]
   ["rlm_collect_waiting_on_you_count" (required (counter))]]))

# Children spawned from an `rlm-spawn` task list (v2), emitted at session end beside `agent
# session ended` only when a cell spawned one: each child its parent's cell collects into one
# table instead of a settle notice, those of them started in a worktree of their own
# (`worktree: #t`), and the kernel engines the task lists' announcements started building for
# their children. Counts only: never a name, a prompt, or an answer.
(def- agent-rlm-task-lists (rule "agent rlm task lists" 2
  [["session_id" (required (uuid-kind))]
   ["rlm_task_list_child_count" (required (counter))]
   ["rlm_task_list_worktree_child_count" (required (counter))]
   ["rlm_fan_out_kernel_build_count" (required (counter))]]))

# Paged-out output for one session (v2), emitted at session end beside `agent session ended`
# (which sits near the backend's 128-key cap) only when the session spilled or read paged-out
# output: spills (cut cell output and thinned results written to the session's spill store), their
# size as a bucket, spills the store could not keep, evictions, and the kernel `ctx.*` reads.
# Counts and a size bucket only: never a handle, a pattern, or any output text.
(def- agent-context-paging (rule "agent context paging" 2
  [["session_id" (required (uuid-kind))]
   ["spill_count" (required (counter))]
   ["spill_bytes_bucket" (required (enum-rule ["none" "lt_1mb" "lt_16mb" "lt_64mb" "lt_256mb" "ge_256mb"] "none"))]
   ["spill_not_stored_count" (required (counter))]
   ["spill_evicted_count" (required (counter))]
   ["ctx_page_count" (required (counter))]
   ["ctx_grep_count" (required (counter))]
   ["ctx_tail_count" (required (counter))]
   ["ctx_info_count" (required (counter))]]))

# Surprise-weighted previews (v2), emitted at session end beside `agent session ended` (which sits
# near the backend's 128-key cap) only when the session built one: previews of spilled cell
# output and thinned tool results, the lines they kept, dropped, folded as repeats, and folded as
# learned noise, the noise patterns the session learned, and the `output-*` reads that followed
# (fewer means the previews chose well). Counts only: never a line, a pattern, or output.
(def- agent-previews (rule "agent previews" 2
  [["session_id" (required (uuid-kind))]
   ["preview_count" (required (counter))]
   ["preview_kept_line_count" (required (counter))]
   ["preview_dropped_line_count" (required (counter))]
   ["preview_repeat_collapsed_count" (required (counter))]
   ["preview_noise_line_count" (required (counter))]
   ["preview_noise_pattern_learned_count" (required (counter))]
   ["preview_followup_read_count" (required (counter))]]))

# Kernel `rlm.decide(...)` adoption for one session (v2), emitted at session end beside `agent
# session ended` only when the session asked for a decision: decisions made, decisions refused
# at the per-cell bound, and failed decision calls. Counts only: never a question, an option,
# or a choice.
(def- agent-repl-decide (rule "agent repl decide" 2
  [["session_id" (required (uuid-kind))]
   ["decide_count" (required (counter))]
   ["decide_limited_count" (required (counter))]
   ["decide_failed_count" (required (counter))]]))

# Kernel `rlm.query(...)` adoption for one session (v2), emitted at session end beside `agent
# session ended` only when the session asked a query: queries answered and queries that failed
# (a spending cap's refusal, a provider error, a timeout). Counts only: never a prompt, a
# context, or an answer.
(def- agent-repl-query (rule "agent repl query" 2
  [["session_id" (required (uuid-kind))]
   ["query_count" (required (counter))]
   ["query_failed_count" (required (counter))]
   ["query_model_count" (required (counter))]]))

# Kernel event bus (`event.*`) adoption for one session (v2), emitted at session end beside
# `agent session ended` (which sits near the backend's 128-key cap) only when the session used
# it: sources defined (all kinds, then the timer, folder-watch and webhook ones), events published and the subscriptions they matched, subscriptions made
# and cancelled, and refused calls. Counts only: never a source name, a payload, or a prompt.
(def- agent-kernel-events (rule "agent kernel events" 2
  [["session_id" (required (uuid-kind))]
   ["event_source_define_count" (required (counter))]
   ["event_source_define_timer_count" (required (counter))]
   ["event_source_define_watch_count" (required (counter))]
   ["event_source_define_webhook_count" (required (counter))]
   ["event_publish_count" (required (counter))]
   ["event_publish_matched_count" (required (counter))]
   ["event_subscribe_count" (required (counter))]
   ["event_unsubscribe_count" (required (counter))]
   ["event_request_failed_count" (required (counter))]]))

# Event workers (`event-define kind: "subscription" worker:`) for one session (v2), emitted at
# session end beside `agent session ended` only when one of the session's worker subscriptions
# heard an event: workers that ran (by reach: local, web or worktree), worktree workers that left a patch, workers that failed, workers whose spawn was refused (the
# depth bound, a closed session), events dropped because a worker's lane was full, and workers a
# spending cap stopped. Counts only: never a source name, a brief, a payload, a URL, a domain, or an answer.
(def- agent-event-workers (rule "agent event workers" 2
  [["session_id" (required (uuid-kind))]
   ["event_worker_local_run_count" (required (counter))]
   ["event_worker_web_run_count" (required (counter))]
   ["event_worker_worktree_run_count" (required (counter))]
   ["event_worker_patch_count" (required (counter))]
   ["event_worker_failed_count" (required (counter))]
   ["event_worker_refused_count" (required (counter))]
   ["event_worker_dropped_count" (required (counter))]
   ["event_worker_cost_refused_count" (required (counter))]]))

# Kernel native file search (`fs.grep`/`fs.glob`/`fs.find`) adoption for one session (v2),
# emitted at session end beside `agent session ended` (which sits near the backend's 128-key cap)
# only when the session searched: calls by operation, failures, capped calls, results returned,
# the slowest call, and the calls the daemon's directory-listing cache answered or had to walk
# for. Counts only: never a pattern, a path, or a match.
(def- agent-fs-search (rule "agent fs search" 2
  [["session_id" (required (uuid-kind))]
   ["fs_grep_count" (required (counter))]
   ["fs_glob_count" (required (counter))]
   ["fs_find_count" (required (counter))]
   ["fs_search_failed_count" (required (counter))]
   ["fs_search_truncated_count" (required (counter))]
   ["fs_search_result_count" (required (counter))]
   ["fs_search_max_ms" (required (duration))]
   ["fs_listing_cache_hit_count" (optional (counter))]
   ["fs_listing_cache_miss_count" (optional (counter))]]))

# Kernel anchored (hashline) file reads and edits (`fs.read`/`fs.edit`) adoption for one session
# (v2), emitted at session end beside `agent session ended` (which sits near the backend's 128-key
# cap) only when the session used them: reads and lines shown, failed reads, patches applied and
# the edits in them, patches rejected for stale anchors and the stale anchors, failed edits, and
# whole-file writes (`fs.write`: all, those that created the file, and failed ones), and outline
# reads (`fs-read outline: #t`) with the definitions they listed.
# Counts only: never a path, an anchor, or file content.
(def- agent-fs-edit (rule "agent fs edit" 2
  [["session_id" (required (uuid-kind))]
   ["fs_read_count" (required (counter))]
   ["fs_read_line_count" (required (counter))]
   ["fs_read_failed_count" (required (counter))]
   ["fs_edit_count" (required (counter))]
   ["fs_edit_op_count" (required (counter))]
   ["fs_edit_rejected_count" (required (counter))]
   ["fs_edit_stale_anchor_count" (required (counter))]
   ["fs_edit_failed_count" (required (counter))]
   ["fs_write_count" (optional (counter))]
   ["fs_write_created_count" (optional (counter))]
   ["fs_write_failed_count" (optional (counter))]
   ["fs_outline_count" (optional (counter))]
   ["fs_outline_definition_count" (optional (counter))]]))

# Diff-only re-reads for one session (v2), emitted at session end beside `agent session ended`
# only when the session re-read a file it had seen: whole-file re-reads shown as one
# "unchanged" line, as a diff against the seen version, or whole (the seen version left the
# context, or the diff was no smaller). Counts only: never a path or file content.
(def- agent-fs-rereads (rule "agent fs rereads" 2
  [["session_id" (required (uuid-kind))]
   ["fs_reread_unchanged_count" (required (counter))]
   ["fs_reread_diff_count" (required (counter))]
   ["fs_reread_full_count" (required (counter))]]))

# Edit-then-check (v2), emitted at session end beside `agent session ended` (which sits near the
# backend's 128-key cap) only when an edit was checked: checks run after an edit (`fs.edit` or the
# `edit` skill), those that found diagnostics, those that outlived the edit's wait (their
# diagnostics arrive as a notice), those dropped because their learned cost exceeds their benefit,
# and those that could not run. Counts only: never a path, a command, or output.
(def- agent-edit-checks (rule "agent edit checks" 2
  [["session_id" (required (uuid-kind))]
   ["edit_check_run_count" (required (counter))]
   ["edit_check_found_count" (required (counter))]
   ["edit_check_late_count" (required (counter))]
   ["edit_check_skipped_count" (required (counter))]
   ["edit_check_failed_count" (required (counter))]]))

# Kernel `fs.symbol` adoption (v2), emitted at session end beside `agent session ended` (which sits
# near the backend's 128-key cap) only when the session asked a query: queries answered from the
# project's symbol index, those answered before its first full pass (partial), and the definitions
# and references returned. Counts only: never a name or a path.
(def- agent-symbol-index (rule "agent symbol index" 2
  [["session_id" (required (uuid-kind))]
   ["symbol_query_count" (required (counter))]
   ["symbol_query_partial_count" (required (counter))]
   ["symbol_definition_count" (required (counter))]
   ["symbol_reference_count" (required (counter))]]))

# Kernel `fs.read` neighbour prefetch (v2), emitted at session end beside `agent session ended`
# (which sits near the backend's 128-key cap) only when a read prefetched: reads that paged their
# likely next reads (test file, imports, callers) out to the spill store, the handles issued, those
# the model went on to use (an `output-*` read or an `fs-read` of the file) and those left unused, and
# reads the learned share left without handles. Counts only: never a path.
(def- agent-prefetch (rule "agent prefetch" 2
  [["session_id" (required (uuid-kind))]
   ["prefetch_read_count" (required (counter))]
   ["prefetch_issued_count" (required (counter))]
   ["prefetch_used_count" (required (counter))]
   ["prefetch_unused_count" (required (counter))]
   ["prefetch_skipped_count" (required (counter))]]))

# How the kernel's `(fs-edit path (list (cons 'old old-str) (cons 'new new-str)))` found the text it replaced (v2), emitted at
# session end beside `agent session ended` (which sits near the backend's 128-key cap) only when
# an edit matched or missed: edits applied by each step of its normalization ladder (exact,
# trailing whitespace ignored, indentation ignored, Unicode punctuation folded, literal escapes
# unescaped), and edits refused for an `old-str` carrying `fs-read` anchor prefixes, failed as
# ambiguous (the first step to find it found it more than once), failed as not found, or failed
# as not found while `new-str` is in the file once (the edit looks already applied); and, since
# the CRLF/LF line-ending step and the edit-safety checks, edits matched with line endings read
# alike, `fs-edit`s warned for changing lines the session had not read in the file's current
# state, and `fs-edit`/`fs-write` calls on a generated file refused or forced with `force: #t`.
# Counts only: never a path, a string, or file content.
(def- agent-edit-matches (rule "agent edit matches" 2
  [["session_id" (required (uuid-kind))]
   ["edit_exact_count" (required (counter))]
   ["edit_trailing_whitespace_count" (required (counter))]
   ["edit_indentation_count" (required (counter))]
   ["edit_unicode_punctuation_count" (required (counter))]
   ["edit_unescaped_count" (required (counter))]
   ["edit_anchor_prefix_refused_count" (required (counter))]
   ["edit_ambiguous_count" (required (counter))]
   ["edit_not_found_count" (required (counter))]
   ["edit_already_applied_count" (required (counter))]
   ["edit_line_ending_count" (optional (counter))]
   ["edit_unread_lines_warned_count" (optional (counter))]
   ["edit_generated_refused_count" (optional (counter))]
   ["edit_forced_count" (optional (counter))]]))

# Kernel `rlm.hypotheses(...)` adoption for one session (v2), emitted at session end beside
# `agent session ended` (which sits near the backend's 128-key cap) only when a run finished:
# runs, the approaches they tried (one worktree and child each), the approaches that passed the
# acceptance check, and the runs no approach won. Counts only: never a task, an approach, a
# check, or a diff.
(def- agent-repl-hypotheses (rule "agent repl hypotheses" 2
  [["session_id" (required (uuid-kind))]
   ["hypotheses_run_count" (required (counter))]
   ["hypotheses_approach_count" (required (counter))]
   ["hypotheses_passed_count" (required (counter))]
   ["hypotheses_no_winner_count" (required (counter))]]))

# Kernel `attach-image` adoption for one session (v2), emitted at session end beside `agent
# session ended` only when the session attached an image or left one out of a request: images
# sent as their file is, as PNG and as JPEG, those resized, cropped (`crop:`) and padded to
# the minimum size, and the PDF pages rendered (`pages:`); the images requests left out for the
# provider's image budget (summed over requests: an image left out of three requests counts
# three); and the calls that asked a model about images (`ask:`) or had them described as text
# for a model that takes none. Counts only: never a path, a region, a page number, a question,
# or pixels.
(def- agent-attached-images (rule "agent attached images" 2
  [["session_id" (required (uuid-kind))]
   ["image_attached_original_count" (required (counter))]
   ["image_attached_png_count" (required (counter))]
   ["image_attached_jpeg_count" (required (counter))]
   ["image_resized_count" (required (counter))]
   ["image_cropped_count" (required (counter))]
   ["image_padded_count" (required (counter))]
   ["image_pdf_page_count" (required (counter))]
   ["image_evicted_count" (required (counter))]
   ["image_ask_count" (required (counter))]
   ["image_described_count" (required (counter))]]))

# Kernel `mcp.login` and past-session recall (`rlm.session.search`, `rlm.session.messages(
# session=...)`) adoption for one session (v2), emitted at session end beside `agent session
# ended` (which sits at the backend's 128-key cap) only when the session used them: logins by
# outcome (logged in, failed, no interactive login in the run), searches, the hits they
# returned, saved-transcript reads, and failed recall calls. Counts only: never a server, a
# query, a session, or a snippet.
(def- agent-kernel-login-and-recall (rule "agent kernel login and recall" 2
  [["session_id" (required (uuid-kind))]
   ["kernel_mcp_login_count" (required (counter))]
   ["kernel_mcp_login_failed_count" (required (counter))]
   ["kernel_mcp_login_unavailable_count" (required (counter))]
   ["session_search_count" (required (counter))]
   ["session_search_hit_count" (required (counter))]
   ["session_search_read_count" (required (counter))]
   ["session_search_failed_count" (required (counter))]]))

# Kernel MCP tool calls for one session (v2), emitted at session end beside `agent session
# ended` only when the session called an MCP tool or its prompt named a server's functions:
# calls made through a server's namespace function (`server/tool`) and through `mcp-call`, and
# how many servers the system prompt listed with their functions (`mcpPromptDocs`), the
# kernel's requests for the Cua Driver server (`cua`, the computer-use entry `/mcp` connects in
# one step), the calls whose result the server's `resultTransforms` reshaped, the updates of
# subscribed resources queued for the model, and the stdio servers the session joined because
# another session in the daemon already ran them. Counts only: never a server name, a tool, a
# resource, or arguments.
(def- agent-mcp-calls (rule "agent mcp calls" 2
  [["session_id" (required (uuid-kind))]
   ["mcp_namespace_call_count" (required (counter))]
   ["mcp_call_count" (required (counter))]
   ["mcp_prompt_listed_server_count" (required (counter))]
   ["mcp_cua_driver_use_count" (required (counter))]
   ["mcp_result_transformed_count" (required (counter))]
   ["mcp_resource_update_count" (required (counter))]
   ["mcp_shared_join_count" (required (counter))]]))

# Kernel user pings (`agent-send to: 'user`) and `model.set_effort(...)` adoption for one session (v2), emitted at
# session end beside `agent session ended` (which sits near the backend's 128-key cap) only when
# the session pinged or switched effort: pings, pings nobody was attached to see, and effort
# switches applied and refused. Counts only: never a message or a level.
(def- agent-repl-notify (rule "agent repl notify" 2
  [["session_id" (required (uuid-kind))]
   ["notify_count" (required (counter))]
   ["notify_undelivered_count" (required (counter))]
   ["effort_set_count" (required (counter))]
   ["effort_refused_count" (required (counter))]]))

# Auto-refine adoption for one session (v2), emitted at session end beside `agent session ended`
# only when the session started a review: reviews a compaction armed, reviews a turn interval
# armed, how many of those ran under `autoRefine.everyTurn` (a reflection per turn), and the
# review and refinement calls by the request they went out as (forked from the session's
# cached prefix under `autoRefine.sharedPrefix`, or standalone). Counts only: never a prompt, a
# transcript, or a harness entry.
(def- agent-auto-refine (rule "agent auto refine" 2
  [["session_id" (required (uuid-kind))]
   ["auto_refine_compact_review_count" (required (counter))]
   ["auto_refine_turn_review_count" (required (counter))]
   ["auto_refine_every_turn_review_count" (required (counter))]
   ["auto_refine_shared_prefix_round_count" (required (counter))]
   ["auto_refine_standalone_round_count" (required (counter))]]))

# Kernel `rlm.reload()` and `settings.get()` adoption for one session (v2), emitted at session
# end beside `agent session ended` (which sits near the backend's 128-key cap) only when the
# session reloaded or read its settings: reloads, the skills they added, and settings reads.
# Counts only: never a skill name, a path, or a setting value.
(def- agent-repl-reload (rule "agent repl reload" 2
  [["session_id" (required (uuid-kind))]
   ["repl_reload_count" (required (counter))]
   ["repl_reload_skills_added_count" (required (counter))]
   ["repl_settings_get_count" (required (counter))]]))

# Kernel `rz-*` (the installed Rizin reverse-engineering program, driven over a pipe) adoption
# for one session (v2), emitted at session end beside `agent session ended` (which sits near the
# backend's 128-key cap) only when the session used it: sessions opened without and with the
# debugger, text and JSON commands answered, commands interrupted by a time limit or a stopped
# cell, rizins that died, and opens refused because rizin is not installed. Counts only: never a
# target, a path, a command, or output.
(def- agent-repl-rizin (rule "agent repl rizin" 2
  [["session_id" (required (uuid-kind))]
   ["rizin_open_count" (required (counter))]
   ["rizin_debug_open_count" (required (counter))]
   ["rizin_command_count" (required (counter))]
   ["rizin_json_command_count" (required (counter))]
   ["rizin_interrupted_count" (required (counter))]
   ["rizin_died_count" (required (counter))]
   ["rizin_not_installed_count" (required (counter))]]))

# Kernel session-owned scheduled jobs (`schedule.add/list/cancel`) adoption for one session
# (v2), emitted at session end beside `agent session ended` (which sits at the backend's 128-key
# cap) only when the session used them: jobs added by kind, listings, cancels, and refused calls.
# Counts only: never a prompt, a schedule, or a job id.
(def- agent-repl-schedule (rule "agent repl schedule" 2
  [["session_id" (required (uuid-kind))]
   ["schedule_once_added_count" (required (counter))]
   ["schedule_recurring_added_count" (required (counter))]
   ["schedule_list_count" (required (counter))]
   ["schedule_cancelled_count" (required (counter))]
   ["schedule_rejected_count" (required (counter))]]))

# The kernel `todo.*` and `ask(...)` adoption counters for one session (v2), emitted at session
# close beside `agent session ended` (which sits at the 128-key cap) when the session used
# either or ran a turn of 4 or more cells where the todo reminder watches (a root session a
# user can see): `multi_cell_turn_count` counts those turns, the adoption's denominator.
# `todo_reminder_count` counts the `[todo-reminder]` rows the model was sent, and
# `todo_set_after_reminder_count` the reminders the model answered with a list change.
# `todo_turn_end_reminder_count` counts the turn-end reminders that continued a run with open
# items, `todo_turn_end_continue_count` those the model answered with another cell, and the
# `_headless_count` pair the same two in a run no user watches (a print, json or RPC run, a
# subagent), each also in the total; `todo_item_dropped_count` counts the items marked
# `dropped`. `question_item_count` counts the
# questions asked (a form's every question), `question_interrupted_count` the forms the user
# left for a message of their own, `question_note_count` the notes they wrote on options, and
# `question_note_image_count` those notes that carry images;
# `question_timed_out_note_image_count` counts the note images a timed-out form kept (its
# draft named them by handle), and `question_note_image_described_count` the note images
# described as text for a session whose model takes no images.
# Counts only: never item text, a
# question, a choice, or an answer.
(def- agent-todos-and-questions (rule "agent todos and questions" 2
  [["session_id" (required (uuid-kind))]
   ["todo_list_set_count" (required (counter))]
   ["todo_item_done_count" (required (counter))]
   ["todo_reminder_count" (required (counter))]
   ["todo_set_after_reminder_count" (required (counter))]
   ["multi_cell_turn_count" (required (counter))]
   ["todo_item_dropped_count" (required (counter))]
   ["todo_turn_end_reminder_count" (required (counter))]
   ["todo_turn_end_continue_count" (required (counter))]
   ["todo_turn_end_reminder_headless_count" (required (counter))]
   ["todo_turn_end_continue_headless_count" (required (counter))]
   ["question_asked_count" (required (counter))]
   ["question_answered_count" (required (counter))]
   ["question_declined_count" (required (counter))]
   ["question_timed_out_count" (required (counter))]
   ["question_no_user_count" (required (counter))]
   ["question_cancelled_count" (required (counter))]
   ["question_interrupted_count" (required (counter))]
   ["question_item_count" (required (counter))]
   ["question_note_count" (required (counter))]
   ["question_note_image_count" (required (counter))]
   ["question_timed_out_note_image_count" (required (counter))]
   ["question_note_image_described_count" (required (counter))]]))

# Spend adoption for one session (v2), emitted at session end beside `agent session ended`
# (which sits near the backend's 128-key cap) only when the session read its usage (kernel
# `usage.get()`) or met a `costLimits` cap: the warnings at 80% of a cap and the model requests a
# cap refused. Counts only: never a cost, a cap, a token number, a provider, or a quota.
(def- agent-usage-reads (rule "agent usage reads" 2
  [["session_id" (required (uuid-kind))]
   ["usage_read_count" (required (counter))]
   ["cost_limit_warning_count" (required (counter))]
   ["cost_limit_stop_count" (required (counter))]]))

# Kernel `web.read` adoption for one session (v2), emitted at session end beside `agent session
# ended` (which sits near the backend's 128-key cap) only when the session read a URL: reads,
# failures, reads by kind (a site route such as arXiv/GitHub/Stack Exchange, a PDF, a generic
# page, a page shaped by `format:`/`transform:`), truncated reads, and the slowest read. Counts only: never a URL, a title, or content.
(def- agent-web-reads (rule "agent web reads" 2
  [["session_id" (required (uuid-kind))]
   ["web_read_count" (required (counter))]
   ["web_read_failed_count" (required (counter))]
   ["web_read_site_count" (required (counter))]
   ["web_read_pdf_count" (required (counter))]
   ["web_read_page_count" (required (counter))]
   ["web_read_transformed_count" (required (counter))]
   ["web_read_truncated_count" (required (counter))]
   ["web_read_max_ms" (required (duration))]]))

# Kernel `web.crawl` adoption for one session, emitted at session end beside `agent web reads`
# only when the session crawled a site: crawls, crawls that failed outright, plain, rendered
# (a local browser) and smart (HTTP first, the browser when a page needs it) crawls, pages returned, crawls whose identity the user's `web.crawl` settings
# changed (robots.txt, user agent, headers, cookies, proxies, stealth), crawls that wrote a WARC
# archive, crawls with a `format:`/`transform:` and with `extract:`, rendered crawls and
# captures that started with cookies the session's jar held for the site, crawls with
# `automate:` and the model calls it made, the slowest crawl,
# `web-read save:` png / pdf captures (png ones with a `marks:` overlay) and their failures, `web-read select:` calls and their
# failures, and `web-automate` runs (failed, refused because `web.crawl.ai` is off, the steps
# they ran and the model calls they made).
# Counts only: never a URL, a pattern, a selector, a title, a setting's value, or content.
(def- agent-web-crawls (rule "agent web crawls" 2
  [["session_id" (required (uuid-kind))]
   ["web_crawl_count" (required (counter))]
   ["web_crawl_failed_count" (required (counter))]
   ["web_crawl_plain_count" (required (counter))]
   ["web_crawl_rendered_count" (required (counter))]
   ["web_crawl_smart_count" (required (counter))]
   ["web_crawl_page_count" (required (counter))]
   ["web_crawl_identity_count" (required (counter))]
   ["web_crawl_warc_count" (required (counter))]
   ["web_crawl_transformed_count" (required (counter))]
   ["web_crawl_extract_count" (required (counter))]
   ["web_crawl_session_cookie_count" (required (counter))]
   ["web_crawl_automate_count" (required (counter))]
   ["web_crawl_automate_model_call_count" (required (counter))]
   ["web_crawl_max_ms" (required (duration))]
   ["web_screenshot_count" (required (counter))]
   ["web_pdf_count" (required (counter))]
   ["web_screenshot_marked_count" (required (counter))]
   ["web_capture_failed_count" (required (counter))]
   ["web_capture_session_cookie_count" (required (counter))]
   ["web_extract_count" (required (counter))]
   ["web_extract_failed_count" (required (counter))]
   ["web_automate_count" (required (counter))]
   ["web_automate_failed_count" (required (counter))]
   ["web_automate_refused_count" (required (counter))]
   ["web_automate_step_count" (required (counter))]
   ["web_automate_model_call_count" (required (counter))]]))

# Kernel `worktree` adoption for one session (v2), emitted at session end beside
# `agent session ended` (which sits near the backend's 128-key cap) only when the session used a
# worktree: created, diffed, merged into the checkout, committed to a branch, merges that found
# conflicts, removed, and failed operations. Counts only: never a name, a path, or a diff.
(def- agent-worktrees (rule "agent worktrees" 2
  [["session_id" (required (uuid-kind))]
   ["worktree_created_count" (required (counter))]
   ["worktree_diff_count" (required (counter))]
   ["worktree_merged_count" (required (counter))]
   ["worktree_branched_count" (required (counter))]
   ["worktree_conflict_count" (required (counter))]
   ["worktree_removed_count" (required (counter))]
   ["worktree_failed_count" (required (counter))]]))

# ------------------------------------------------------------------
# Order
(def capability-events-before-session-end
  "The capability events emitted before `agent session ended`."
  [agent-todos-and-questions])

(def capability-events-after-session-end
  "The capability events emitted after `agent session ended`, in emission order."
  [agent-better-prompt
   agent-web-reads
   agent-web-crawls
   agent-fs-search
   agent-fs-edit
   agent-fs-rereads
   agent-repl-schedule
   agent-repl-checkpoint
   agent-usage-reads
   agent-worktrees
   agent-context-paging
   agent-rlm-child-abort
   agent-rlm-delegation-depth
   agent-repl-reload
   agent-kernel-login-and-recall
   agent-mcp-calls
   agent-repl-notify
   agent-repl-decide
   agent-repl-background-cells
   agent-previews
   agent-symbol-index
   agent-prefetch
   agent-readonly-cache
   agent-repl-hypotheses
   agent-edit-checks
   agent-test-summaries
   agent-condensed-outputs
   agent-repl-rizin
   agent-builtin-shell
   agent-kernel-call-refusals
   agent-rlm-collect-waits
   agent-kernel-waits
   agent-edit-matches
   agent-bash-quiet
   agent-elevated-commands
   agent-kernel-reference-lookups
   agent-kernel-events
   agent-auto-refine
   agent-context-edits
   agent-attached-images
   agent-secret-masking
   agent-kernel-step-budget
   agent-kernel-concurrency
   agent-repl-query
   agent-rlm-task-lists
   agent-event-workers
   agent-auto-delegations])

(def catalog
  "Every catalogued event, flattened, in the Rust catalog's order."
  [agent-goal-verification
   harness-refinements-changed
   web-search-provider-changed
   agent-started
   agent-run-completed
   agent-session-ended
   agent-command-used
   autocompact-threshold-changed
   onboarding-stage
   onboarding-completed
   agent-startup-stage
   agent-installation-stage
   startup
   daemon-event
   model-refused
   session-archived
   tui-exit
   tui-ipython-bash-rendered
   tui-resume-picker-closed
   tui-usage-page-closed
   tui-image-paste
   tui-crash-notice
   tui-transcript-navigation
   tui-transcript-search
   tui-model-recent-used
   tui-shortcut-overlay-opened
   tui-mouse-selection
   tui-keybinding-takeovers
   tui-first-frames
   tui-unfocused-signal
   tui-session-changes
   agent-reuse-listing
   agent-credential-added
   agent-credential-pinned
   agent-profile-state
   tui-context-window-closed
   tui-model-picker-closed
   tui-inline-images-rendered
   tui-toolbar-pickers-used
   tui-rewinds-used
   tui-todos-and-questions
   tui-blocks-toggled
   agent-sessions-imported
   agent-transcripts-imported
   agent-sessions-exported
   kernel-deprecated-alias-used
   agent-billing-modes
   agent-messages
   agent-message-waits
   agent-error-enrichment
   agent-provider-oauth-login
   agent-responses-transport
   agent-provider-admission
   agent-web-search-engines
   agent-session-boot-admission
   agent-connection-rewarm
   agent-connect-transport
   agent-gemini-cache
   agent-quota-fallback
   agent-endpoint-discovery
   update-completed
   update-download-started
   update-staged
   update-prepare-started
   update-prepared
   update-stopping
   update-restarting
   update-restoring
   update-complete
   update-rollback
   update-homebrew-refusal
   update-aborted
   update-failed
   ;capability-events-before-session-end
   ;capability-events-after-session-end])

# ------------------------------------------------------------------
# Lookup and the adjust layer

(def- by-name (tabseq [r :in catalog] (r :name) r))
(def- base-by-key (struct ;(mapcat identity base-properties)))

(defn lookup "The rule of event `name`, or nil." [name] (by-name name))

(defn feature-outcome-key
  "The `feature_<name>_<outcome>_count` key for a feature outcome in the fixed vocabularies, else nil."
  [feature outcome]
  (when (and (index-of feature feature-names) (index-of outcome feature-outcomes))
    (string "feature_" feature "_" outcome "_count")))

(defn input-stage-key
  "The `input_<stage>` key prefix for an input stage in the fixed vocabulary, else nil."
  [stage]
  (when (index-of stage input-stages) (string "input_" stage)))

(defn uuid?
  "True for a hex uuid in the canonical dashed shape."
  [x]
  (and (string? x) (= 36 (length x))
       (all |(if (index-of $ [8 13 18 23])
               (= (x $) (chr "-"))
               (let [c (x $)] (or (<= 48 c 57) (<= 97 c 102) (<= 65 c 70))))
            (range 36))))

(defn cap-string
  "`s` cut to at most `max` bytes, on a UTF-8 character boundary."
  [s max]
  (if (<= (length s) max)
    s
    (do (var end max)
      (while (and (pos? end) (= 0x80 (band (s end) 0xC0))) (-- end))
      (string/slice s 0 end))))

(defn primitive?
  "True for a value a property may hold: a string, a number, a boolean or :null."
  [x]
  (or (string? x) (number? x) (boolean? x) (= x :null)))

(defn- finite? [n] (and (= n n) (not= n math/inf) (not= n math/-inf)))

(defn- normalize
  ```A value normalized by its rule, or nil when the value cannot stand for
  the property (it is dropped).```
  [r v]
  (def nullable (r :nullable))
  (case (r :kind)
    :enum (cond (and (string? v) (index-of v (r :values))) v
                (and nullable (= v :null)) :null
                (r :fallback))
    :number (cond (and nullable (= v :null)) :null
                  (not (number? v)) nil
                  (not (finite? v)) (unless (r :integer) 0)
                  (= v (math/floor v)) (if (neg? v) nil (min v (r :max)))
                  (r :integer) nil
                  (if (neg? v) 0 (min v (r :max))))
    :cost (cond (and nullable (= v :null)) :null
                (not (number? v)) nil
                (or (not (finite? v)) (neg? v)) 0
                (min v (r :max)))
    :boolean (cond (boolean? v) v (and nullable (= v :null)) :null)
    :uuid (when (uuid? v) v)
    :version (when (string? v) (cap-string v 64))
    :string (when (string? v) (cap-string v (r :max)))
    :map (when (and (dictionary? v) (all primitive? (values v))) v)))

(defn sanitize
  ```Normalize event `name`'s properties (a dictionary with string keys)
  against its rule. Returns [properties adjusted]: the normalized properties
  as a struct and how many were changed or dropped. An event outside the
  catalog passes through unchanged.```
  [name properties]
  (def r (lookup name))
  (if (nil? r)
    [properties 0]
    (do
      (var adjusted 0)
      (def out @{})
      # A normalized value is nil when it is dropped (false is a value).
      (eachp [k v] properties
        (def rule (or (base-by-key k) ((r :by-key) k)))
        (def n (when rule (normalize rule v)))
        (if (nil? n)
          (++ adjusted)
          (do (unless (or (base-by-key k) (deep= n v)) (++ adjusted)) (put out k n))))
      [(table/to-struct out) adjusted])))
