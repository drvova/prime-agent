package telemetry

// The interactive client's adoption events. Those beside `tui exit` stand alone because it
// sits at the backend's 128-key cap.
@(rodata)
client_events := []Event_Rule {
	// Adoption of the web search provider setting: the chosen provider's id only.
	{
		name = "web search provider changed",
		properties = {
			{
				"provider",
				Choice {
					"auto serper eco brave tavily exa kagi perplexity parallel jina " +
					"firecrawl searxng duckduckgo startpage mojeek ecosia hackernews " +
					"public",
					"auto",
				},
				.Required,
			},
		},
	},
	// `agent command used` (v1): builtin command names only, never arguments.
	// The TUI client sends it with the base properties and the command name
	// alone (TS `captureAgentCommandUsed`), so it carries no session id.
	{
		name = "agent command used",
		properties = {
			{"command_name", Text{64}, .Required},
		},
	},
	// Adoption of the automatic compaction percentage setting; no session content.
	{
		name = "autocompact threshold changed",
		properties = {
			{"threshold_percent", Percent{100}, .Required},
		},
	},
	// `tui exit` (v1, enriched): one per interactive session run (each agents
	// view handoff ends one), carrying that run's adoption counters (the TUI
	// interactions, the client-side feature outcomes, the input-stage counts
	// and maxima) instead of one event per interaction.
	{
		name = "tui exit",
		properties = {
			{
				"exit_reason",
				Choice {
					"ctrl_c_twice ctrl_d session_request daemon_closed",
					"daemon_closed",
				},
				.Required,
			},
			{"turn_active", Boolean{}, .Required},
			{"tui_scroll_count", COUNT, .Optional},
			{"tui_live_tool_timer_count", COUNT, .Optional},
			{"tui_stall_shown_count", COUNT, .Optional},
			{"tui_mention_pill_count", COUNT, .Optional},
			{"tui_draft_recall_count", COUNT, .Optional},
			{"tui_selection_count", COUNT, .Optional},
			{"tui_click_count", COUNT, .Optional},
			{"tui_menu_open_count", COUNT, .Optional},
			{"tui_slash_accept_count", COUNT, .Optional},
			{"tui_menu_search_count", COUNT, .Optional},
			{"tui_activity_open_count", COUNT, .Optional},
			{"tui_subagents_open_count", COUNT, .Optional},
			{"tui_scoped_agent_count", COUNT, .Optional},
			{"tui_image_paste_count", COUNT, .Optional},
			{"tui_input_queued_count", COUNT, .Optional},
			{"tui_queue_edit_count", COUNT, .Optional},
			{"tui_queue_dispatch_count", COUNT, .Optional},
			{"tui_prompt_stash_count", COUNT, .Optional},
			{"tui_bash_shortcut_count", COUNT, .Optional},
			{"tui_bash_bang_count", COUNT, .Optional},
			{"tui_external_editor_count", COUNT, .Optional},
			{"tui_scoped_models_count", COUNT, .Optional},
			{"tui_suspend_count", COUNT, .Optional},
			{"tui_agents_action_count", COUNT, .Optional},
			{"tui_enhanced_keys_kitty", Boolean{}, .Optional},
			{"tui_enhanced_keys_modify_other_keys", Boolean{}, .Optional},
			{"tui_hyperlinks_enabled", Boolean{}, .Optional},
		},
		families = {
			{FEATURE_KEY, {FEATURE_NAMES, FEATURE_OUTCOMES}, COUNT},
			{INPUT_KEY + "_count", {INPUT_STAGES}, COUNT},
			{INPUT_KEY + "_max_ms", {INPUT_STAGES}, DURATION},
		},
	},
	// A settled ipython cell that rendered as bash (v2): its executed
	// `bash()` line share and command count, never command text. One of the
	// standalone TUI events (with `agent command used`),
	// tracked per render by the upstream #3307
	// addition and kept intact.
	{
		name = "tui ipython bash rendered",
		properties = {
			{"bash_lines", COUNT, .Required},
			{"cell_lines", COUNT, .Required},
			{"count", COUNT, .Required},
		},
	},
	// One resume-picker run ended (v2): the folder scope it ended on (for an
	// opened session, the scope it was resumed from), the folder toggle's
	// flips, and whether a session opened. Standalone because `tui exit`
	// sits at the backend's 128-key cap. Never a path.
	{
		name = "tui resume picker closed",
		properties = {
			{"scope", Choice{"current_folder all_folders", "current_folder"}, .Required},
			{"scope_toggle_count", COUNT, .Required},
			{"outcome", Choice{"opened exited", "exited"}, .Required},
		},
	},
	// One `/usage` page run ended (v2): how each half landed (the quota cards and the local spend
	// history), the card count, whether the details view opened, the refreshes, and the tray's
	// rate-limit reset chips shown since the last close. Standalone
	// because `tui exit` sits at the backend's 128-key cap. Never an account, an amount, or a URL.
	{
		name = "tui usage page closed",
		properties = {
			{"provider_count", COUNT, .Required},
			{"quotas", Choice{"loaded partial failed empty loading", "loading"}, .Required},
			{"spend", Choice{"loaded failed empty loading", "loading"}, .Required},
			{"details_opened", Boolean{}, .Required},
			{"refresh_count", COUNT, .Required},
			{"reset_chip_shown_count", COUNT, .Required},
			// The shown 30 days' recorded calls by billing share (counts only, never a cost).
			{"billed_call_count", COUNT, .Optional},
			{"plan_call_count", COUNT, .Optional},
			{"free_call_count", COUNT, .Optional},
		},
	},
	// One image paste attempt (v2): where the image came from (clipboard data, a clipboard file
	// copy, a pasted or dropped path), how it ended (`text`: Ctrl+V found no image and pasted the
	// clipboard's text), and the attached format. Standalone because
	// `tui exit` sits at the backend's 128-key cap (an attach also counts `tui_image_paste_count`
	// there). Never a path, a size, or image content.
	{
		name = "tui image paste",
		properties = {
			{"source", Choice{"clipboard clipboard_file path", "clipboard"}, .Required},
			{
				"outcome",
				Choice {
					"attached text no_image too_large unreadable",
					"no_image",
				},
				.Required,
			},
			{"format", Choice{"png jpeg gif webp none", "none"}, .Required},
		},
	},
	// One crash notice shown in the interactive UI (v2): which fault the user was told about (a
	// hosted session crashing, recovering or being given up on; the daemon's own death; the fault
	// a reconnecting window found recorded on its session). Standalone because `tui exit` sits at
	// the backend's 128-key cap. Never the fault's message, its location, or a session id.
	{
		name = "tui crash notice",
		properties = {
			{
				"kind",
				Choice {
					"session_crashed session_recovered session_failed daemon_death " +
					"session_last_crash",
					"session_crashed",
				},
				.Required,
			},
		},
	},
	// A transcript navigation action was used (v2), the first time in a run for each action: a
	// jump to the previous or next user prompt, or the follow key pressed while the follow pill
	// counted new entries. Never prompt text, a row count, or a key.
	{
		name = "tui transcript navigation",
		properties = {
			{
				"action",
				Choice {
					"previous_prompt next_prompt follow_new_output",
					"previous_prompt",
				},
				.Required,
			},
		},
	},
	// A transcript search closed (v2), the first time in a run for each outcome: Enter at a match
	// (`jumped`), Esc with the view put back (`cancelled`), or a close while the query matched
	// nothing (`no_match`); the next/previous presses it took, whether a match inside a collapsed
	// card or folded thinking opened it, and whether older history lived only in the daemon.
	// Never the query, its length, a matched row, or a key.
	{
		name = "tui transcript search",
		properties = {
			{"outcome", Choice{"jumped cancelled no_match", "cancelled"}, .Required},
			{"steps", COUNT, .Required},
			{"revealed", Boolean{}, .Required},
			{"history", Choice{"complete loaded_only", "complete"}, .Required},
		},
	},
	// A recent-model action was used (v2), the first time in a run for each action: the composer's
	// recent-model key switched to the next recent model, or found no other one, or the `/model`
	// picker applied a model from its recent group. Never a model, a provider, or a key.
	{
		name = "tui model recent used",
		properties = {
			{"action", Choice{"cycle cycle_none recent_pick", "cycle"}, .Required},
		},
	},
	// The `?` shortcut overview opened on an empty prompt (v2), the first time in a run. Never a
	// key or any prompt text.
	{
		name = "tui shortcut overlay opened",
		properties = {
		},
	},
	// A mouse selection in the transcript was copied (v2), the first time in a run for each kind:
	// a drag, a double click's word, or a triple click's row. Never the copied text or its length.
	{
		name = "tui mouse selection",
		properties = {
			{"kind", Choice{"drag word line", "drag"}, .Required},
		},
	},
	// The user's `keybindings.json` took default keys from other actions (v2), reported once at a
	// run's start when it did: `takeovers` counts the default keys taken. Never a key, an action,
	// or any of the file's text.
	{
		name = "tui keybinding takeovers",
		properties = {
			{"takeovers", COUNT, .Required},
		},
	},
	// A launch's attach landed (v2): `frames` counts the frames painted before it (the first frame
	// no longer waits on the daemon), `prepainted` whether the first one drew the last attach's
	// tray values. Counts only: never a model, a level or a context reading.
	{
		name = "tui first frames",
		properties = {
			{"frames", COUNT, .Required},
			{"prepainted", Boolean{}, .Required},
		},
	},
	// The unfocused terminal was signalled that the agent stopped for the user (v2), the first
	// time in a run for each reason: why it stopped (the run ended, a question opened) and which
	// `terminal.notifyOnTurnEnd` value chose the signal. Never the notification text.
	{
		name = "tui unfocused signal",
		properties = {
			{"reason", Choice{"turn_end question", "turn_end"}, .Required},
			{"mode", Choice{"bell notification", "bell"}, .Required},
		},
	},
	// A session changes panel action was used (v2), the first time in a run for each action: the
	// panel opened, its scope switched between the turn and the session, a file's diff opened, or a
	// file's diff was attached to the next message. `files` is how many files the open scope listed
	// and `untested` how many of them no test or build ran after. Never a path, a diff, or a
	// command.
	{
		name = "tui session changes",
		properties = {
			{"action", Choice{"open scope diff attach", "open"}, .Required},
			{"files", COUNT, .Required},
			{"untested", COUNT, .Required},
		},
	},
	// One context-window run ended (v2): where it opened from (the tray gauge's click, `/context`,
	// or its key), how its breakdown request landed, and the category and subagent rows it showed.
	// Standalone because `tui exit` sits at the backend's 128-key cap. Counts and enums only.
	{
		name = "tui context window closed",
		properties = {
			{"source", Choice{"click command shortcut", "command"}, .Required},
			{"breakdown", Choice{"loaded unavailable failed loading", "loading"}, .Required},
			{"category_count", COUNT, .Required},
			{"subagent_count", COUNT, .Required},
		},
	},
	// One `/model` picker run ended (v2): whether it switched models, the filter-chip and sort key
	// presses, whether a chip was active at the close, the closing sort, and the action menu's use
	// (opens, favorite toggles, defaults set, effort applies, details opens). Standalone because
	// `tui exit` sits at the backend's 128-key cap. Counts and enums only: never a model, a
	// provider, or the search text.
	{
		name = "tui model picker closed",
		properties = {
			{"outcome", Choice{"switched closed", "closed"}, .Required},
			{"chip_change_count", COUNT, .Required},
			{"sort_change_count", COUNT, .Required},
			{"filters_active", Boolean{}, .Required},
			{"sort", Choice{"recent name price context", "recent"}, .Required},
			{"action_menu_count", COUNT, .Required},
			{"favorite_toggle_count", COUNT, .Required},
			{"default_set_count", COUNT, .Required},
			{"effort_set_count", COUNT, .Required},
			{"details_count", COUNT, .Required},
			{"account_set_count", COUNT, .Required},
		},
	},
	// One interactive run showed inline transcript images (v2), emitted at the run's exit when
	// any image was shown: the distinct images drawn per protocol, the protocol the terminal
	// resolved to, how many times an image was opened full-screen with a click, and how many
	// distinct images that viewer showed through Tern's own surface, and how many images' previews
	// were zoomed onto their content past a uniform border. Standalone because `tui exit` sits at
	// the backend's 128-key cap. Counts only, never image content, dimensions, or a path.
	{
		name = "tui inline images rendered",
		properties = {
			{"protocol", Choice{"kitty iterm2 sixel half_block", "half_block"}, .Required},
			{"kitty_count", COUNT, .Required},
			{"iterm2_count", COUNT, .Required},
			{"sixel_count", COUNT, .Required},
			{"half_block_count", COUNT, .Required},
			{"viewer_opened_count", COUNT, .Optional},
			{"tern_count", COUNT, .Optional},
			{"cropped_count", COUNT, .Optional},
		},
	},
	// One interactive run used the tray's pickers (v2), emitted at the run's exit when it did: the
	// model and effort pickers a click on the tray's model id or thinking level opened, and the
	// thinking levels applied that the model's catalog entry does not list. Standalone because
	// `tui exit` sits at the backend's 128-key cap. Counts only.
	{
		name = "tui toolbar pickers used",
		properties = {
			{"model_picker_open_count", COUNT, .Required},
			{"effort_picker_open_count", COUNT, .Required},
			{"unlisted_effort_count", COUNT, .Required},
		},
	},
	// One interactive run rewound with the Esc Esc / `/tree` selector (v2), emitted at the run's
	// exit when it did: the rewinds by choice (code and conversation, conversation only, code
	// only), the files they restored, and the code restores that found no checkpoint or failed.
	// Standalone because `tui exit` sits at the backend's 128-key cap. Counts only, never a path or
	// an entry.
	{
		name = "tui rewinds used",
		properties = {
			{"code_and_conversation_count", COUNT, .Required},
			{"conversation_only_count", COUNT, .Required},
			{"code_only_count", COUNT, .Required},
			{"files_restored_count", COUNT, .Required},
			{"no_checkpoint_count", COUNT, .Required},
			{"failed_count", COUNT, .Required},
		},
	},
	// One interactive run used the todo tray or the kernel-question panel (v2), emitted at the
	// run's exit when any count is nonzero. Standalone because `tui exit` sits at the backend's
	// 128-key cap. Counts only: never item text, a question, a choice, or an answer.
	{
		name = "tui todos and questions",
		properties = {
			{"todo_tray_toggle_count", COUNT, .Required},
			{"question_answer_count", COUNT, .Required},
			{"question_digit_answer_count", COUNT, .Required},
			{"question_other_answer_count", COUNT, .Required},
			{"question_decline_count", COUNT, .Required},
			{"question_click_count", COUNT, .Required},
		},
	},
	// One interactive run opened or closed transcript blocks with a click (v2), emitted at the
	// run's exit when any count is nonzero: a tool card's output, an assistant thinking block, a
	// cell card's edit diffs, a cell card's MCP text results; and how many MCP text results its
	// cell cards rendered as Markdown. Standalone because `tui exit` sits at the backend's 128-key
	// cap. Counts only: never a block's content.
	{
		name = "tui blocks toggled",
		properties = {
			{"card_toggle_count", COUNT, .Required},
			{"thinking_toggle_count", COUNT, .Required},
			{"diff_toggle_count", COUNT, .Required},
			{"mcp_text_toggle_count", COUNT, .Optional},
			{"mcp_text_shown_count", COUNT, .Optional},
		},
	},
}
