package telemetry

// The kernel capabilities' adoption events, which a session's capability counter emits as they
// stand: each event's properties in their order, and the events in the order of these lists.
// These are emitted before `agent session ended`.
@(rodata)
capability_events_before_session_end := []Event_Rule {
	// The kernel `todo.*` and `ask(...)` adoption counters for one session (v2), emitted at session
	// close beside `agent session ended` (which sits at the 128-key cap) when the session used
	// either or ran a turn of 4 or more cells where the todo reminder watches (a root session a
	// user can see): `multi_cell_turn_count` counts those turns, the adoption's denominator.
	// `todo_reminder_count` counts the `[todo-reminder]` rows the model was sent, and
	// `todo_set_after_reminder_count` the reminders the model answered with a list change.
	// `todo_turn_end_reminder_count` counts the turn-end reminders that continued a run with open
	// items, `todo_turn_end_continue_count` those the model answered with another cell, and the
	// `_headless_count` pair the same two in a run no user watches (a print, json or RPC run, a
	// subagent), each also in the total; `todo_item_dropped_count` counts the items marked
	// `dropped`. `question_item_count` counts the
	// questions asked (a form's every question), `question_interrupted_count` the forms the user
	// left for a message of their own, `question_note_count` the notes they wrote on options, and
	// `question_note_image_count` those notes that carry images;
	// `question_timed_out_note_image_count` counts the note images a timed-out form kept (its
	// draft named them by handle), and `question_note_image_described_count` the note images
	// described as text for a session whose model takes no images.
	// Counts only: never item text, a
	// question, a choice, or an answer.
	{
		name = "agent todos and questions",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"todo_list_set_count", COUNT, .Required},
			{"todo_item_done_count", COUNT, .Required},
			{"todo_reminder_count", COUNT, .Required},
			{"todo_set_after_reminder_count", COUNT, .Required},
			{"multi_cell_turn_count", COUNT, .Required},
			{"todo_item_dropped_count", COUNT, .Required},
			{"todo_turn_end_reminder_count", COUNT, .Required},
			{"todo_turn_end_continue_count", COUNT, .Required},
			{"todo_turn_end_reminder_headless_count", COUNT, .Required},
			{"todo_turn_end_continue_headless_count", COUNT, .Required},
			{"question_asked_count", COUNT, .Required},
			{"question_answered_count", COUNT, .Required},
			{"question_declined_count", COUNT, .Required},
			{"question_timed_out_count", COUNT, .Required},
			{"question_no_user_count", COUNT, .Required},
			{"question_cancelled_count", COUNT, .Required},
			{"question_interrupted_count", COUNT, .Required},
			{"question_item_count", COUNT, .Required},
			{"question_note_count", COUNT, .Required},
			{"question_note_image_count", COUNT, .Required},
			{"question_timed_out_note_image_count", COUNT, .Required},
			{"question_note_image_described_count", COUNT, .Required},
		},
	},
}

// Emitted after `agent session ended`.
@(rodata)
capability_events_after_session_end := []Event_Rule {
	// `/better` adoption for one session (v2), emitted at session end beside `agent session ended`
	// (which sits near the backend's 128-key cap) only when a rewrite ran: runs and how each ended
	// (completed, cancelled, failed), and what the user did with an inserted rewrite (sent as is,
	// edited, discarded), the kernel's brief-mode runs and how many needed no fix, the refine
	// passes verification ran, and the acceptance-check rounds run at turn end with their passed
	// and failed checks. Counts only: never a prompt, a rewrite, or a path.
	{
		name = "agent better prompt",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"better_run_count", COUNT, .Required},
			{"better_completed_count", COUNT, .Required},
			{"better_cancelled_count", COUNT, .Required},
			{"better_failed_count", COUNT, .Required},
			{"better_sent_as_is_count", COUNT, .Required},
			{"better_edited_count", COUNT, .Required},
			{"better_discarded_count", COUNT, .Required},
			{"better_brief_run_count", COUNT, .Required},
			{"better_brief_unchanged_count", COUNT, .Required},
			{"better_verification_pass_count", COUNT, .Required},
			{"better_check_round_count", COUNT, .Required},
			{"better_check_passed_count", COUNT, .Required},
			{"better_check_failed_count", COUNT, .Required},
		},
	},
	// Kernel `web.read` adoption for one session (v2), emitted at session end beside `agent session
	// ended` (which sits near the backend's 128-key cap) only when the session read a URL: reads,
	// failures, reads by kind (a site route such as arXiv/GitHub/Stack Exchange, a PDF, a generic
	// page, a page shaped by `format:`/`transform:`), truncated reads, and the slowest read. Counts
	// only: never a URL, a title, or content.
	{
		name = "agent web reads",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"web_read_count", COUNT, .Required},
			{"web_read_failed_count", COUNT, .Required},
			{"web_read_site_count", COUNT, .Required},
			{"web_read_pdf_count", COUNT, .Required},
			{"web_read_page_count", COUNT, .Required},
			{"web_read_transformed_count", COUNT, .Required},
			{"web_read_truncated_count", COUNT, .Required},
			{"web_read_max_ms", DURATION, .Required},
		},
	},
	// Kernel `web.crawl` adoption for one session, emitted at session end beside `agent web reads`
	// only when the session crawled a site: crawls, crawls that failed outright, plain, rendered (a
	// local browser) and smart (HTTP first, the browser when a page needs it) crawls, pages
	// returned, crawls whose identity the user's `web.crawl` settings changed (robots.txt, user
	// agent, headers, cookies, proxies, stealth), crawls that wrote a WARC archive, crawls with a
	// `format:`/`transform:` and with `extract:`, rendered crawls and captures that started with
	// cookies the session's jar held for the site, crawls with `automate:` and the model calls it
	// made, the slowest crawl, `web-read save:` png / pdf captures (png ones with a `marks:`
	// overlay) and their failures, `web-read select:` calls and their failures, and `web-automate`
	// runs (failed, refused because `web.crawl.ai` is off, the steps they ran and the model calls
	// they made). Counts only: never a URL, a pattern, a selector, a title, a setting's value, or
	// content.
	{
		name = "agent web crawls",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"web_crawl_count", COUNT, .Required},
			{"web_crawl_failed_count", COUNT, .Required},
			{"web_crawl_plain_count", COUNT, .Required},
			{"web_crawl_rendered_count", COUNT, .Required},
			{"web_crawl_smart_count", COUNT, .Required},
			{"web_crawl_page_count", COUNT, .Required},
			{"web_crawl_identity_count", COUNT, .Required},
			{"web_crawl_warc_count", COUNT, .Required},
			{"web_crawl_transformed_count", COUNT, .Required},
			{"web_crawl_extract_count", COUNT, .Required},
			{"web_crawl_session_cookie_count", COUNT, .Required},
			{"web_crawl_automate_count", COUNT, .Required},
			{"web_crawl_automate_model_call_count", COUNT, .Required},
			{"web_crawl_max_ms", DURATION, .Required},
			{"web_screenshot_count", COUNT, .Required},
			{"web_pdf_count", COUNT, .Required},
			{"web_screenshot_marked_count", COUNT, .Required},
			{"web_capture_failed_count", COUNT, .Required},
			{"web_capture_session_cookie_count", COUNT, .Required},
			{"web_extract_count", COUNT, .Required},
			{"web_extract_failed_count", COUNT, .Required},
			{"web_automate_count", COUNT, .Required},
			{"web_automate_failed_count", COUNT, .Required},
			{"web_automate_refused_count", COUNT, .Required},
			{"web_automate_step_count", COUNT, .Required},
			{"web_automate_model_call_count", COUNT, .Required},
		},
	},
	// Kernel native file search (`fs.grep`/`fs.glob`/`fs.find`) adoption for one session (v2),
	// emitted at session end beside `agent session ended` (which sits near the backend's 128-key
	// cap) only when the session searched: calls by operation, failures, capped calls, results
	// returned, the slowest call, and the calls the daemon's directory-listing cache answered or
	// had to walk for. Counts only: never a pattern, a path, or a match.
	{
		name = "agent fs search",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"fs_grep_count", COUNT, .Required},
			{"fs_glob_count", COUNT, .Required},
			{"fs_find_count", COUNT, .Required},
			{"fs_search_failed_count", COUNT, .Required},
			{"fs_search_truncated_count", COUNT, .Required},
			{"fs_search_result_count", COUNT, .Required},
			{"fs_search_max_ms", DURATION, .Required},
			{"fs_listing_cache_hit_count", COUNT, .Optional},
			{"fs_listing_cache_miss_count", COUNT, .Optional},
		},
	},
	// Kernel anchored (hashline) file reads and edits (`fs.read`/`fs.edit`) adoption for one
	// session (v2), emitted at session end beside `agent session ended` (which sits near the
	// backend's 128-key cap) only when the session used them: reads and lines shown, failed reads,
	// patches applied and the edits in them, patches rejected for stale anchors and the stale
	// anchors, failed edits, and whole-file writes (`fs.write`: all, those that created the file,
	// and failed ones), and outline reads (`fs-read outline: #t`) with the definitions they listed.
	// Counts only: never a path, an anchor, or file content.
	{
		name = "agent fs edit",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"fs_read_count", COUNT, .Required},
			{"fs_read_line_count", COUNT, .Required},
			{"fs_read_failed_count", COUNT, .Required},
			{"fs_edit_count", COUNT, .Required},
			{"fs_edit_op_count", COUNT, .Required},
			{"fs_edit_rejected_count", COUNT, .Required},
			{"fs_edit_stale_anchor_count", COUNT, .Required},
			{"fs_edit_failed_count", COUNT, .Required},
			{"fs_write_count", COUNT, .Optional},
			{"fs_write_created_count", COUNT, .Optional},
			{"fs_write_failed_count", COUNT, .Optional},
			{"fs_outline_count", COUNT, .Optional},
			{"fs_outline_definition_count", COUNT, .Optional},
		},
	},
	// Diff-only re-reads for one session (v2), emitted at session end beside `agent session ended`
	// only when the session re-read a file it had seen: whole-file re-reads shown as one
	// "unchanged" line, as a diff against the seen version, or whole (the seen version left the
	// context, or the diff was no smaller). Counts only: never a path or file content.
	{
		name = "agent fs rereads",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"fs_reread_unchanged_count", COUNT, .Required},
			{"fs_reread_diff_count", COUNT, .Required},
			{"fs_reread_full_count", COUNT, .Required},
		},
	},
	// Kernel session-owned scheduled jobs (`schedule.add/list/cancel`) adoption for one session
	// (v2), emitted at session end beside `agent session ended` (which sits at the backend's
	// 128-key cap) only when the session used them: jobs added by kind, listings, cancels, and
	// refused calls. Counts only: never a prompt, a schedule, or a job id.
	{
		name = "agent repl schedule",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"schedule_once_added_count", COUNT, .Required},
			{"schedule_recurring_added_count", COUNT, .Required},
			{"schedule_list_count", COUNT, .Required},
			{"schedule_cancelled_count", COUNT, .Required},
			{"schedule_rejected_count", COUNT, .Required},
		},
	},
	// Kernel workspace checkpoints (`checkpoint.create/list/restore`) adoption for one session
	// (v2), emitted at session end beside `agent session ended` (which sits at the backend's
	// 128-key cap) only when the session used them: checkpoints taken, listings, and restores by
	// outcome (restored, declined or unanswered, refused because the user turned the setting off)
	// plus failed calls. Counts only: never a label, an id, or a path.
	{
		name = "agent repl checkpoint",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"checkpoint_created_count", COUNT, .Required},
			{"checkpoint_list_count", COUNT, .Required},
			{"checkpoint_restored_count", COUNT, .Required},
			{"checkpoint_restore_declined_count", COUNT, .Required},
			{"checkpoint_restore_disabled_count", COUNT, .Required},
			{"checkpoint_failed_count", COUNT, .Required},
		},
	},
	// Spend adoption for one session (v2), emitted at session end beside `agent session ended`
	// (which sits near the backend's 128-key cap) only when the session read its usage (kernel
	// `usage.get()`) or met a `costLimits` cap: the warnings at 80% of a cap and the model requests
	// a cap refused. Counts only: never a cost, a cap, a token number, a provider, or a quota.
	{
		name = "agent usage reads",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"usage_read_count", COUNT, .Required},
			{"cost_limit_warning_count", COUNT, .Required},
			{"cost_limit_stop_count", COUNT, .Required},
		},
	},
	// Kernel `worktree` adoption for one session (v2), emitted at session end beside `agent session
	// ended` (which sits near the backend's 128-key cap) only when the session used a worktree:
	// created, diffed, merged into the checkout, committed to a branch, merges that found
	// conflicts, removed, and failed operations. Counts only: never a name, a path, or a diff.
	{
		name = "agent worktrees",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"worktree_created_count", COUNT, .Required},
			{"worktree_diff_count", COUNT, .Required},
			{"worktree_merged_count", COUNT, .Required},
			{"worktree_branched_count", COUNT, .Required},
			{"worktree_conflict_count", COUNT, .Required},
			{"worktree_removed_count", COUNT, .Required},
			{"worktree_failed_count", COUNT, .Required},
		},
	},
	// Paged-out output for one session (v2), emitted at session end beside `agent session ended`
	// (which sits near the backend's 128-key cap) only when the session spilled or read paged-out
	// output: spills (cut cell output and thinned results written to the session's spill store),
	// their size as a bucket, spills the store could not keep, evictions, and the kernel `ctx.*`
	// reads. Counts and a size bucket only: never a handle, a pattern, or any output text.
	{
		name = "agent context paging",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"spill_count", COUNT, .Required},
			{
				"spill_bytes_bucket",
				Choice {
					"none lt_1mb lt_16mb lt_64mb lt_256mb ge_256mb",
					"none",
				},
				.Required,
			},
			{"spill_not_stored_count", COUNT, .Required},
			{"spill_evicted_count", COUNT, .Required},
			{"ctx_page_count", COUNT, .Required},
			{"ctx_grep_count", COUNT, .Required},
			{"ctx_tail_count", COUNT, .Required},
			{"ctx_info_count", COUNT, .Required},
		},
	},
	// Kernel `rlm.abort` (stop a child's current turn, keep the child) adoption for one session
	// (v2), emitted at session end beside `agent session ended` (which sits at the backend's
	// 128-key cap) only when the session aborted a child: aborts that stopped a turn, aborts of an
	// idle child, and failed calls. Counts only: never a child id or name.
	{
		name = "agent rlm child abort",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"rlm_abort_aborted_count", COUNT, .Required},
			{"rlm_abort_idle_count", COUNT, .Required},
			{"rlm_abort_failed_count", COUNT, .Required},
		},
	},
	// The adaptive delegation depth bound for one session (v2), emitted at session end beside
	// `agent session ended` (which sits near the backend's 128-key cap) only when the bound moved
	// or a brief followed it: raises after children came back checked and passing, drops after
	// failed or timed-out children, and brief-mode `better` runs scaled to the remaining bound.
	// Counts only: never a child id, a name, or a brief.
	{
		name = "agent rlm delegation depth",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"rlm_depth_raised_count", COUNT, .Required},
			{"rlm_depth_lowered_count", COUNT, .Required},
			{"rlm_depth_scaled_brief_count", COUNT, .Required},
		},
	},
	// Kernel `rlm.reload()` and `settings.get()` adoption for one session (v2), emitted at session
	// end beside `agent session ended` (which sits near the backend's 128-key cap) only when the
	// session reloaded or read its settings: reloads, the skills they added, and settings reads.
	// Counts only: never a skill name, a path, or a setting value.
	{
		name = "agent repl reload",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"repl_reload_count", COUNT, .Required},
			{"repl_reload_skills_added_count", COUNT, .Required},
			{"repl_settings_get_count", COUNT, .Required},
		},
	},
	// Kernel `mcp.login` and past-session recall (`rlm.session.search`, `rlm.session.messages(
	// session=...)`) adoption for one session (v2), emitted at session end beside `agent session
	// ended` (which sits at the backend's 128-key cap) only when the session used them: logins by
	// outcome (logged in, failed, no interactive login in the run), searches, the hits they
	// returned, saved-transcript reads, and failed recall calls. Counts only: never a server, a
	// query, a session, or a snippet.
	{
		name = "agent kernel login and recall",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"kernel_mcp_login_count", COUNT, .Required},
			{"kernel_mcp_login_failed_count", COUNT, .Required},
			{"kernel_mcp_login_unavailable_count", COUNT, .Required},
			{"session_search_count", COUNT, .Required},
			{"session_search_hit_count", COUNT, .Required},
			{"session_search_read_count", COUNT, .Required},
			{"session_search_failed_count", COUNT, .Required},
		},
	},
	// Kernel MCP tool calls for one session (v2), emitted at session end beside `agent session
	// ended` only when the session called an MCP tool or its prompt named a server's functions:
	// calls made through a server's namespace function (`server/tool`) and through `mcp-call`, and
	// how many servers the system prompt listed with their functions (`mcpPromptDocs`), the
	// kernel's requests for the Cua Driver server (`cua`, the computer-use entry `/mcp` connects in
	// one step), the calls whose result the server's `resultTransforms` reshaped, the updates of
	// subscribed resources queued for the model, and the stdio servers the session joined because
	// another session in the daemon already ran them. Counts only: never a server name, a tool, a
	// resource, or arguments.
	{
		name = "agent mcp calls",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"mcp_namespace_call_count", COUNT, .Required},
			{"mcp_call_count", COUNT, .Required},
			{"mcp_prompt_listed_server_count", COUNT, .Required},
			{"mcp_cua_driver_use_count", COUNT, .Required},
			{"mcp_result_transformed_count", COUNT, .Required},
			{"mcp_resource_update_count", COUNT, .Required},
			{"mcp_shared_join_count", COUNT, .Required},
		},
	},
	// Kernel user pings (`agent-send to: 'user`) and `model.set_effort(...)` adoption for one
	// session (v2), emitted at session end beside `agent session ended` (which sits near the
	// backend's 128-key cap) only when the session pinged or switched effort: pings, pings nobody
	// was attached to see, and effort switches applied and refused. Counts only: never a message or
	// a level.
	{
		name = "agent repl notify",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"notify_count", COUNT, .Required},
			{"notify_undelivered_count", COUNT, .Required},
			{"effort_set_count", COUNT, .Required},
			{"effort_refused_count", COUNT, .Required},
		},
	},
	// Kernel `rlm.decide(...)` adoption for one session (v2), emitted at session end beside `agent
	// session ended` only when the session asked for a decision: decisions made, decisions refused
	// at the per-cell bound, and failed decision calls. Counts only: never a question, an option,
	// or a choice.
	{
		name = "agent repl decide",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"decide_count", COUNT, .Required},
			{"decide_limited_count", COUNT, .Required},
			{"decide_failed_count", COUNT, .Required},
		},
	},
	// Python cells that continued in the background (v2), emitted at session end beside `agent
	// session ended` (which sits near the backend's 128-key cap) only when a cell was armed with a
	// yield window or outlived one: cells backgrounded, how they ended (value, exception,
	// interrupted), and where each armed window came from (learned from the project's recent cells,
	// the model's `timeout`, the user's `pythonCellTimeoutMs`, or the cold 60 s default). Counts
	// only: never code, output, a value, a cell id, or a duration.
	{
		name = "agent repl background cells",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"cell_backgrounded_count", COUNT, .Required},
			{"cell_background_ok_count", COUNT, .Required},
			{"cell_background_error_count", COUNT, .Required},
			{"cell_background_interrupted_count", COUNT, .Required},
			{"cell_window_learned_count", COUNT, .Required},
			{"cell_window_timeout_count", COUNT, .Required},
			{"cell_window_setting_count", COUNT, .Required},
			{"cell_window_default_count", COUNT, .Required},
		},
	},
	// Surprise-weighted previews (v2), emitted at session end beside `agent session ended` (which
	// sits near the backend's 128-key cap) only when the session built one: previews of spilled
	// cell output and thinned tool results, the lines they kept, dropped, folded as repeats, and
	// folded as learned noise, the noise patterns the session learned, and the `output-*` reads
	// that followed (fewer means the previews chose well). Counts only: never a line, a pattern, or
	// output.
	{
		name = "agent previews",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"preview_count", COUNT, .Required},
			{"preview_kept_line_count", COUNT, .Required},
			{"preview_dropped_line_count", COUNT, .Required},
			{"preview_repeat_collapsed_count", COUNT, .Required},
			{"preview_noise_line_count", COUNT, .Required},
			{"preview_noise_pattern_learned_count", COUNT, .Required},
			{"preview_followup_read_count", COUNT, .Required},
		},
	},
	// Kernel `fs.symbol` adoption (v2), emitted at session end beside `agent session ended` (which
	// sits near the backend's 128-key cap) only when the session asked a query: queries answered
	// from the project's symbol index, those answered before its first full pass (partial), and the
	// definitions and references returned. Counts only: never a name or a path.
	{
		name = "agent symbol index",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"symbol_query_count", COUNT, .Required},
			{"symbol_query_partial_count", COUNT, .Required},
			{"symbol_definition_count", COUNT, .Required},
			{"symbol_reference_count", COUNT, .Required},
		},
	},
	// Kernel `fs.read` neighbour prefetch (v2), emitted at session end beside `agent session ended`
	// (which sits near the backend's 128-key cap) only when a read prefetched: reads that paged
	// their likely next reads (test file, imports, callers) out to the spill store, the handles
	// issued, those the model went on to use (an `output-*` read or an `fs-read` of the file) and
	// those left unused, and reads the learned share left without handles. Counts only: never a
	// path.
	{
		name = "agent prefetch",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"prefetch_read_count", COUNT, .Required},
			{"prefetch_issued_count", COUNT, .Required},
			{"prefetch_used_count", COUNT, .Required},
			{"prefetch_unused_count", COUNT, .Required},
			{"prefetch_skipped_count", COUNT, .Required},
		},
	},
	// The kernel's read-only command cache (v2), emitted at session end beside `agent session
	// ended` (which sits near the backend's 128-key cap) only when a lookup ran: allowlisted
	// read-only `bash()` commands (`git status`/`log`/`diff`, `ls`, `rg`/`grep`, `cat`) answered
	// from the cache or run, and `fs.read` calls answered from the cache or read. Counts only:
	// never a command, a path, or output.
	{
		name = "agent readonly cache",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"readonly_cache_hit_count", COUNT, .Required},
			{"readonly_cache_miss_count", COUNT, .Required},
			{"readonly_cache_fs_read_hit_count", COUNT, .Required},
			{"readonly_cache_fs_read_miss_count", COUNT, .Required},
		},
	},
	// Kernel `rlm.hypotheses(...)` adoption for one session (v2), emitted at session end beside
	// `agent session ended` (which sits near the backend's 128-key cap) only when a run finished:
	// runs, the approaches they tried (one worktree and child each), the approaches that passed the
	// acceptance check, and the runs no approach won. Counts only: never a task, an approach, a
	// check, or a diff.
	{
		name = "agent repl hypotheses",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"hypotheses_run_count", COUNT, .Required},
			{"hypotheses_approach_count", COUNT, .Required},
			{"hypotheses_passed_count", COUNT, .Required},
			{"hypotheses_no_winner_count", COUNT, .Required},
		},
	},
	// Edit-then-check (v2), emitted at session end beside `agent session ended` (which sits near
	// the backend's 128-key cap) only when an edit was checked: checks run after an edit (`fs.edit`
	// or the `edit` skill), those that found diagnostics, those that outlived the edit's wait
	// (their diagnostics arrive as a notice), those dropped because their learned cost exceeds
	// their benefit, and those that could not run. Counts only: never a path, a command, or output.
	{
		name = "agent edit checks",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"edit_check_run_count", COUNT, .Required},
			{"edit_check_found_count", COUNT, .Required},
			{"edit_check_late_count", COUNT, .Required},
			{"edit_check_skipped_count", COUNT, .Required},
			{"edit_check_failed_count", COUNT, .Required},
		},
	},
	// Typed test-run summaries (v2), emitted at session end beside `agent session ended` (which
	// sits near the backend's 128-key cap) only when the kernel summarized an awaited test run
	// (cargo test, pytest, unittest, go test, jest, vitest): runs summarized, runs with failures,
	// the failed tests they counted, the failures that got their own output handle, and runs whose
	// whole output got a handle. Counts only: never a test name, a path, a command, or output.
	{
		name = "agent test summaries",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"test_summary_count", COUNT, .Required},
			{"test_summary_failing_count", COUNT, .Required},
			{"test_summary_failed_test_count", COUNT, .Required},
			{"test_summary_failure_handle_count", COUNT, .Required},
			{"test_summary_stored_count", COUNT, .Required},
		},
	},
	// Condensed command outputs (v2), emitted at session end beside `agent session ended` (which
	// sits near the backend's 128-key cap) only when the kernel condensed a waited command's long
	// output (`git status`/`log`/`diff --stat`/`push`/`pull`, an `npm`/`pnpm`/`yarn` install, a
	// `cargo build`/`check`/`clippy`) after keeping the whole output in the spill store. Counts
	// only: never a command, a path, or output.
	{
		name = "agent condensed outputs",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"condensed_output_count", COUNT, .Required},
		},
	},
	// Kernel `rz-*` (the installed Rizin reverse-engineering program, driven over a pipe) adoption
	// for one session (v2), emitted at session end beside `agent session ended` (which sits near
	// the backend's 128-key cap) only when the session used it: sessions opened without and with
	// the debugger, text and JSON commands answered, commands interrupted by a time limit or a
	// stopped cell, rizins that died, and opens refused because rizin is not installed. Counts
	// only: never a target, a path, a command, or output.
	{
		name = "agent repl rizin",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"rizin_open_count", COUNT, .Required},
			{"rizin_debug_open_count", COUNT, .Required},
			{"rizin_command_count", COUNT, .Required},
			{"rizin_json_command_count", COUNT, .Required},
			{"rizin_interrupted_count", COUNT, .Required},
			{"rizin_died_count", COUNT, .Required},
			{"rizin_not_installed_count", COUNT, .Required},
		},
	},
	// The built-in shell (v2), emitted at session end beside `agent session ended` (which sits
	// near the backend's 128-key cap) only when a `bash()` command ran on it: commands run, the
	// utilities they ran inside the process, the programs they started as processes, the utilities
	// that handed their command to the program of the same name (an option the built-in does not
	// implement), and the ones that could do neither because the machine has no such program.
	// Counts only: never a command, a path, or output.
	{
		name = "agent builtin shell",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"builtin_shell_command_count", COUNT, .Required},
			{"builtin_shell_in_process_count", COUNT, .Required},
			{"builtin_shell_spawned_count", COUNT, .Required},
			{"builtin_shell_handed_over_count", COUNT, .Required},
			{"builtin_shell_unavailable_count", COUNT, .Required},
		},
	},
	// Kernel calls refused before the function ran (v2), emitted at session end beside `agent
	// session ended` (which sits near the backend's 128-key cap) only when a call was refused:
	// calls that named an option the function does not declare, gave an option twice, gave an
	// option no value, passed too few or too many arguments, or passed an MCP tool an argument its
	// schema does not declare. Counts only: never a function, an option's or argument's name, or a
	// value.
	{
		name = "agent kernel call refusals",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"call_refused_unknown_option_count", COUNT, .Required},
			{"call_refused_repeated_option_count", COUNT, .Required},
			{"call_refused_option_without_value_count", COUNT, .Required},
			{"call_refused_arity_count", COUNT, .Required},
			{"call_refused_tool_argument_count", COUNT, .Required},
		},
	},
	// `rlm.collect` rows that reported a child waiting on the collecting session (v2), emitted at
	// session end beside `agent session ended` (which sits near the backend's 128-key cap) only
	// when a collect returned such a row: the child was parked in an `agent_message.wait` for its
	// parent's message, so the collect did not wait for it. Counts only: never a child id or name.
	{
		name = "agent rlm collect waits",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"rlm_collect_waiting_on_you_count", COUNT, .Required},
		},
	},
	// `job-wait until:` (formerly `wait-until`) waits inside the turn (v2), emitted at session end
	// beside `agent session ended` (which sits near the backend's 128-key cap) only when a cell
	// waited: waits started, and how many ended with their condition met or at their timeout (the
	// rest were stopped with their cell). Counts only: never a condition, a command, a label, a
	// value, or a duration.
	{
		name = "agent kernel waits",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"wait_until_count", COUNT, .Required},
			{"wait_until_met_count", COUNT, .Required},
			{"wait_until_timed_out_count", COUNT, .Required},
		},
	},
	// How the kernel's `(fs-edit path (list (cons 'old old-str) (cons 'new new-str)))` found the
	// text it replaced (v2), emitted at session end beside `agent session ended` (which sits near
	// the backend's 128-key cap) only when an edit matched or missed: edits applied by each step of
	// its normalization ladder (exact, trailing whitespace ignored, indentation ignored, Unicode
	// punctuation folded, literal escapes unescaped), and edits refused for an `old-str` carrying
	// `fs-read` anchor prefixes, failed as ambiguous (the first step to find it found it more than
	// once), failed as not found, or failed as not found while `new-str` is in the file once (the
	// edit looks already applied); and, since the CRLF/LF line-ending step and the edit-safety
	// checks, edits matched with line endings read alike, `fs-edit`s warned for changing lines the
	// session had not read in the file's current state, and `fs-edit`/`fs-write` calls on a
	// generated file refused or forced with `force: #t`. Counts only: never a path, a string, or
	// file content.
	{
		name = "agent edit matches",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"edit_exact_count", COUNT, .Required},
			{"edit_trailing_whitespace_count", COUNT, .Required},
			{"edit_indentation_count", COUNT, .Required},
			{"edit_unicode_punctuation_count", COUNT, .Required},
			{"edit_unescaped_count", COUNT, .Required},
			{"edit_anchor_prefix_refused_count", COUNT, .Required},
			{"edit_ambiguous_count", COUNT, .Required},
			{"edit_not_found_count", COUNT, .Required},
			{"edit_already_applied_count", COUNT, .Required},
			{"edit_line_ending_count", COUNT, .Optional},
			{"edit_unread_lines_warned_count", COUNT, .Optional},
			{"edit_generated_refused_count", COUNT, .Optional},
			{"edit_forced_count", COUNT, .Optional},
		},
	},
	// The `[bash-quiet]` notices (v2), emitted at session end beside `agent session ended` (which
	// sits near the backend's 128-key cap) only when the kernel reported background commands that
	// had all written nothing for a quiet period: notices that woke the idle session, notices
	// dropped because a turn was running, the commands the notices named, and the notices by
	// back-off step (the first, second and third quiet period of one silence). Counts only: never a
	// command, a path, output, or a duration.
	{
		name = "agent bash quiet",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"bash_quiet_delivered_count", COUNT, .Required},
			{"bash_quiet_dropped_busy_count", COUNT, .Required},
			{"bash_quiet_job_count", COUNT, .Required},
			{"bash_quiet_step_1_count", COUNT, .Required},
			{"bash_quiet_step_2_count", COUNT, .Required},
			{"bash_quiet_step_3_count", COUNT, .Required},
		},
	},
	// Elevated commands (v2), emitted at session end beside `agent session ended` (which sits near
	// the backend's 128-key cap) only when the model asked for a `bash()` command with
	// administrator or root rights (`'elevated #t`): commands asked for, by how their consent step
	// ended (the user approved or no consent was needed, the user declined, or no consent prompt
	// could be shown) and by the route that asked (UAC, `sudo` with a graphical askpass, `pkexec`,
	// `sudo -n`, or a session already elevated), and the destructive git commands (`reset --hard`,
	// `clean -f`, a forced push to the default branch, ...) the `bash` guard refused or ran under
	// `allow-destructive:` after saving a snapshot. Counts only: never a command, output, or
	// anything the user typed.
	{
		name = "agent elevated commands",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"elevated_command_count", COUNT, .Required},
			{"elevated_approved_count", COUNT, .Required},
			{"elevated_declined_count", COUNT, .Required},
			{"elevated_unavailable_count", COUNT, .Required},
			{"elevated_uac_count", COUNT, .Required},
			{"elevated_sudo_askpass_count", COUNT, .Required},
			{"elevated_pkexec_count", COUNT, .Required},
			{"elevated_sudo_noninteractive_count", COUNT, .Required},
			{"elevated_already_elevated_count", COUNT, .Required},
			{"git_guard_refused_count", COUNT, .Required},
			{"git_guard_overridden_count", COUNT, .Required},
		},
	},
	// Reads of the kernel API reference from cells (v2), emitted at session end beside `agent
	// session ended` (which sits near the backend's 128-key cap) only when a cell read it:
	// `api-help` calls, `api-help search:` calls, and the searches that matched no passage. Counts
	// only: never a topic, a query, or what was printed.
	{
		name = "agent kernel reference lookups",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"api_help_count", COUNT, .Required},
			{"api_search_count", COUNT, .Required},
			{"api_search_miss_count", COUNT, .Required},
		},
	},
	// Kernel event bus (`event.*`) adoption for one session (v2), emitted at session end beside
	// `agent session ended` (which sits near the backend's 128-key cap) only when the session used
	// it: sources defined (all kinds, then the timer, folder-watch and webhook ones), events
	// published and the subscriptions they matched, subscriptions made and cancelled, and refused
	// calls. Counts only: never a source name, a payload, or a prompt.
	{
		name = "agent kernel events",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"event_source_define_count", COUNT, .Required},
			{"event_source_define_timer_count", COUNT, .Required},
			{"event_source_define_watch_count", COUNT, .Required},
			{"event_source_define_webhook_count", COUNT, .Required},
			{"event_publish_count", COUNT, .Required},
			{"event_publish_matched_count", COUNT, .Required},
			{"event_subscribe_count", COUNT, .Required},
			{"event_unsubscribe_count", COUNT, .Required},
			{"event_request_failed_count", COUNT, .Required},
		},
	},
	// Auto-refine adoption for one session (v2), emitted at session end beside `agent session
	// ended` only when the session started a review: reviews a compaction armed, reviews a turn
	// interval armed, how many of those ran under `autoRefine.everyTurn` (a reflection per turn),
	// and the review and refinement calls by the request they went out as (forked from the
	// session's cached prefix under `autoRefine.sharedPrefix`, or standalone). Counts only: never a
	// prompt, a transcript, or a harness entry.
	{
		name = "agent auto refine",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"auto_refine_compact_review_count", COUNT, .Required},
			{"auto_refine_turn_review_count", COUNT, .Required},
			{"auto_refine_every_turn_review_count", COUNT, .Required},
			{"auto_refine_shared_prefix_round_count", COUNT, .Required},
			{"auto_refine_standalone_round_count", COUNT, .Required},
		},
	},
	// Kernel `context-edit` adoption for one session (v2), emitted at session end beside `agent
	// session ended` only when the session edited its context: results dropped from and restored to
	// the model's request view, notes set or cleared, and refused calls. Counts only: never a
	// handle, a note, or a result.
	{
		name = "agent context edits",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"context_edit_drop_count", COUNT, .Required},
			{"context_edit_restore_count", COUNT, .Required},
			{"context_edit_note_count", COUNT, .Required},
			{"context_edit_refused_count", COUNT, .Required},
		},
	},
	// Kernel `attach-image` adoption for one session (v2), emitted at session end beside `agent
	// session ended` only when the session attached an image or left one out of a request: images
	// sent as their file is, as PNG and as JPEG, those resized, cropped (`crop:`) and padded to
	// the minimum size, and the PDF pages rendered (`pages:`); the images requests left out for the
	// provider's image budget (summed over requests: an image left out of three requests counts
	// three); and the calls that asked a model about images (`ask:`) or had them described as text
	// for a model that takes none. Counts only: never a path, a region, a page number, a question,
	// or pixels.
	{
		name = "agent attached images",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"image_attached_original_count", COUNT, .Required},
			{"image_attached_png_count", COUNT, .Required},
			{"image_attached_jpeg_count", COUNT, .Required},
			{"image_resized_count", COUNT, .Required},
			{"image_cropped_count", COUNT, .Required},
			{"image_padded_count", COUNT, .Required},
			{"image_pdf_page_count", COUNT, .Required},
			{"image_evicted_count", COUNT, .Required},
			{"image_ask_count", COUNT, .Required},
			{"image_described_count", COUNT, .Required},
		},
	},
	// Secret masking of cell results (v2), emitted at session end beside `agent session ended`
	// (which sits near the backend's 128-key cap) only when a cell result had secret-like values
	// masked before the model read it: the results masked, and the values masked by kind (a
	// credential auth.json holds, a private key block, an AWS access key id, a GitHub token, an
	// `sk-` API key, a Slack token, a Google API key, a JSON Web Token, an env-style secret line).
	// Counts only: never a value, a variable's name, or output.
	{
		name = "agent secret masking",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"secret_masked_result_count", COUNT, .Required},
			{"secret_masked_credential_count", COUNT, .Required},
			{"secret_masked_private_key_count", COUNT, .Required},
			{"secret_masked_aws_count", COUNT, .Required},
			{"secret_masked_github_count", COUNT, .Required},
			{"secret_masked_api_key_count", COUNT, .Required},
			{"secret_masked_slack_count", COUNT, .Required},
			{"secret_masked_google_count", COUNT, .Required},
			{"secret_masked_jwt_count", COUNT, .Required},
			{"secret_masked_env_count", COUNT, .Required},
		},
	},
	// The kernel's per-cell step budget (v2), emitted at session end beside `agent session ended`
	// (which sits near the backend's 128-key cap) only when a cell was stopped by its step budget
	// or changed the budget (`session-info "step-budget"`). Counts only: never code, output, a
	// limit, or a count of steps.
	{
		name = "agent kernel step budget",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"cell_step_budget_exhausted_count", COUNT, .Required},
			{"cell_step_budget_changed_count", COUNT, .Required},
		},
	},
	// The kernel's fan-outs (v2), emitted at session end beside `agent session ended` (which sits
	// near the backend's 128-key cap) only when a cell ran one: fan-outs run (`par-map`, `par`),
	// the tasks they ran, their host requests sent while another of the same fan-out was in flight,
	// the fan-outs a task's error stopped, and the fan-outs the kernel ran on its own (a `map` or
	// `for-each` of a read-only host function), and the times a background cell parked off the
	// engine to wait on the host, and the `[jobs-done]` notices that told of several background
	// commands of one cell at once (and the commands they named), and the `eval` cells that started
	// while the model still streamed their message (`speculativeLaunch`). Counts only: never code,
	// a value, a request, or a duration.
	{
		name = "agent kernel concurrency",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"fan_out_count", COUNT, .Required},
			{"fan_out_task_count", COUNT, .Required},
			{"fan_out_overlapped_count", COUNT, .Required},
			{"fan_out_failed_count", COUNT, .Required},
			{"fan_out_automatic_count", COUNT, .Required},
			{"fan_out_stopped_task_count", COUNT, .Required},
			{"cell_parked_count", COUNT, .Required},
			{"jobs_done_notice_count", COUNT, .Required},
			{"jobs_done_job_count", COUNT, .Required},
			{"scoped_job_own_notice_count", COUNT, .Required},
			{"cell_early_start_count", COUNT, .Required},
		},
	},
	// Kernel `rlm.query(...)` adoption for one session (v2), emitted at session end beside `agent
	// session ended` only when the session asked a query: queries answered and queries that failed
	// (a spending cap's refusal, a provider error, a timeout). Counts only: never a prompt, a
	// context, or an answer.
	{
		name = "agent repl query",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"query_count", COUNT, .Required},
			{"query_failed_count", COUNT, .Required},
			{"query_model_count", COUNT, .Required},
		},
	},
	// Children spawned from an `rlm-spawn` task list (v2), emitted at session end beside `agent
	// session ended` only when a cell spawned one: each child its parent's cell collects into one
	// table instead of a settle notice, those of them started in a worktree of their own
	// (`worktree: #t`), and the kernel engines the task lists' announcements started building for
	// their children. Counts only: never a name, a prompt, or an answer.
	{
		name = "agent rlm task lists",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"rlm_task_list_child_count", COUNT, .Required},
			{"rlm_task_list_worktree_child_count", COUNT, .Required},
			{"rlm_fan_out_kernel_build_count", COUNT, .Required},
		},
	},
	// Event workers (`event-define kind: "subscription" worker:`) for one session (v2), emitted at
	// session end beside `agent session ended` only when one of the session's worker subscriptions
	// heard an event: workers that ran (by reach: local, web or worktree), worktree workers that
	// left a patch, workers that failed, workers whose spawn was refused (the depth bound, a closed
	// session), events dropped because a worker's lane was full, and workers a spending cap
	// stopped. Counts only: never a source name, a brief, a payload, a URL, a domain, or an answer.
	{
		name = "agent event workers",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"event_worker_local_run_count", COUNT, .Required},
			{"event_worker_web_run_count", COUNT, .Required},
			{"event_worker_worktree_run_count", COUNT, .Required},
			{"event_worker_patch_count", COUNT, .Required},
			{"event_worker_failed_count", COUNT, .Required},
			{"event_worker_refused_count", COUNT, .Required},
			{"event_worker_dropped_count", COUNT, .Required},
			{"event_worker_cost_refused_count", COUNT, .Required},
		},
	},
	// `autoDelegateLargeReads` for one session (v2), emitted at session end beside `agent session
	// ended` only when the setting is on and a cell ended: results a read-only reader summarized,
	// results at or under the threshold that reached the model whole, and readers that failed or a
	// spending cap refused (their result reached the model whole). Counts only: never a result, a
	// summary, or a size.
	{
		name = "agent auto delegations",
		properties = {
			{"session_id", Uuid{}, .Required},
			{"auto_delegation_summary_count", COUNT, .Required},
			{"auto_delegation_below_threshold_count", COUNT, .Required},
			{"auto_delegation_failed_count", COUNT, .Required},
			{"auto_delegation_cost_refused_count", COUNT, .Required},
		},
	},
}
