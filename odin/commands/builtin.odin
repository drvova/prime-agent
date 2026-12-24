package commands

// In the order they are offered.
@(rodata)
BUILTIN := [?]Command {
	{
		name = "settings",
		description = "Open settings menu",
	},
	{
		name = "model",
		description = "Select model (opens selector UI; Tab filters by typed text)",
	},
	{
		name = "effort",
		description = "Select reasoning/thinking level (opens selector UI)",
		argument_hint = "[level]",
		alias = "thinking",
	},
	{
		name = "fast",
		description = "Toggle OpenAI Fast mode",
	},
	{
		name = "tier",
		description = "Show or set the service tier",
		argument_hint = "[default|flex|priority|auto]",
	},
	{
		name = "export",
		description = "Export session (HTML default, or specify path: .html/.jsonl)",
		argument_hint = "[path]",
		takes_argument = true,
	},
	{
		name = "import",
		description = "Import and resume a session from a JSONL file",
		argument_hint = "<path.jsonl>",
		takes_argument = true,
	},
	{
		name = "share",
		description = "Share session as a secret GitHub gist",
	},
	{
		name = "copy",
		description = "Copy last agent message to clipboard",
	},
	{
		name = "btw",
		description = "Ask a side question without adding it to the session; replies follow up, esc returns",
		argument_hint = "<question>",
		alias = "side",
		takes_argument = true,
	},
	{
		name = "name",
		description = "Set or show the session display name",
		argument_hint = "[name]",
		alias = "rename",
		takes_argument = true,
	},
	{
		name = "session",
		description = "Show session info",
	},
	{
		name = "system-prompt",
		description = "Show the exact system prompt sent to the model",
	},
	{
		name = "logs",
		description = "Show where daemon and client logs are saved",
	},
	{
		name = "traces",
		description = "Preview, upload, or configure Prime Agent traces",
		argument_hint = "[status|on|off|preview|upload|upload-current|upload-all|login]",
	},
	{
		name = "telemetry",
		description = "Show or change usage telemetry (pseudonymous metrics, never prompts or code)",
		argument_hint = "[status|on|off]",
		takes_argument = true,
	},
	{
		name = "context",
		description = "Show token, cost, and context usage for agent and sub-agents",
	},
	{
		name = "usage",
		description = "Show provider quotas, when each limit resets, and local spend history",
	},
	{
		name = "diff",
		description = "Review the files changed this turn or session: their diffs, and whether a test ran after each",
	},
	{
		name = "changelog",
		description = "Show changelog entries",
	},
	{
		name = "update",
		description = "Update to the latest version (sessions preserved)",
	},
	{
		name = "hotkeys",
		description = "Show all keyboard shortcuts",
	},
	{
		name = "fork",
		description = "Create a new fork from a previous user message",
	},
	{
		name = "clone",
		description = "Duplicate the current session at the current position",
	},
	{
		name = "tree",
		description = "Navigate session tree (switch branches)",
	},
	{
		name = "login",
		description = "Configure provider authentication",
	},
	{
		name = "logout",
		description = "Remove provider authentication",
	},
	{
		name = "profile",
		description = "Show or switch the profile new sessions use; new <name> saves the current choices",
		argument_hint = "[<name>|default|new <name>]",
		takes_argument = true,
	},
	{
		name = "mcp",
		description = "Open the MCP connections menu (Tab filters by typed text)",
	},
	{
		name = "plugins",
		description = "Browse and connect external services",
		argument_hint = "[search]",
		takes_argument = true,
	},
	{
		name = "new",
		description = "Start a new session, optionally named and/or with an initial prompt",
		argument_hint = "[--name \"session name\" --] [prompt]",
		alias = "clear",
		takes_argument = true,
	},
	{
		name = "compact",
		description = "Compact the session context; optional instructions focus the summary",
		runs_in = .Session,
		argument_hint = "[instructions]",
	},
	{
		name = "refine",
		description = "Refine continual harness prompt notes, skills, subagents, and memory",
		runs_in = .Session,
	},
	{
		name = "goal",
		description = "Set or view a persistent goal; supports pause, resume, and clear",
		runs_in = .Session,
		argument_hint = "[objective]",
		takes_argument = true,
	},
	{
		name = "better",
		description = "Rewrite a prompt into the deeper version a top professional would ask for, grounded in your code; it lands in the input box unsent",
		runs_in = .Session,
		argument_hint = "<prompt>",
		takes_argument = true,
	},
	{
		name = "autonomous",
		description = "Set or view autonomous mode with an optional budget",
		runs_in = .Session,
		argument_hint = "[status|off|on [--max-continuations <n>] [--max-turns <n>] [--max-tokens <n>] [--timeout-ms <n>] [--gate <command>]]",
		takes_argument = true,
	},
	{
		name = "rlm-max-depth",
		description = "Set/view the per-chat persistent RLM max depth immediately; never interrupts or queues the running turn",
		argument_hint = "[<int> [--global]]",
		takes_argument = true,
	},
	{
		name = "heartbeat",
		description = "Set or view a persistent heartbeat; delivery defaults to steer, use --follow-up to queue; supports pause, resume, stop, and clear",
		argument_hint = "[status|pause|resume|stop|[every <duration>] [--steer|--follow-up] <instruction>]",
		takes_argument = true,
	},
	{
		name = "heartbeats",
		description = "View and manage all user and agent heartbeats",
	},
	{
		name = "resume",
		description = "Open the agents view, or resume a session by id or path",
		argument_hint = "[id|path]",
		takes_argument = true,
	},
	{
		name = "reload",
		description = "Reload keybindings, skills, prompts, and themes",
	},
	{
		name = "speed",
		description = "Toggle footer readout of model output tok/sec (latest response and session average)",
		argument_hint = "[on|off]",
		takes_argument = true,
	},
	{
		name = "quit",
		description = "Quit Prime Agent",
	},
}
