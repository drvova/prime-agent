package telemetry

// What a session reports: its start, each run, its end, and what its process counted.
@(rodata)
session_events := []Event_Rule {
	// Goal verification adoption for one session (v2), emitted at session end beside `agent session
	// ended` only when a goal ran a verifier or hit a budget: `check` runs, failures, and dedupe
	// skips (an unchanged workspace), judge calls and NOT MET verdicts, and token/dollar budget
	// stops. Standalone because `agent session ended` sits near the backend's 128-key cap. Counts
	// only: never a command, objective, or judge text.
	{
		name = "agent goal verification",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"goal_check_run_count", COUNT, .Required},
			{"goal_check_failed_count", COUNT, .Required},
			{"goal_check_skipped_count", COUNT, .Required},
			{"goal_judge_call_count", COUNT, .Required},
			{"goal_judge_not_met_count", COUNT, .Required},
			{"goal_token_budget_stop_count", COUNT, .Required},
			{"goal_cost_budget_stop_count", COUNT, .Required},
		},
	},
	{
		name = "harness refinements changed",
		properties = {
			{"enabled", Boolean{}, .Required},
		},
	},
	// Session creation, depth-0 only.
	{
		name = "agent started",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"skill_count", COUNT, .Optional},
			{"python_skill_count", COUNT, .Optional},
			{"scheme_skill_count", COUNT, .Optional},
		},
	},
	// `agent run completed` (v1, enriched in v2): run finalize.
	{
		name = "agent run completed",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"outcome", Choice{RUN_OUTCOMES, "error"}, .Required},
			{"duration_ms", DURATION, .Required},
			{"visible_ttft_ms", DURATION, .Optional},
			{"first_model_event_ms", DURATION, .Optional},
			{"model_latency_ms", DURATION, .Optional},
			{"max_model_latency_ms", DURATION, .Optional},
			{"model_call_count", COUNT, .Optional},
			{"turn_count", COUNT, .Optional},
			{"tool_call_count", COUNT, .Optional},
			{"tool_error_count", COUNT, .Optional},
			{"input_tokens", TOKENS, .Optional},
			{"output_tokens", TOKENS, .Optional},
			{"cache_read_tokens", TOKENS, .Optional},
			{"cache_write_tokens", TOKENS, .Optional},
			{"total_tokens", TOKENS, .Optional},
			{"compaction_count", COUNT, .Optional},
			// Compactions that stood a stub in for the removed turns, with no model call.
			{"stub_compaction_count", COUNT, .Optional},
			// Summaries started in the background ahead of the threshold
			// (`compaction.backgroundPercent`), adopted by the compaction that came due, or
			// discarded.
			{"background_compaction_started_count", COUNT, .Optional},
			{"background_compaction_used_count", COUNT, .Optional},
			{"background_compaction_discarded_count", COUNT, .Optional},
			// Prepared background summaries committed before a prompt that found the prompt cache
			// expired (idle compaction).
			{"idle_compaction_count", COUNT, .Optional},
			// Compaction summaries that ran on the default fast model (`auxiliaryModel` unset: the
			// cheapest model on the session's provider).
			{"fast_model_summary_count", COUNT, .Optional},
			// Compaction summaries the provider's own compaction wrote (provider-native compaction;
			// the run's `provider_category` names the provider).
			{"native_compaction_count", COUNT, .Optional},
			{"retry_count", COUNT, .Optional},
			// The stream loop guard: model calls cut for repeating themselves,
			// retries after such a cut, and repeated-tool-call nudges.
			{"loop_guard_trip_count", COUNT, .Optional},
			{"loop_guard_retry_count", COUNT, .Optional},
			{"loop_guard_tool_repeat_nudge_count", COUNT, .Optional},
			// Loop requests that changed bytes inside the previous request's
			// prefix (compaction included), and the bytes they did not keep.
			{"cache_prefix_break_count", COUNT, .Optional},
			{"cache_prefix_break_bytes", TOKENS, .Optional},
			{"provider_category", Choice{PROVIDER_CATEGORIES, "custom"}, .Optional},
			{"model_category", Choice{MODEL_CATEGORIES, "custom"}, .Optional},
			{"error_category", Nullable_Choice{ERROR_CATEGORIES, "other"}, .Optional},
			{"run_id", Uuid{}, .Optional},
			{"run_index", COUNT, .Optional},
			{"trigger", Choice{RUN_TRIGGERS, "unknown"}, .Optional},
			{"stop_reason", Choice{STOP_REASONS, "unknown"}, .Optional},
			{"terminal_outcome", Choice{TERMINAL_OUTCOMES, "unknown"}, .Optional},
			{"successful_model_call_count", COUNT, .Optional},
			{"usage_complete", Boolean{}, .Optional},
			{"estimated_cost_usd", Cost{}, .Optional},
			{"error_subtype", Choice{ERROR_SUBTYPES, "unknown"}, .Optional},
			{"first_reasoning_ms", DURATION, .Optional},
			{"run_to_first_text_ms", DURATION, .Optional},
			{"tool_duration_ms", DURATION, .Optional},
			{"retry_wait_ms", DURATION, .Optional},
			{"compaction_duration_ms", DURATION, .Optional},
			{"max_stream_gap_ms", DURATION, .Optional},
			// The folded per-run aggregates (one event per run):
			{"model_latency_p50_ms", DURATION, .Optional},
			{"model_error_count", COUNT, .Optional},
			// Bounded `bash()` awaits that returned the finished result inside
			// their wait window vs yielded a still-running snapshot (set only
			// when the run had any).
			{"bash_wait_completed_count", COUNT, .Optional},
			{"bash_wait_yielded_count", COUNT, .Optional},
			// The harness metrics (pa-core `run_metrics`): how the run ended, its eval cells,
			// replies cut off at the output limit or by a dropped stream and stalled replies that
			// it continued, admitted subagent spawns, cache-prefix breaks (set only when a request
			// could be compared), the token-weighted cache hit rate, and how full the context was
			// at its compactions.
			{"end_reason", Choice{TURN_END_REASONS, "unknown"}, .Optional},
			{"eval_cell_count", COUNT, .Optional},
			{"output_limit_continuation_count", COUNT, .Optional},
			{"stalled_reply_recovery_count", COUNT, .Optional},
			{"stream_drop_continuation_count", COUNT, .Optional},
			{"eval_cell_duration_ms", DURATION, .Optional},
			{"subagent_spawn_count", COUNT, .Optional},
			{"cache_read_break_count", COUNT, .Optional},
			{"cache_hit_percent", Percent{100}, .Optional},
			{"compaction_context_percent_min", Percent{1000}, .Optional},
			{"compaction_context_percent_max", Percent{1000}, .Optional},
		},
		families = {
			{"error_*_count", {ERROR_CATEGORIES}, COUNT},
			{"tool_*_call_count", {FOLDED_TOOLS}, COUNT},
			{"tool_*_error_count", {FOLDED_TOOLS}, COUNT},
			{"tool_*_duration_ms", {FOLDED_TOOLS}, DURATION},
			{"tool_*_max_duration_ms", {FOLDED_TOOLS}, DURATION},
			{"*_tool_call_count", {"mcp custom"}, COUNT},
			{"*_tool_error_count", {"mcp custom"}, COUNT},
			{"*_tool_duration_ms", {"mcp custom"}, DURATION},
			{"*_tool_max_duration_ms", {"mcp custom"}, DURATION},
		},
	},
	// Session dispose.
	{
		name = "agent session ended",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"duration_ms", DURATION, .Required},
			{"prompt_count", COUNT, .Optional},
			{"run_count", COUNT, .Optional},
			{"successful_run_count", COUNT, .Optional},
			{"failed_run_count", COUNT, .Optional},
			{"aborted_run_count", COUNT, .Optional},
			{"tool_call_count", COUNT, .Optional},
			{"compaction_count", COUNT, .Optional},
			{"model_call_count", COUNT, .Optional},
			{"input_tokens", TOKENS, .Optional},
			{"output_tokens", TOKENS, .Optional},
			{"cache_read_tokens", TOKENS, .Optional},
			{"cache_write_tokens", TOKENS, .Optional},
			{"total_tokens", TOKENS, .Optional},
			{"terminal_outcome", Choice{TERMINAL_OUTCOMES, "unknown"}, .Optional},
			// The folded per-session counters:
			{"retry_count", COUNT, .Optional},
			{"model_error_count", COUNT, .Optional},
			{"skill_use_count", COUNT, .Optional},
			{"mcp_connector_use_count", COUNT, .Optional},
			{"kernel_bootstrap_count", COUNT, .Optional},
			{"kernel_bootstrap_cold_count", COUNT, .Optional},
			{"kernel_bootstrap_failed_count", COUNT, .Optional},
			{"kernel_bootstrap_max_ms", DURATION, .Optional},
			{"rlm_child_usage_count", COUNT, .Optional},
			{"rlm_child_input_tokens", TOKENS, .Optional},
			{"rlm_child_output_tokens", TOKENS, .Optional},
			{"rlm_child_cache_read_tokens", TOKENS, .Optional},
			{"rlm_child_cache_write_tokens", TOKENS, .Optional},
			{"rlm_child_cost", Cost{}, .Optional},
			// Native web search (the query and provider never upload).
			{"web_search_count", COUNT, .Optional},
			{"web_search_failed_count", COUNT, .Optional},
			{"web_search_fallback_count", COUNT, .Optional},
			{"web_search_keyless_count", COUNT, .Optional},
			{"web_search_result_count", COUNT, .Optional},
			{"web_search_max_ms", DURATION, .Optional},
			// Request-view thinning of aged tool results (counts only).
			{"context_thinned_request_count", COUNT, .Optional},
			{"context_thinned_result_count", COUNT, .Optional},
			{"context_thinned_chars_saved", TOKENS, .Optional},
			{"context_thinned_tokens_saved", TOKENS, .Optional},
			// Prompt-cache warming and savings: request counts and estimated
			// dollars only (never a prompt, model, or provider).
			{"cache_warm_sent_count", COUNT, .Optional},
			{"cache_warm_skipped_count", COUNT, .Optional},
			{"cache_warm_cost_usd", Cost{}, .Optional},
			{"cache_savings_usd", Cost{}, .Optional},
			// Subdirectory AGENTS.md/CLAUDE.md files appended to the conversation
			// (a count only: never a path or the file's text).
			{"nested_context_file_count", COUNT, .Optional},
			// Provider auth descriptors (strategy and counters only: never a
			// provider, URL, account, or token).
			{"auth_strategy", Choice{AUTH_STRATEGIES, "unknown"}, .Optional},
			{"auth_token_exchange_count", COUNT, .Optional},
			{"auth_refresh_failed_count", COUNT, .Optional},
			{"auth_rejected_retry_count", COUNT, .Optional},
		},
		families = {
			{FEATURE_KEY, {FEATURE_NAMES, FEATURE_OUTCOMES}, COUNT},
		},
	},
	// The reuse listing was shown (`list`) or the entries the user named were removed (`prune`)
	// (v2). `entries` is how many skills and global harness entries the listing covered, and
	// `reused`, `used_once` and `unused` how many of them stood so; `pruned` is how many a prune
	// removed (0 for a listing). Never a name, a key, a path, or an entry's content.
	{
		name = "agent reuse listing",
		properties = {
			{"action", Choice{"list prune", "list"}, .Required},
			{"entries", COUNT, .Required},
			{"reused", COUNT, .Required},
			{"used_once", COUNT, .Required},
			{"unused", COUNT, .Required},
			{"pruned", COUNT, .Required},
		},
	},
	// One `/login` settled a credential save (v2): the credential's kind, the slot it went to (the
	// provider's default slot or a new named credential beside it), the surface that ran the login,
	// and how it ended. Never a provider, a label, an account id, or any credential material.
	{
		name = "agent credential added",
		properties = {
			{"kind", Choice{"api_key oauth", "api_key"}, .Required},
			{"slot", Choice{"default named", "default"}, .Required},
			{"surface", Choice{"login model_picker onboarding", "login"}, .Required},
			{"outcome", Choice{"saved failed cancelled", "failed"}, .Required},
		},
	},
	// One interactive run started its session pinned to a stored named credential (v2): `source` is
	// how the pin was chosen (`flag`: `--credential`). Never a provider, a label, or a credential
	// id.
	{
		name = "agent credential pinned",
		properties = {
			{"source", Choice{"flag", "flag"}, .Required},
		},
	},
	// One interactive run's profile state (v2), at run start: whether the run creates sessions
	// under a profile, and how many profiles the agent dir stores. Never a profile name.
	{
		name = "agent profile state",
		properties = {
			{"profile_active", Boolean{}, .Required},
			{"profile_count", COUNT, .Required},
		},
	},
	// A kernel told its one-time notice for a deprecated name (v2): a renamed function's alias, as
	// the kernel's `deprecated/aliases.txt` lists it. Once per kernel and name. The name is drawn
	// from the kernel's own fixed list, never from a cell's text.
	{
		name = "kernel deprecated alias used",
		properties = {
			{"alias", Text{64}, .Required},
		},
	},
	// How a session's recorded assistant calls are paid for (v2), emitted at session end beside
	// `agent session ended` (which sits near the backend's 128-key cap) when the session recorded a
	// classified call: the calls per billing mode. Counts only: never a cost, a provider, a model,
	// or a credential.
	{
		name = "agent billing modes",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"billing_pay_as_you_go_count", COUNT, .Required},
			{"billing_plan_count", COUNT, .Required},
			{"billing_flat_rate_count", COUNT, .Required},
			{"billing_free_count", COUNT, .Required},
			{"billing_unknown_count", COUNT, .Required},
		},
	},
	// Agent-to-agent messaging (`agent_message.send`) for one session (v2), emitted at session end
	// beside `agent session ended` (which sits near the backend's 128-key cap) only when a delivery
	// was refused: by the sender's per-session rate bucket (`agent_message_throttled_count`) or by
	// an idle receiver's per-sender wake budget (`agent_message_wake_refused_count`); a broadcast
	// counts each refused recipient. Counts only: never a target, a name, or a message body.
	{
		name = "agent messages",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"agent_message_throttled_count", COUNT, .Required},
			{"agent_message_wake_refused_count", COUNT, .Required},
		},
	},
	// Kernel `agent_message.wait` adoption for one session (v2), emitted at session end beside
	// `agent session ended` (which sits near the backend's 128-key cap) only when the session
	// waited: the waits by outcome (a message arrived, the timeout passed, the wait would have
	// closed a cycle, no family member matched the sender). Counts only: never a sender, a name, or
	// a body.
	{
		name = "agent message waits",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"agent_message_wait_message_count", COUNT, .Required},
			{"agent_message_wait_timeout_count", COUNT, .Required},
			{"agent_message_wait_cycle_count", COUNT, .Required},
			{"agent_message_wait_no_sender_count", COUNT, .Required},
		},
	},
	// Error enrichment (v2), emitted at session end beside `agent session ended` (which sits near
	// the backend's 128-key cap) only when a cell failed or awaited a failed `bash()` command:
	// results that got the source lines around their error locations, the locations attached, the
	// parsed locations left out (outside the workspace, unreadable, or past the cap), source reads
	// that ran out of time, and the failed commands seen. Counts only: never a path, a line, a
	// command, or output.
	{
		name = "agent error enrichment",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"error_enrichment_count", COUNT, .Required},
			{"error_location_count", COUNT, .Required},
			{"error_location_skipped_count", COUNT, .Required},
			{"error_enrichment_timeout_count", COUNT, .Required},
			{"error_failed_command_count", COUNT, .Required},
		},
	},
	// One descriptor-driven provider sign-in settled (v2): a models.json provider whose `auth`
	// block declares `oauth`, signed in through `login <provider>` (`surface` `cli`) or the TUI's
	// `/login` picker (`tui`). The flow the sign-in ran (`none` when it never started), how it
	// ended, and how long it took. Never a provider id, a URL, a client id, a code, or a token.
	{
		name = "agent provider oauth login",
		properties = {
			{"surface", Choice{"cli tui", "cli"}, .Required},
			{"flow", Choice{"browser device_code none", "none"}, .Required},
			{"outcome", Choice{"completed failed canceled", "failed"}, .Required},
			{"duration_ms", DURATION, .Required},
		},
	},
	// Responses transport adoption for one session (v2), emitted at session end beside `agent
	// session ended` (which sits at the backend's 128-key cap) only when a request chose a
	// Responses transport: WebSocket requests (continuation deltas vs full context), SSE fallbacks,
	// dropped continuations resent in full, the `auto` choice by reason, endpoint capability
	// probes, and WebSocket requests on providers without the mode. Counts only: never an endpoint
	// or a body.
	{
		name = "agent responses transport",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"responses_websocket_request_count", COUNT, .Required},
			{"responses_delta_request_count", COUNT, .Required},
			{"responses_full_context_request_count", COUNT, .Required},
			{"responses_sse_fallback_count", COUNT, .Required},
			{"responses_stale_continuation_retry_count", COUNT, .Required},
			{"responses_auto_websocket_count", COUNT, .Required},
			{"responses_auto_sse_one_shot_count", COUNT, .Required},
			{"responses_auto_sse_no_websocket_wire_count", COUNT, .Required},
			{"responses_auto_sse_unsupported_count", COUNT, .Required},
			{"responses_auto_sse_demoted_count", COUNT, .Required},
			{"responses_probe_count", COUNT, .Required},
			{"responses_probe_failed_count", COUNT, .Required},
			{"responses_websocket_without_wire_count", COUNT, .Required},
		},
	},
	// Provider request admission for one session's process (v2), emitted at session close beside
	// `agent session ended` (which sits at the 128-key cap) when any request waited for a permit or
	// a provider pushed back: requests that waited, their summed wait, throttled/overloaded
	// responses seen, the adaptive controller's multiplicative decreases, requests queued for a
	// slot under a configured `providerLimits` cap, waits for a pooled API key's cooldown, requests
	// sent again with another pooled key, and pooled keys the provider rejected. Counts only: never
	// a provider URL, model, key, or key index.
	{
		name = "agent provider admission",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"admission_waited_count", COUNT, .Required},
			{"admission_wait_ms", DURATION, .Required},
			{"provider_throttled_count", COUNT, .Required},
			{"admission_decrease_count", COUNT, .Required},
			{"provider_slot_queued_count", COUNT, .Required},
			{"provider_key_cooldown_wait_count", COUNT, .Required},
			{"provider_key_rotation_count", COUNT, .Required},
			{"provider_bad_key_count", COUNT, .Required},
		},
	},
	// Scraped web search engine limits for one session's process (v2), emitted at session close
	// beside `agent session ended` (which sits at the 128-key cap) when an engine call was skipped
	// (over its learned budget or cooling down after a block) or an engine answered with a block.
	// Counts only: never a query, engine response, or URL.
	{
		name = "agent web search engines",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"web_search_engine_skipped_count", COUNT, .Required},
			{"web_search_engine_blocked_count", COUNT, .Required},
		},
	},
	// Session-boot admission for one session's process (v2), emitted at session close beside
	// `agent session ended` (which sits at the 128-key cap) when a session boot (a subagent's
	// worker spawn or a kernel start) waited for the daemon-wide boot budget or finished under
	// CPU or memory pressure: boots that waited, their summed wait, and boots under pressure.
	// Counts only.
	{
		name = "agent session boot admission",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"boot_admission_waited_count", COUNT, .Required},
			{"boot_admission_wait_ms", DURATION, .Required},
			{"boot_pressure_count", COUNT, .Required},
		},
	},
	// Provider connection re-warm for one session's process (v2), emitted at session close beside
	// `agent session ended` (which sits at the 128-key cap) when a turn start re-opened an idle
	// provider connection: warm-ups sent, those that found the connection closed and reconnected
	// (a handshake the turn's first request no longer paid), and the summed time of those
	// reconnects. Counts only: never a provider URL or origin.
	{
		name = "agent connection rewarm",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"connection_rewarm_count", COUNT, .Required},
			{"connection_rewarm_reopened_count", COUNT, .Required},
			{"connection_rewarm_reopened_ms", DURATION, .Required},
		},
	},
	// The descriptor-driven Connect/protobuf transport for one session's process (v2), emitted at
	// session close beside `agent session ended` when a `connect-proto` model was used or its
	// descriptor was refused. It counts requests sent, streams an error trailer ended, reply frames
	// that arrived compressed and descriptors refused at a models load or a request, and requests
	// whose descriptor uses each feature group: a generated body value (a random id or the
	// request's timestamp); a dynamic header derived from the key, the clock or a random id; a
	// protobuf field type past the first set (fixed, sfixed, sint, float or double, a repeated
	// scalar, a map, a `oneof`); a body `default` or `template`, a clock format or the session
	// UUID; a signed header or its own `auth`; a message's images or content blocks; a response
	// error or stop reason path, text over several paths, or response headers or trailers; and a
	// GET, gRPC-Web or full-duplex call, or the JSON encoding. Counts only: never a service or
	// method name, a header, or anything a request or reply carried.
	{
		name = "agent connect transport",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"connect_request_count", COUNT, .Required},
			{"connect_trailer_error_count", COUNT, .Required},
			{"connect_gzip_frame_count", COUNT, .Required},
			{"connect_descriptor_error_count", COUNT, .Required},
			{"connect_generated_value_request_count", COUNT, .Required},
			{"connect_derived_header_request_count", COUNT, .Required},
			{"connect_field_type_request_count", COUNT, .Required},
			{"connect_body_value_request_count", COUNT, .Required},
			{"connect_signed_request_count", COUNT, .Required},
			{"connect_content_list_request_count", COUNT, .Required},
			{"connect_response_rule_request_count", COUNT, .Required},
			{"connect_protocol_request_count", COUNT, .Required},
		},
	},
	// Gemini explicit context caching (`cachedContents`) for one session's process (v2), emitted at
	// session close beside `agent session ended` when a Gemini request made, used or fell back from
	// an explicit cache entry: entries created, requests sent naming an entry, and requests that
	// went out uncached because a create failed or the API refused the entry they named. Counts
	// only: never a cache name, model, prompt or tool.
	{
		name = "agent gemini cache",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"gemini_cache_created_count", COUNT, .Required},
			{"gemini_cache_hit_count", COUNT, .Required},
			{"gemini_cache_fallback_count", COUNT, .Required},
		},
	},
	// The opt-in quota fallback for one session's process (v2), emitted at session close beside
	// `agent session ended` (which sits at the 128-key cap) when a provider's declared
	// `auth.fallback` was consulted: fallbacks chosen for a quota-exhausted request, and quota
	// failures no fallback could serve. Counts only: never a provider, model, or credential.
	{
		name = "agent quota fallback",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"quota_fallback_chosen_count", COUNT, .Required},
			{"quota_fallback_exhausted_count", COUNT, .Required},
		},
	},
	// Background endpoint discovery in the session's worker (v2), emitted at session end beside
	// `agent session ended` only when discovery probed or moved an endpoint: zero-cost probes sent,
	// probes that found the Responses route or its WebSocket mode, endpoints whose built-in models
	// moved from Chat Completions to the Responses wire, and moved endpoints demoted after the
	// route failed. Counts only: never a host or a URL.
	{
		name = "agent endpoint discovery",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"endpoint_probe_count", COUNT, .Required},
			{"endpoint_found_responses_count", COUNT, .Required},
			{"endpoint_found_websocket_count", COUNT, .Required},
			{"endpoint_upgrade_count", COUNT, .Required},
			{"endpoint_demotion_count", COUNT, .Required},
		},
	},
}
