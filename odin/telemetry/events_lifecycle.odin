package telemetry

// Moments of the product rather than of a session: launch, onboarding, installation,
// update, the daemon and the stores.
@(rodata)
lifecycle_events := []Event_Rule {
	// The onboarding journey's real stages only.
	{
		name = "onboarding stage",
		properties = {
			{"onboarding_id", Uuid{}, .Required},
			{"stage", Choice{ONBOARDING_STAGES, "unknown"}, .Required},
			{"outcome", Choice{ONBOARDING_OUTCOMES, "unknown"}, .Required},
			{"duration_ms", DURATION, .Optional},
			{"auth_category", Choice{AUTH_CATEGORIES, "none"}, .Optional},
			{"acquisition_method", Choice{ACQUISITION_METHODS, "unknown"}, .Optional},
			{"validation_scope", Choice{VALIDATION_SCOPES, "unchecked"}, .Optional},
			{"entry_reason", Choice{ONBOARDING_ENTRY_REASONS, "unknown"}, .Optional},
			{"timing_scope", Choice{TIMING_SCOPES, "system_work"}, .Optional},
		},
	},
	// The onboarding flow's terminal outcome.
	{
		name = "onboarding completed",
		properties = {
			{"duration_ms", DURATION, .Required},
			{"outcome", Choice{RUN_OUTCOMES, "error"}, .Required},
			{"auth_category", Choice{AUTH_CATEGORIES, "none"}, .Required},
			{"provider_category", Choice{PROVIDER_CATEGORIES, "unknown"}, .Optional},
			{"onboarding_id", Uuid{}, .Optional},
		},
	},
	// `agent startup stage` (v2): startup-phase timing per stage.
	{
		name = "agent startup stage",
		properties = {
			{"stage", Choice{STARTUP_STAGES, "unknown"}, .Required},
			{"outcome", Choice{STARTUP_OUTCOMES, "failed"}, .Required},
			{"duration_ms", DURATION, .Required},
			{"startup_kind", Choice{STARTUP_KINDS, "unknown"}, .Optional},
			{"timing_scope", Choice{TIMING_SCOPES, "system_work"}, .Optional},
		},
	},
	// `agent installation stage` (v2): installer/updater stage outcomes.
	{
		name = "agent installation stage",
		properties = {
			{"installation_attempt_id", Uuid{}, .Required},
			{"installation_action", Choice{INSTALLATION_ACTIONS, "update"}, .Required},
			{"installation_source", Choice{INSTALLATION_SOURCES, "cli"}, .Required},
			{"stage", Choice{INSTALLATION_STAGES, "unknown"}, .Required},
			{"outcome", Choice{INSTALLATION_OUTCOMES, "unknown"}, .Required},
			{"reason", Choice{INSTALLATION_REASONS, "unknown"}, .Optional},
			{"from_version", Version{}, .Optional},
			{"target_version", Version{}, .Optional},
			{"observed_version", Version{}, .Optional},
			{"duration_ms", DURATION, .Optional},
			{"exit_code", Whole{255, .Kept}, .Optional},
			{"error_id", Uuid{}, .Optional},
			{"ready_kind", Choice{READY_KINDS, "interactive"}, .Optional},
			{"session_restore_total", COUNT, .Optional},
			{"session_restore_failed", COUNT, .Optional},
		},
	},
	// `startup` (v1): process entry to ready interactive session environment.
	{
		name = "startup",
		properties = {
			{"duration_ms", DURATION, .Required},
			{"phase_timings", Timings_Map{}, .Required},
			{"execution_mode", Text{32}, .Required},
		},
	},
	// Supervision lifecycle, counts only. The runtime daemon's adoption counts ride its `count`
	// once a window: kind `webhooks_delivered` (authenticated webhook `POST`s) and kind
	// `subagent_slots_queued` (subagent turns that waited for a `subagentMaxConcurrent` run slot).
	{
		name = "daemon event",
		properties = {
			{"kind", Text{64}, .Required},
			{"exit_reason", Choice{"normal crash", "crash"}, .Optional},
			{"count", COUNT, .Optional},
			{"source", Text{32}, .Optional},
			{"boot", Choice{"plain update", "plain"}, .Optional},
			{"adopted_live", COUNT, .Optional},
			{"revived", COUNT, .Optional},
			{"skipped_idle", COUNT, .Optional},
			{"stopped", COUNT, .Optional},
			{"failed", COUNT, .Optional},
			// The `summary` kind: the frequent supervision events, counted
			// over a window of at most an hour.
			{"window_ms", DURATION, .Optional},
			{"worker_exited_normal_count", COUNT, .Optional},
			{"worker_exited_crash_count", COUNT, .Optional},
			{"worker_restarted_count", COUNT, .Optional},
			{"worker_overloaded_count", COUNT, .Optional},
			{"attach_count", COUNT, .Optional},
			{"reattach_count", COUNT, .Optional},
			{"detach_count", COUNT, .Optional},
			{"registration_refused_count", COUNT, .Optional},
			{"session_rebound_count", COUNT, .Optional},
			{"root_identity_persist_failed_count", COUNT, .Optional},
			{"saved_sessions_list_count", COUNT, .Optional},
			{"saved_sessions_usage_rows_max", COUNT, .Optional},
			// Which daemon emitted it: the old supervisor or the runtime daemon
			// (phase 7, opt-in), on its launch event (`catalog_refresh`).
			{"daemon_kind", Choice{"old runtime", "old"}, .Optional},
		},
	},
	// The settings allowlist guardrail.
	{
		name = "model refused",
		properties = {
			{
				"surface",
				Choice {
					"set_model cycle_model spawn create_session session_start",
					"session_start",
				},
				.Required,
			},
			{"provider_category", Choice{PROVIDER_CATEGORIES, "custom"}, .Optional},
			{"model_category", Choice{MODEL_CATEGORIES, "custom"}, .Optional},
		},
	},
	// `session archived` (v1): the daemon `kill` path.
	{
		name = "session archived",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"duration_ms", DURATION, .Required},
		},
	},
	// A distribution build's one-time history import (v2), emitted by the daemon once the import
	// that copies the official build's chats into the build's own agent dir settles (its automatic
	// run after boot, or `import-sessions`). Counts and a size bucket only: never a path, a session
	// id, or a file name.
	{
		name = "agent sessions imported",
		properties = {
			{"trigger", Choice{"automatic command", "automatic"}, .Required},
			{"outcome", Choice{"completed failed", "failed"}, .Required},
			{"sessions_imported_count", COUNT, .Required},
			{"sessions_kept_count", COUNT, .Required},
			{"files_imported_count", COUNT, .Required},
			{"config_entries_added_count", COUNT, .Required},
			{"bytes_bucket", Choice{"lt_1mb lt_100mb lt_1gb lt_10gb ge_10gb", "lt_1mb"}, .Required},
			{"duration_ms", DURATION, .Required},
		},
	},
	// The daemon's background import of the agent dir's JSONL session files into the SQLite store
	// (v2), emitted once a pass that ran settles: files imported, files the database already held,
	// files that failed (skipped whole, retried on the next boot), the size of what was imported,
	// and how long it took. Counts and a size bucket only: never a path, a session id, or a file
	// name.
	{
		name = "agent transcripts imported",
		properties = {
			{"imported_count", COUNT, .Required},
			{"already_stored_count", COUNT, .Required},
			{"failed_count", COUNT, .Required},
			{"bytes_bucket", Choice{BYTES_BUCKETS, "lt_1mb"}, .Required},
			{"duration_ms", DURATION, .Required},
		},
	},
	// `prime-agent export-jsonl` ran (v2): whether it exported one session or all of them, the
	// files written, those already there with the same bytes, and the transcripts that failed.
	// Counts only: never a path, a session id, or content.
	{
		name = "agent sessions exported",
		properties = {
			{"scope", Choice{"session all", "all"}, .Required},
			{"written_count", COUNT, .Required},
			{"unchanged_count", COUNT, .Required},
			{"failed_count", COUNT, .Required},
		},
	},
	{
		name = "update completed",
		properties = {
			{"outcome", Choice{"complete skipped aborted failed", "failed"}, .Required},
			{"sessions_total", COUNT, .Required},
			{"sessions_restored", COUNT, .Required},
			{"sessions_failed", COUNT, .Required},
		},
	},
	{
		name = "update_download_started",
		properties = {
			{"phase", Text{64}, .Required},
			{"duration_ms", DURATION, .Required},
			{"sessions_total", COUNT, .Optional},
			{"sessions_restored", COUNT, .Optional},
			{"sessions_failed", COUNT, .Optional},
		},
	},
	{
		name = "update_staged",
		properties = {
			{"phase", Text{64}, .Required},
			{"duration_ms", DURATION, .Required},
		},
	},
	{
		name = "update_prepare_started",
		properties = {
			{"phase", Text{64}, .Required},
			{"duration_ms", DURATION, .Required},
		},
	},
	{
		name = "update_prepared",
		properties = {
			{"phase", Text{64}, .Required},
			{"duration_ms", DURATION, .Required},
		},
	},
	{
		name = "update_stopping",
		properties = {
			{"phase", Text{64}, .Required},
			{"duration_ms", DURATION, .Required},
		},
	},
	{
		name = "update_restarting",
		properties = {
			{"phase", Text{64}, .Required},
			{"duration_ms", DURATION, .Required},
		},
	},
	{
		name = "update_restoring",
		properties = {
			{"phase", Text{64}, .Required},
			{"duration_ms", DURATION, .Required},
		},
	},
	{
		name = "update_complete",
		properties = {
			{"phase", Text{64}, .Required},
			{"duration_ms", DURATION, .Required},
			{"sessions_total", COUNT, .Optional},
			{"sessions_restored", COUNT, .Optional},
			{"sessions_failed", COUNT, .Optional},
		},
	},
	{
		name = "update_rollback",
		properties = {
			{"phase", Text{64}, .Required},
			{"duration_ms", DURATION, .Required},
			{"sessions_total", COUNT, .Optional},
			{"sessions_restored", COUNT, .Optional},
			{"sessions_failed", COUNT, .Optional},
		},
	},
	{
		name = "update_homebrew_refusal",
		properties = {
			{"kind", Choice{"formula cask", "formula"}, .Required},
		},
	},
	{
		name = "update_aborted",
		properties = {
			{"phase", Text{64}, .Required},
			{"duration_ms", DURATION, .Required},
		},
	},
	{
		name = "update_failed",
		properties = {
			{"phase", Text{64}, .Required},
			{"duration_ms", DURATION, .Required},
		},
	},
}
