# Prime Odin + Janet migration

Experimental first slice, not a replacement for the Rust release.

## Build (Linux, initial target)

Install Odin, libcurl and libsqlite3 (development packages) and a static Janet library copied to `odin-port/libjanet.a`. From the repository root:

    odin build odin-port -out:prime-odin -vet -strict-style -extra-linker-flags:"-lm -ldl -lpthread"
    PRIME_ODIN="$PWD/prime-odin" odin-port/run-tests.sh

Run a turn, chat, or serve sessions (the binary finds `agent/` next to itself, or under `$PRIME_ROOT`; state lives under `$PRIME_DATA`, default `~/.local/share/prime`):

    PRIME_ROOT=odin-port ./prime-odin run --provider anthropic --model claude-opus-5-5 --session work "summarize this repo"
    PRIME_ROOT=odin-port ./prime-odin chat --provider openai --model gpt-5 --session work
    PRIME_ROOT=odin-port ./prime-odin tui --provider openai --model gpt-5 --session work
    PRIME_ROOT=odin-port ./prime-odin serve &   # user-only Unix socket, JSON lines
    PRIME_ROOT=odin-port ./prime-odin ask --provider openai --model gpt-5 --session work "what changed?"
    PRIME_ROOT=odin-port ./prime-odin tui --socket ~/.local/share/prime/daemon.sock --provider openai --model gpt-5
    PRIME_ROOT=odin-port ./prime-odin models --provider openai
    PRIME_ROOT=odin-port ./prime-odin import ~/sessions/0197a3c2.jsonl   # a Rust session, with a report of what was not migrated
    PRIME_ROOT=odin-port ./prime-odin import 0197a3c2   # by id, from Rust's agent.db (read-only) or its session files
    PRIME_ROOT=odin-port ./prime-odin generations list | show ID | approve ID | activate ID | rollback CELL | prune
    PRIME_ROOT=odin-port ./prime-odin mcp login SERVER | logout SERVER        # OAuth login to an HTTP MCP server of mcp.json

`tui` is a full-screen client of an in-process daemon: streamed answer with basic markdown (headings, lists, fenced code, `**bold**`, `*italic*`, inline code), dimmed thinking, collapsed tool cards (Ctrl-T expands them to the full result), the earlier transcript of a reopened durable session, and a status line (session, model, state, tokens). Enter sends, Ctrl-J or Alt-Enter adds a line, Up/Down move between lines and through history, Page Up/Down scroll, Ctrl-O (or `/sessions`) lists sessions and `/session NAME` switches; Ctrl-C cancels a running turn and exits when idle. Model output is shown with every control character escaped. With `--socket PATH` the TUI attaches to a running `serve` instead (its earlier transcript comes from the daemon's `history` request, a bounded, sanitized summary of the named session only): Ctrl-C sends a `cancel` request for that session's turn.

Under `serve` and `tui`, a cell's questions go to the client whose turn runs (`{"type":"question"}`; it replies `{"type":"answer","id":..,"answer":..}` on the same connection): checkpoint restores (`--restore-checkpoints yes` on `ask`/`tui`) and the cell's `ask`, Rust's full form: several `question`s in one call, each text, single or multi choice (`choice` values with labels and descriptions; the user may type their own answer), yes/no or a deck of cards, with recommended answers, notes on options (`# note` after a choice), context and a timeout. The question and every answer are checked natively against the question the cell asked (`question.odin`); a reply that does not fit is refused and the question stays open. The TUI answers inline, question by question (Enter alone takes the recommendation, Esc declines), `ask` reads a line per question from stdin; unanswered questions time out (`serve --question-timeout`, default 300 s). Under `run`/`chat` both go to the terminal (a line per question read in cooked mode, the cell's text shown escaped); elsewhere restores ask on the terminal and `ask` has nobody (`no_user`, with the recommended answers). `run --untrusted SOURCE` (or a daemon prompt's `"untrusted":SOURCE`) runs a turn as outside content: its cells may only read (native trust gate).

The model works through one `eval` tool whose cells run in a sandboxed worker and reach the system through natively enforced functions: `fs-*`, `bash` and background jobs, `web-read`/`web-search`/`web-crawl`, a headless browser (`web-automate`, `web-read :render`/`:save`, `web-crawl :render :actions`; Chromium in its own network namespace whose only way out is a native proxy that connects to public addresses only), `rlm-query`/`rlm-spawn` subagents (a spawn returns the child's handle at once and the child runs on in the background, beyond its cell, until it settles or the session closes: `job-wait`/`job-status`/`job-cancel`/`job-list :kind "child"` read, wait for and stop it, and its `[child-exited ...]`/`[child-failed ...]` notice reaches the session's next step, or wakes an idle daemon session; `run` waits for the children before it exits; `:cwd` inside the root or one of the session's worktrees, `:model`, `:thinking` (Rust's levels `off` to `max`, clamped to what the model supports and sent as its catalog thinking-level map names them), `:better` to have a read-only helper check the brief first; a task list waits for its children up to `:timeout-ms` (the rest go on) and with `:worktree true` gives each child its own worktree and returns its diff for `worktree-merge`; `:approaches [..] :check "cmd"` tries each approach in its own worktree and returns them ranked by the check, keeping only the winner's worktree; `:root true` under `serve`/`tui` starts a resident top-level session), `todo`, `checkpoint`, `ask`, git worktrees (`worktree-create`, `worktree-merge`, with `:shell`) and `mcp-list`/`mcp-call`/`mcp-reload` plus `server/tool` functions (stdio and Streamable HTTP servers from `$PRIME_DATA/mcp.json`, in the Rust `mcpServers` shape; an HTTP server's token is named by `bearerTokenEnvVar` or a `{"env": NAME}` header and bound natively at startup to that server's origin, so Janet never holds it; a server with `"oauth": true` gets its token from the user's OAuth login instead: PKCE with a loopback redirect, dynamic registration or `clientId`, refresh, all native, the token stored 0600 where neither Janet nor cells can read it, started by `prime-odin mcp login SERVER` or a cell's `(mcp-reload server :login true)`, whose address only the user is shown). `--access none|read|write|shell` (default `shell`) and `--web yes|no` set the reach.

The model can propose behaviour changes (`propose-improvement`); they are validated in isolation and only an operator at a terminal can approve and activate them. Every provider is a lifecycle cell (the built-in ones, each `providers.jdn` declaration, and generations): a generation named after a built-in provider (e.g. `ollama`) must declare the `providers` capability, replaces that cell when activated, and `generations rollback ollama` returns to the built-in one. Credentials still reach only the origins bound natively.

Given `.janet` files instead of a command, the host evaluates them in one Janet environment. `run-tests.sh` declares the module load order once and runs each test in a fresh VM. Run only trusted scripts: this prototype is not a sandbox. Progress and decisions are tracked in `LEDGER.md`.

## Design

Odin owns process lifecycle, transport, credentials, resource limits, storage and terminal rendering. Janet owns the mutable agent loop, context selection, extensions and behavioral policies. Replace RLM-specific orchestration rather than reproducing it; retain optional subagents as ordinary capabilities.

Inspired by Nodecode's live definitions and generations (https://github.com/nodecode-ai/nodecode), but implement independent Janet modules. The native supervisor must retain authority over permissions, budgets, shutdown and activation of changes. Candidate code cannot modify these controls.

## Migration gates

1. Compile and test the embedded VM on Linux; verify ABI, GC roots and cleanup. Add Windows support after the ABI is verified.
2. Port provider streaming and cancellation; preserve request/response fixtures from the Rust version.
3. Implement the Janet agent loop and one eval tool, with isolated execution and scoped native capabilities.
4. Add immutable event history, selective context eviction and exact recall.
5. Implement generation storage: stage candidate definitions, validate in a separate restricted process, atomically activate approved generations, retain prior generation for rollback. Record evidence and regression results. Never treat evaluation success as proof of improvement.
6. Port daemon, TUI, tools, MCP, settings and import of compatible session history. Scheme source and persisted VM state need explicit migration, not silent conversion.
7. Benchmark against the original on identical models, tasks and budgets. Keep existing releases until parity and security gates pass.

Implemented and tested in CI: shared provider protocols (Chat Completions, Responses, Anthropic Messages, Gemini) with request and decode parity against recorded Rust fixtures (including Rust's replay of one provider's or model's turns to another, keyed by the source each assistant message records), costs from catalog prices and what providers report (OpenRouter's cost, Anthropic one-hour cache writes, OpenAI service tiers), provider cells, native libcurl transport (event-loop driven, concurrent) with native credential bindings, the agent loop, exact-recall context with durable history and a budget, cell lifecycle and hooks, sandboxed eval sessions with native file/shell/job/web capabilities, subagents, an MCP client (stdio and Streamable HTTP, OAuth login, namespaces, per-session cancel), approved versioned generations with rollback, a CLI with chat, import of Rust sessions from its `agent.db` or session files (Scheme kernel state and cell sources are reported, not converted), and a Unix-socket daemon that streams deltas as they arrive. End-to-end task benchmarks against the Rust release on a local scripted model: `bench/RESULTS.md`. Not yet: a full TUI. See `LEDGER.md`.
