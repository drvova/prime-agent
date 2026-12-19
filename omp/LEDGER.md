# omp native — migration ledger

Port of OMP (oh-my-pi, TypeScript/Bun + Rust natives) to one native executable: Odin host,
embedded Janet behavior, C libraries for the ecosystem. Newest first within each section.
The Odin + Janet foundation comes from Prime Agent's `odin-port` (branch `odin-janet-rsi`,
history in `PRIME-LEDGER.md`), renamed here and evolved toward OMP's functional baseline.

## Baseline (verified)

- Reference trees: `can1357/oh-my-pi` via `drvova/oh-my-pi` (coding-agent ~1.37M TS lines incl. tests,
  `crates/` Rust natives), `nodecode-ai/nodecode` (cell philosophy), `odin-janet-rsi:odin-port`.
- Toolchain: Odin `dev-2026-12`, Janet `v1.43.1` static, libcurl, zlib; `omp/build.sh` builds,
  `OMP_BIN=... omp/run-tests.sh` runs every Janet suite in the host (44 s, all green at slice 0).

## Completed

- Slice 57 — turns run as long as OMP's: no default step cap or context budget, and OMP's
  tool-call loop guard as the safety net. A turn stopped after 24 model requests (status
  `budget`) and hid old tool results past a 100k-token estimate before compaction could
  act, so ordinary multi-file work ended mid-task and lost context on large-window models.
  Found by the slice-56 audit.
  - Limits: `agent/loop.janet` takes no `:budget` as no cap (a turn ends when the model
    stops, is cancelled, reaches its `:deadline` or fails); `open-agent` sets neither
    `:steps` nor `:context-budget`; the protocol's `steps`/`context-budget` fields (and
    `--steps`, `--context-budget`) are explicit opt-ins documented there as "default none"
    (`prompt-defaults` is gone, so the daemon and client take the request's value as is; a
    given value that is not a positive integer is an error, never "no limit"). The step
    count is of requests that reach the model: a hook's injected messages spend none, so
    more than 16 injections in a row without a model request error the turn (the built-in
    hooks inject at most once each between requests; an empty `:inject` is no injection).
    Without a cap, a daemon turn would outlive a client that went (Ctrl-C on `omp ask
    --socket`, a crashed TUI): when a connection closes, the turns its prompts started are
    cancelled (a session's turns from other connections go on; a prompt whose client went
    while it was queued or while its session opened does not start). A cancel holds from
    the turn's claim (`:claim`, called by the daemon before input hooks and commands run),
    not from `:run`, which no longer clears it: a cancel landing in an input hook, or before
    a command's `:prompt` continuation, is never lost. Compaction alone bounds the context by default. `recall` stays: an explicit
    `--context-budget` and hidden entries replayed from a session file still produce stubs.
  - Loop guard (`agent/loop-guard.janet`; OMP tool-call-loop-guard.ts,
    settings-tool-call-loop-guard.ts, stream-guards.ts LoopGuards, the two redirect
    templates verbatim): both detections (`repeated_tool_call`: the same calls by exact
    canonical arguments, intent fields dropped, or with prose digits erased while the
    assistant's text repeats, path/URL and paging keys kept verbatim, digits in path-like
    tokens kept; `unresolved_tool_call`: consecutive turns that called only tools the agent
    does not have, winning a tie), resets on a turn without tool calls or of exempt calls
    only, except an idle exempt poll (every result flagged `useless`, nothing else injected)
    that is skipped, and the reported call (the first non-exempt one; the latest for
    unresolved). A tool result may carry OMP's `useless` flag (`{:content … :useless true}`
    from a tool; on the message contract and in the session file); omp's wait sets it when
    it delivered nothing (nothing owed, or its window elapsed), as OMP's does.
    Settings `model.toolCallLoopGuard.enabled` (true), `.threshold` (5), `.exemptTools`
    (`wait`, `vibe_wait`) through the settings section. It is a `:model-request` hook: before
    a request it records the newest assistant entry not yet recorded with its tool results,
    and on a detection answers `:inject` with the `<system-interrupt>` corrective as a user
    message, so the order of the other hooks does not matter. A turn first recorded after
    the next prompt (it ended without another request: cancelled, out of steps or time)
    still counts, but its corrective is dropped rather than delivered after the user's new
    message (the loop marks each turn's prompt entry, `:prompt-entry`); OMP records at turn
    end and skips an aborted turn. Subagents get the guard, as OMP's subagent sessions do
    (they are built by `open-agent`).
  - Subagents: a child inherited its parent's 24 (or the parent's `--steps`). Now OMP's soft
    request budget (task/executor.ts, task/settings.ts): `task.softRequestBudget` (200),
    bundled scout/sonic ceilings of 100, `task.agentSoftRequestBudget` by name; the
    `[budget notice]` is injected once when the budget is crossed
    (`task.softRequestBudgetNotice`, counted by an innermost hook, so only requests that
    reach the model) and the child stops at 1.5x with OMP's "Soft request budget exceeded
    (N requests; budget B)" as its error, unless it yielded (a yield on its last allowed
    request is its result). Budgets must be non-negative integers (0: none; null clears an
    agent's entry), as OMP's validation requires; anything else is the default. Bench task
    runs change with this: their children now get the soft budget instead of the
    `--steps` they inherited.
  - Not ported: OMP's forced final yield after a budget stop (the reminder ladder and its 5
    grace requests; the notice leaves out "you will be asked to report whatever you
    have"); OMP's `noop` flag (no omp tool sets it), wait's news/elapsed distinctions beyond
    "delivered nothing", and `exemptionAlias` for tools run as bash commands; the advisor's
    loop guard; live re-reading of changed settings (read when the session opens); the
    corrective is persisted as a user message, not a `tool-call-loop-redirect` custom
    message.
  - Checks: `tests/turn-limits.janet` (new). Red against main: the 40-request turn stopped
    `budget`, a 150k-token context had stubs, no corrective (threshold, unresolved), the
    detector and soft-budget functions were missing. Tests of behaviour main already had
    (an explicit `:steps` cap, an explicit budget hiding, exempt and disabled guards) were
    shown to discriminate by mutation (cap ignored, budget ignored, exemptions or the
    enabled setting ignored, resets removed). Review fixes, each red with only that fix
    reverted: an alternating repeat/useless-wait loop was never detected
    (`tests/turn-limits.janet`) and wait carried no flag (`tests/task.janet`); an orphaned
    daemon turn held its session past a 60 s deadline (`tests/cli.janet`, the fixture's new
    `STEPS:<n>` script; `tests/questions.janet` now expects the gone client's turn
    cancelled); `--steps abc`/`--context-budget 1e` ran with no limit; a 30-step daemon turn
    stopped at 24; invalid budgets were taken; a corrective spent a step under `--steps 6`
    and the notice an extra one; a yield on the last request reported `budget`; a task
    child ran without its soft budget (`tests/task.janet`); a corrective owed by a turn out
    of steps landed after the next prompt. Second review, likewise: a cancel during an input
    hook was cleared by `:run` and the turn reached the model; a client gone while its
    session opened still had its turn started; a hook injecting on every call (or answering
    an empty `:inject`) looped forever (with the bound reverted the run hung until killed;
    with the empty case reverted it errored instead of ending). Full suite.
- Slice 56 — skills work: `read skill://<name>` and `read rule://<name>` resolve. The system
  prompt tells the model "Matching skill → MUST read skill://<name> first" and lists
  rule://, but read had no such URLs (the read failed "no such file or directory"), so a
  skill's instructions never reached the model; `skill-body`/`rule-body` were reached only
  from tests. Found by a gap audit of this ledger against the code (below).
  - What a read returns (OMP internal-urls skill-protocol.ts, rule-protocol.ts):
    `skill://<name>` is the skill's SKILL.md as it is on disk, frontmatter included;
    `skill://<name>/<path>` a file in the skill's directory; `rule://<name>` the rule's
    content (the URL's first segment is the name, as OMP takes the host). Line selectors
    apply (`skill://x:raw:5-9`) and the scheme is case-insensitive. An unknown name says
    `Unknown skill: x` with the available names; a missing or escaping file says OMP's
    `File not found: <url>`.
  - Ownership: `agent/discovery.janet` `internal-read` is the one resolver, over the
    session prompt's discovered inputs (it replaces `skill-body`/`rule-body`). open-agent
    hosts it as `internal-read` where reads are allowed and the session builds OMP's prompt
    (a session given its own `:system`, or `--tools eval`, lists no skills and hosts none);
    read reaches it through the worker io's `:internal-read`, sharing one hosted-text read
    (`read-hosted`) with `local://` spills. Untrusted turns are refused by the native gate.
  - Containment: the host reads skill files outside the worker's root (`~/.omp/agent/skills`,
    ancestors' `.omp/skills`), so the target's real path (symlinks resolved) must lie in the
    skill directory's real path: a planted `.omp/skills/x/up -> /` cannot serve
    `skill://x/up/home/u/.ssh/id_rsa` (OMP's resolveContainedPath does the same).
  - Not ported: namespaced `skill://<plugin>/<name>`, MCP-advertised skill:// resources,
    directory listings, rediscovery of skills added after session open.
  - Checks: red then green in `tests/coding-tools.janet` (the read failed before; the
    symlink escape returned the outside file with a spelled-path check), `tests/system-prompt.janet`;
    full suite; independent review (symlink escape, `rule://name/x`, the handler hosted
    where no skills are listed, frontmatter parity, the duplicated hosted read — all fixed).
- Slice 55 — long bash output is saved, not lost (OMP's spill files). A bash result cut to
  its head and tail now names the whole output, saved as spill N: `[Showing lines 1-1500
  and 18501-20000 of 20000; 17000 middle lines (91.3KB) elided. Read local://0.log for full
  output]` (OMP's truncation notice with `formatFullOutputReference`). The model reads it
  back with `read local://N.log` and the usual selectors (`local://0.log:raw:1-30`).
  - Where: spill N is `<session>/local/N.log`, beside the session file `<session>.jsonl`
    (OMP's `ArtifactManager` and `local://` root), made on the first save; a new id follows
    the highest `N.log` there, each id's file claimed exclusively (`:wce`) before the text
    is written atomically. Ids are spelled as OMP spells them (no leading zeros) and stop
    at 9 digits, the same rule for allocation, the directory scan, the URL and the host's
    read (`local://007.log` is refused, not an alias of 7). Subagents share their parent's
    root (`:spill-root`), as OMP's adopt the parent's manager. An in-memory session
    (`--no-session`, a config without a session context) has none: output is elided as
    before, with no reference, and `read local://…` says "No session - local://
    unavailable".
  - Ownership: the worker stays confined to its root. `agent/session.janet` owns the spills
    (`spill-root`, `spill-save`, `spill-read`, `spill-handlers`, `copy-spills`,
    `remove-session-dir`); open-agent serves them as two hosted operations, registered by
    the session's access as lsp, dap, worktrees and MCP are: `spill-save` (text -> id) only
    for `:shell` (where bash runs; a read-only task's subagent gets none), `spill-read`
    (id -> text) for `:read` and up. Untrusted turns are refused both by the native gate.
    A save holds at most bash's capture (`spill-max-bytes`, 256 KB plus its marker) and
    must carry text, both checked before any file is claimed. The host checks the id and
    reads only a regular file (`os/lstat`); the session directory and `local` must be plain
    directories (never symlinks, which a command could plant when the session directory
    lies inside a working root), checked before every save and read.
  - A failed save is said in OMP's words (`formatArtifactErrorNotice`), joined into the
    notice: `… elided. Full output was not saved completely (artifact open failed)]`
    (`open`: the directory or the id's file could not be claimed, ids exhausted
    included; `write`: the text could not be written).
  - Fork and delete, as OMP: `/fork` (`fork-session`) and a migrated session's new file copy
    the source's spills (`copySessionArtifacts`: never overwriting, a failure does not fail
    the fork), so the copied history's `local://N.log` still names the same output;
    `/delete` removes the session's directory with its file (`deleteSessionWithArtifacts`;
    symlinks removed, never followed).
  - One implementation: `run-bash` (the model's bash and a cell's `tool/bash`) saves the
    captured text through the tool io's `:spill-save`; read's `local://` branch accepts
    only `local://N.log[:selector]` (`local://../x`, `local://foo`, `local://0.logx` are
    refused) and serves the text through the same windows as a URL read. A cell's
    `(bash ...)` returns raw `{:exit :output}`, never shaped, so it saves nothing.
  - The native capture keeps 256 KB (128 KB head and tail, `MAX_CAP_OUTPUT`) and is not
    raised: the text crosses the worker twice (reply, then the save request) and a cell's
    `(bash ...)` value is bounded by the 1 MB cell reply. Output it cut is saved as
    captured (its `[output truncated: …]` line inside) and the notice says so in OMP's
    words: `Read local://N.log for a head/tail sample of the output; X from its middle was
    not saved`.
  - Tool descriptions: bash says OMP's "Don't trunc output by habit", and that a saved
    session also keeps long output as an artifact the result names; read lists
    `local://N.log` as the output a truncated result names. Schema snapshot re-blessed
    (bash and read descriptions only).
  - Tests: coding-tools.janet: the whole notice, the spill's whole text, ids 0, 1, then 8
    after a planted 7.log, short output unsaved, the sample notice for a natively cut run,
    `local://0.log:raw:1-3` and `:1-3` whole, `:-2`, a missing id, seven refused paths
    (leading zeros and 10 digits among them), the host's own id checks, a save over the
    cap and one without text refused with nothing claimed, ids exhausted (the open-failed
    notice), a `:read` session refused saves but reading, no spill operations for `:none`,
    a symlinked `local` neither written nor read, open-agent's operations by access
    (read-only: `spill-read` alone), an agent on a session file saving beside it, and no
    reference and no `local://` read without a session file. commands.janet: `/fork`
    copies the source's `local/0.log`, `/delete` removes the session's directory. Each
    fix reverted alone turns its test red.

- Slice 54 — the Rust Prime Agent removed from the tree. `crates/`, `vendor/`, the Cargo,
  toolchain, lint and deny files, `Makefile`, the installers, `packaging/`, `docs/`,
  `skills/`, `.changes/`, `CHANGELOG.md`, `FORK.md`, the Rust workflows and actions, and
  every script and doc but the daily-stats report and its doc (about 3,300 files). Kept:
  the contribution gate, discussion notifications and daily stats (repository
  operations), and both ports' workflows.
  - Nothing in either port built or tested from the Rust tree. Two tools named it:
    `tests/fixtures/parity/ids.rs` (its regeneration now names a checkout that still has
    it) and #565's real-model benchmark, which copies two `crates/` directories as a task
    workspace.
  - Installed Rust copies update from their release channels (official builds from Prime
    Intellect's download servers, fork builds from GitHub releases), never from `main`.
  - AGENTS.md, `.cursor/BUGBOT.md`, the PR template and the README now describe the two
    native ports and their gates.
  - Checked from a clean export of the tree: `omp` suite green (all 56 test files),
    `prime-odin` built and its suite green.
- Slice 53 — #565's Prime port and this OMP port side by side. This branch forked from
  `odin-janet-rsi` (#565) at `3cf5910f` and renamed `odin-port/` to `omp/`; #565 went on
  in `odin-port/` (23 commits to `80ef57f1`). Left apart, whichever landed second would
  have had git carry the other's `odin-port/` changes into `omp/` along that rename (the
  trial merge did: 160 conflicts inside `omp/`).
  - Merged `origin/odin-janet-rsi` taking each directory whole from its own side: `omp/`
    byte-identical to this branch, `odin-port/` to #565's tip. #565's further commits
    touch only `odin-port/`, so they merge cleanly from here.
  - Workflows: #565 keeps `odin-janet.yml` as it has it; this port's is `omp.yml`
    (push to main and this branch, pull requests). `.gitattributes` and `.gitignore` hold
    both ports' lines; the README points at both.
  - Checked from the merged tree: `omp` suite green (all 56 test files); `prime-odin` built as its CI builds
    it (`-vet -strict-style`) and its suite (`odin-port/run-tests.sh`) green.
- Slice 52 — first live provider checks, and what an HTTP refusal tells the user. Live runs
  go through the sandbox's gateway (both provider keys are its token); ~8 requests.
  - Reached the API once: `--thinking off` on claude-sonnet-5-5 sends `thinking:
    between_tools` with no effort, as OMP does (current OMP unchanged; its
    `betweenToolsEffort` compat pins none for this route), and was refused: "effort 'max'
    is not supported when thinking is disabled". Effort max came from the API's or the
    gateway's default; not changed here, left open with the gateway's limit.
  - Every later request got 429 `rate_limit_error` with message "Error" and no
    retry-after (replayed with curl: the same with and without the gateway's custom
    headers). Live coverage stays open.
  - That 429 showed the user only `error: Error`. `classify-error` (model.janet) is the
    one reader of refusal bodies: its `:message` now leads with the status and the error's
    type (`429 rate_limit_error: Error`, a status the words already start with not
    repeated), the bare words are `:provider-message` (web search keeps OMP's "Anthropic
    API error (500): boom" with them), and kinds read the type with the words, so a 429
    typed `insufficient_quota` is a spent quota, not retried, and the kind agrees with
    compaction's overflow check, which reads the shown text.
  - Test: anthropic.janet pins the gateway's body whole (`deep=`), the type-read quota and
    the unrepeated status; red on the old code. Full suite green; independent review: no
    consumer needs the bare words beyond web search.
- Slice 51 — a stdio MCP server found gone on a write. CI's first build to link failed
  `tests/mcp.janet`: on the faster runner the write to a server that had already exited
  noticed first, raising "the MCP server is gone" where a read raises "MCP server 'NAME'
  closed its connection". The write path also never retired the connection (the read path
  does), so a server that died mid-session failed every call until a reload.
  - `stdio-send` reports `:closed` in the read path's words and marks the connection
    `:ended`, the existing mark the HTTP lane sets for a session the server ended: the next
    use reopens it. `:timeout` names the server too.
  - Test: mcp.janet's `deaf` server (POSIX sh builtins, no PATH) closes its input before it
    lists its tools, so each call's write fails deterministically; two calls must report it
    and start it twice. Red without the fix (the old message; with the message alone, one
    start), green 3/3 with it; full suite green; the fixture checked under dash with an
    empty environment.
- Slice 50 — libcurl >= 7.81 (Ubuntu 22.04's) at build and run time. CI (ubuntu-24.04,
  libcurl 8.5.0) never linked: `native/http-wait` called `curl_multi_waitfds` (8.8.0).
  - Transfers are driven through curl's event interface (7.15.4): a per-transfer
    `CURLMOPT_SOCKETFUNCTION` (`track_socket`) keeps the sockets curl names and the events
    it wants; `native/http-read` hands each to `curl_multi_socket_action` with no events
    (curl tests it), then `CURL_SOCKET_TIMEOUT` for due timers (a new transfer's start);
    the wait polls a copy of that table. Rejected: the socket callback alongside
    `curl_multi_perform` (7.81 `perform` does not report socket changes, so the table goes
    stale), `curl_multi_socket_all` (deprecated), `curl_multi_fdset` (skips descriptors
    >= FD_SETSIZE, which a long-running host can reach: every wait would then cost a full
    WAIT_SLICE_MS), a dlsym switch.
  - `CURLOPT_PROTOCOLS_STR`/`REDIR_PROTOCOLS_STR` (7.85) were ignored by older libcurl, so a
    web read followed a redirect to `ftp://`: `curl_easy` sets `CURLOPT_PROTOCOLS` (7.19.4,
    which curl also checks on every redirect; Odin's binding omits it, declared by number);
    web.odin's own redirect line went. Every other libcurl use is <= 7.62 (`curl_url_*`,
    `CURLU_DEFAULT_PORT`; share `CONNECT` 7.57, `multi_wait` 7.28, `XFERINFOFUNCTION`
    7.32); the binary links 26 curl symbols (`nm -D`); vendor:curl's newer declarations
    (`easy_header`, `ws_*`, `multi_waitfds`) are not linked when unused. README and
    package.sh state the minimum.
  - Test: web.janet, a redirect to `ftp://` fails as curl's disabled protocol (hung to the
    cell's deadline on 7.81 with the `_STR` options). Full suite green linked against libcurl
    7.81.0 (nixos-22.05 curl, src overridden) and 8.23.0 (`ldd`); bench hello/edit/multi
    turns unchanged against the previous build.

- Slice 49 — QA fixes for 45–48 (independent review; each reproduced first, each test fails
  with its fix reverted).
  - MCP servers start only where shell access is: `with-daemon` starts none unless its
    cell-options say `:mcp true` (was: all unless `:no-mcp`, so the in-process `tui --access
    read` and `generations activate` ran a project's `.mcp.json` command). Opting in: the
    launch and in-process `tui` when their access is `:shell`, and `serve` (a daemon started
    in a checkout runs its configured servers; only `:shell` sessions are offered the tools);
    `generations` never (tests/cli.janet: read launch, read tui, generations, shell launch,
    shell tui, by a marker file the server's command writes).
  - An MCP tool a provider would refuse is refused alone (`mcp.janet` `tool-declaration`):
    `inputSchema` not an object, a `type` other than `"object"` (none is taken as
    `"object"`, now sent explicitly), `properties` not an object, `required` not a list of
    strings, a description over 16 KB or an encoded schema over 64 KB (OMP has no caps; its
    largest built-in description is ~3 KB, schema ~2 KB). Name collisions (server `a` tool
    `b_c` and server `a_b` tool `c`) refuse only the later tool: servers start in name
    order and each server's tools are taken in name order, the first keeping the name,
    which is OMP's stable winner (`deduplicateMCPToolsByName`, smaller `server\0tool`
    wins). New lifecycle `refuse-contribution`: a starting cell leaves one contribution
    out; the loader reports it as a refusal with `:part` ("(the rest of the cell runs)" at
    startup and in `/extensions`), and `/mcp` lists it under its server's tools
    (tests/mcp.janet; the fixture server lists `$MCP_FIXTURE_TOOLS` when set).
  - Process groups end with the host: `spawn_grouped` records every group it starts
    (process.odin, a fixed table of 4096, claimed atomically) until `end_group` (kill the
    group, forget it, reap the leader) ends it, the one way run_command, jobs and helpers
    now end a group; `end_all_groups` (async-signal-safe) kills the rest on every exit:
    normal (main), SIGINT (`interrupt`), SIGTERM and SIGHUP (`terminate`, now installed by
    main for every host, kept ignored when started ignored, e.g. nohup) and a crash. Before,
    `omp serve` ended by a signal left its jobs (a background `sleep`) running
    (tests/cli.janet, for SIGTERM, SIGHUP and SIGINT).
  - A job's output is kept by bash's capture (`Capture`, now with an allocator and
    `capture_free`): within 256 KB, its start and end with "[output truncated: N bytes in L
    lines elided]" between (was: the newest 256 KB of a 1 MB ring, cut mid-line unmarked
    below 1 MB); `:dropped` and Janet's "[earlier output dropped]" are gone
    (tests/capabilities.janet).
  - Not changed: `run` still holds up to 64 MB per stream in host memory until the program
    exits (its output is data, kept whole or refused); no one-line improvement.
  - QA: full suite green; revert evidence per fix (cli.janet with-daemon reverted: "a
    read-only tui started a project MCP server", generations defaulting to MCP: "generations
    started ..."; mcp.janet reverted: the whole a_b server refused, validation alone
    reverted: the tool set differs; main/terminal/transport reverted: "a job outlived serve
    ended by SIGTERM" / SIGHUP / SIGINT; jobs reverted: "a job's cut output is marked").
- Slice 48 — names by responsibility (audit S12). Pure rename, no behavior change: module
  and public names said where code came from ("omp-", the whole product is OMP), and "cell"
  also meant an eval snippet and a provider declaration. In identifiers "cell" now means only
  an extension (lifecycle) cell (the eval guide, sent to the model, still says "cells", and
  so do some comments). Wire and on-disk names are unchanged (config keys, session format, tool
  names, CLI flags, the eval guide's functions, `omp/` host variables, `.omp` paths).
  - Modules (`git mv`): omp-config → config, omp-session → session, omp-tools →
    coding-tools (read write edit grep glob bash, hashline), omp-ast → ast, omp-web-search →
    web-search, omp-task → task, omp-ask → ask-tool (question.janet stays the contract),
    cell-api → worker-api; providers: providers (the registry), omp-catalog → catalog,
    cells/omp-catalog → catalog-data, cells/providers → standard-providers, omp-providers →
    custom-providers (models.yml); `agent/cells/` is gone. Tests: omp-config → config,
    omp-session → session, omp-tools → coding-tools, omp-task → task, omp-prompt →
    system-prompt, omp-oauth → oauth, omp-mcp-config → mcp-config, omp-catalog →
    model-catalog, cells → standard-providers (fixtures/omp-tool-schemas.json kept).
  - Symbols: `omp-` dropped (178 definitions, 171 public; 0 left), except where the bare
    name was generic or taken: tool runs are `run-<tool>` (run-read run-write run-edit
    run-glob run-grep run-bash run-ast-grep run-ast-edit run-lsp run-debug run-web-search
    run-task run-todo, spawn-task); omp-dirs → data-dirs, omp-agent-dir →
    current-agent-dir, omp-settings → load-settings, omp-models → load-models,
    omp-models-redacted → redacted-models, omp-profile → config-profile, omp-version →
    build-version, omp-apis → api-protocols, omp-api-options → api-protocol-options,
    omp-credential-name → provider-credential-name, omp-provider-declarations →
    custom-provider-declarations, omp-apply-providers → apply-custom-providers, omp-catalog
    → model-catalog, omp-session-id → new-session-id, omp-entry-id → new-entry-id,
    omp-session-file → find-session-file, omp-branch → session-branch, omp-leaf-id →
    session-leaf-id, omp-message/-blocks/-usage/-append → session-message/-blocks/-usage/
    -append, omp-new-writer → new-session-writer, omp-set-title → set-session-title,
    omp-user-messages → session-user-messages, omp-tree-rows → session-tree-rows,
    omp-context-path → session-path-of, open-omp-context → open-session-context,
    omp-api-names → protocol-api-names, omp-tool-spec(s) → coding-tool-spec(s), omp-tool →
    spec-worker-tool, omp-max-bytes/-lines → output-limit-bytes/-lines, omp-url-path? →
    web-page-path?, omp-grouped-paths → glob-grouped-paths, omp-base64 → base64-encode,
    omp-read-url/-file → read-from-url/-file, omp-providers (web search) →
    search-providers, omp-todo-phases → todo-phases-of, omp-install-id → installation-id,
    omp-budgets → anthropic-thinking-budgets. Cell-as-snippet: eval-cell →
    eval-in-session; provider-cells → standard-providers, catalog-cells → catalog-providers.
    Natives: native/omp-models → native/read-models (its refusals name it). Odin: CELL_API_FILE →
    WORKER_API_FILE, MAX_CELL_* → MAX_EVAL_*, start_cell/continue_cell/cell_result →
    start_eval/continue_eval/eval_result, CELL_KEYS/Cell_Key/bind_cell_keys/cell_key_held/
    cell_header/from_cell → SEARCH_KEYS/Search_Key/bind_search_keys/search_key_held/
    search_header/from_worker (credential-info's `:cell-header` → `:search-header`, read by
    nothing).
  - Done by a boundary-aware scripted substitution (Janet symbol characters; keywords and
    paths excluded), each new name checked unused beforehand; historical entries keep the
    old names.
  - QA: full suite green; tool-schema snapshot unchanged; bench `--only oneshot,edits`, new
    against the previous binary: all 87 request pairs identical (system, tools, per-tool
    sizes, messages), edits 28/28 identical files.
- Slice 47 — one job system: bash and task jobs in one Janet registry; output caps enforced
  as output is produced.
  - Jobs: `agent/jobs.janet` (new; the registry, wait and notice moved out of omp-task.janet)
    is the agent's one registry (OMP's AsyncJobManager: `bash`/`task` job types), its jobs of
    kind `:task` (a fiber runs the subagent, as before) or `:bash` (a cell's
    `(bash cmd :background true)`; the process is the host's, polled when the registry is
    read). One id space (`Name`, `Name-2`, `bash-1`), OMP's statuses (running completed
    failed cancelled), one delivery: a settled job reaches the model once, as the
    async-result notice at the next model request or in the `wait` report (`### bash-1
    [bash] — failed`, output then `[exit code N]`), or, for a bash job, to the cell that saw
    it end or cancelled it. `wait` sees both kinds as OMP's does (job-control.ts lists every
    job type; tools/wait.ts waits on any); bash jobs hold no turn (OMP's observe-only shell
    jobs) and outlive it with their session; task jobs keep the 1.5 s settle window, waves,
    :hold, reaping and worktree merge-back. Every agent has the registry (subagents' bash
    jobs notify too); `wait` is still offered only beside the background task tool, and now
    returns after OMP's top window (4 min) with what still runs instead of blocking forever
    (a server job would never settle).
  - Cells reach the registry through hosted operations every eval session serves
    (isolation.janet, over the agent's registry or its own): `job-start`, `job-wait id ms
    tail` (0 ms is the old job-status), `job-cancel`, `job-list` (both kinds: `{:job :kind
    :status :label}`). Permission verdicts unchanged (capability matrix: the four rows
    `ssssss++`/`uuuuuuuu` as before; `job-status` folded into job-wait); job-start is also
    refused natively. Odin keeps only the process lifecycle: `native/session-job id
    :start|:state|:output|:cancel` on the session's policy (main thread only); the five
    `job-*` capability ops, describe/tail/list formatting and job commands are gone.
    Differences: ids are strings (`{:job "bash-1"}`, was `{:job 1}`), states carry `:status`,
    list rows `:label` (was `:command`), unknown ids fail "no such job: X".
  - `run` captures stdout and stderr through pipes with bash's capture (one `Capture` in
    process.odin: eliding for bash, whole for run) and stops the program once a stream
    passes 64 MB (`yes`: refused in 0.6 s, host peak +160 MB; it used to fill memfds until
    the cell's deadline). run_command reads two streams (`.Separate`) and stops on a full
    sink (`Output_Limit`). `syntax` stops writing its tree once past 16 MB.
  - Tests: omp-task (a bash job and a task job in one wait report; a failed and a running
    bash job; a bash job's notice at the next request, a running one holding no turn and
    outliving it; a cancelled one delivered); capabilities (`:status`, delivery on
    observation, `run` whole streams and the flood stopped promptly with bounded memory);
    ast (a tree under and over the cap); matrix and trust with the hosted names.
  - QA: full suite green; bench `--only subagents,tasks --reps 5`: 15/15 correct,
    subagents 3 parent requests each.
  - Measured: Odin +172 −171 (net +1: jobs.odin −64, session.odin +46, process.odin +30);
    agent Janet +339 −197 (jobs.janet 279 incl. the moved ~140); tests +71 −12. Capability
    ops 20 → 15; hosted by every session +4 (job-*); host natives +1 (`native/session-job`).
- Slice 46 — MCP servers are cells; their tools reach the model through the one tool table.
  - Each enabled server of the MCP config files is the cell `:mcp:<server>` (`mcp.janet`
    `mcp-cell`), the loader's last origin (`load-cells` option `:mcp`, passed by
    `with-daemon`). Its `:start` opens the server and lists its tools, each contributed with
    `contribute-tool` as OMP's model tool `mcp__<server>_<tool>` (`mcp-tool-name`:
    lowercase, runs outside a-z0-9 to `_`, server prefix stripped, 64-char cap; over-long
    names hash with sha256, not Bun's hash), the server's description (else "MCP tool from
    <server>") and its inputSchema without a top-level `$schema`. Stopping unwinds the
    tools; a server that does not open is a refusal of its cell only (reported at startup
    and in `/extensions`). `/reload` (`reload-cells`) re-reads the files (`mcp-reread`,
    closing every connection) and lists every server again.
  - One call path: the tool's `:worker` source is `(tool/mcp server tool args)`
    (cell-api), i.e. eval's `mcp-call`, the hosted `mcp-call`; so the native gate (hosted
    only with `:shell`, refused for an untrusted turn), the server's call/startup timeouts,
    cancellation and native template expansion are unchanged. A model call's result is
    mcp-call's value: its text, else JSON of the structured content or blocks (OMP
    renders text plus a fenced JSON block, and images inline). Eval's `mcp-list`,
    `mcp-call`, `mcp-reload` and `server/tool` namespaces stay as documented (system
    prompt bytes unchanged).
  - Generic tool fields (lifecycle `tool-fields`): `:schema` (a JSON schema the callee
    checks, sent as is, arguments passed unchecked) instead of `:params`; `:timeout` for a
    `:worker` tool; `:hosted OP`, offered only to sessions hosting OP (assembly
    `cell-tools`); a contributed tool records its `:cell`. `/mcp` (`mcp-report`) lists each
    configured server with its cell's tools, its refusal, or disabled/invalid.
  - Behavior changes: servers are opened when cells load (OMP's startup behavior), so a
    launch waits for each server's handshake (at most its `startupTimeoutMs`) and a
    project's `.mcp.json` command runs at startup even for a non-`:shell` launch (before,
    only on a `:shell` session's first MCP call); eval namespaces mount at the first eval
    after the cells listed. Model tools follow the listing at load and `/reload`, not a
    server's `tools/list_changed` (eval's listing still does). Credentials of a server
    added after startup are not bound until restart.
  - Tests (`tests/mcp.janet`): OMP's names; a server's tool in the first request with the
    derived schema; a model call reaching the server (`{"sum":5}`); an untrusted turn's
    call refused; a `:write` session not offered the tools; `/mcp` rows (tools, refused,
    disabled); server removed + `/reload` → tool gone from the next request ("unknown
    tool"); restored + `/reload` → back. The `:hosted` filter test fails with it reverted.
    `tests/fixtures/omp-tool-schemas.json` unchanged (sessions without MCP servers send
    the same tool bytes).
  - QA: full suite green (a first run's `subagents.janet` failure under concurrent load
    did not recur alone or in a second full run).
  - Measured: agent/ +131 −29 (mcp.janet +83: names, cell, sources, report, reread);
    tests +76 −1; CELLS.md +15. Concepts: MCP tools join the one tool table and lifecycle
    (no separate model path); added `:schema`/`:timeout`/`:hosted` tool fields, the MCP
    origin, `tool/mcp`; the daemon's own /mcp config listing replaced by the registry-derived
    report.

  Integration fix: a launch without shell access starts no MCP server (`with-daemon`
  `:no-mcp`), since a project's .mcp.json runs a command and only `:shell` may; before
  slice 46 servers started on a `:shell` session's first use (tests/cli.janet, which fails
  with the gate removed). `serve` still starts the configured servers; sessions without
  `:shell` are not offered their tools.
- Slice 45 — the daemon protocol declared once (audit S10). `agent/protocol.janet` (in
  MODULES and the client's files, with contracts.janet) declares every request kind
  (`daemon-requests`: doc, contract fields, the replies that end it, the events before) and
  every message the daemon sends (`daemon-messages`). From it: the daemon decodes each
  request (`protocol-decode`; malformed: `{"type":"error"}` with the contract's message:
  `missing field X`, `invalid field X`, `unknown or null field X`, `unknown request type X`,
  `expected object`, or a field's own message, kept as before for session, access, steps,
  context-budget, untrusted) and dispatches the decoded request through `daemon-handlers`
  (one handler per kind; the `case` and its ad hoc asserts are gone; only state-dependent
  checks stay, a new session's cwd and model); `send` checks every outgoing message against
  its kind; the line client reads until one of the kind's `:replies` or an error (was: done
  for prompts, else the first message); README.md's "Daemon protocol" section is
  `(protocol-doc)`, replacing the 44-line prose header of daemon.janet. One session-name
  check (`session-name?`, was three pegs: daemon, client, TUI), the client's `--access` and
  `--session` checks are the protocol's fields (`contract-check`, new in contracts.janet:
  one field's check, which `contract-decode` uses; a check may raise its own message), the
  turn defaults are `prompt-defaults`, and answers are built by one `answer-request`
  (client, TUI; was four literals and `ask-answer-request`). Wire format unchanged.
  Behavior changes, malformed requests only: unknown fields are refused; `cancel` with a
  bad session name is an error (was `cancelled: false`); an `answer` without a string id,
  or with non-list `more`/`notes`, is an error (was answer-refused); `--access` errors say
  `access must be ...` (was `--access must be ...`).
  - Tests: `tests/protocol.janet` (handlers = declared kinds, replies/events declared; one
    valid request of each kind ends with a declared reply after only declared events; for
    every kind an unknown field, each missing required field and each typed field with a
    wrong value get the declared error; the fields' own messages; README section = doc;
    `answer-request` forms decode as requests).
  - QA: full suite green; `omp serve` + `omp ask` (turn, /session, sessions, refusals),
    raw malformed requests on the socket, `omp tui --socket` under a pty (turn, state,
    /sessions picker) and `omp -p --mode json` against the fixture model server.
  - Measured: agent/ existing files +148 −184 (daemon.janet −41), protocol.janet +167
    (declarations with docs and the renderer), main.odin +3 −1, tests +107, README +109
    (generated). Concepts removed: the prose protocol header, the dispatch `case`, 5 ad hoc
    request asserts, 2 duplicate session-name pegs, the client's own access/session checks
    and turn defaults, 4 hand-built answer literals; added: one protocol declaration module.
- Slice 44 — QA fixes for slices 40–43 (independent review: no secret or approval reachable).
  `worktree-dir` is granted only to `:shell` sessions (a `:read` session could realpath any
  host path through it; tests/subagents.janet). Origins are ASCII-lowercased and a non-ASCII
  host matches no binding (Unicode folding mapped `kagİ.com` onto `kagi.com` while curl would
  resolve the IDN name; tests/transport.janet). Header names must be RFC 9110 tokens, so
  `Cookie ` or `X-Api-Key\t` cannot pass the reserved/credential checks (tests/transport.janet).
  Each test fails with its fix reverted. Open nits: `run` buffers output in memory until exit
  (64 MB checked after), `syntax` builds its JSON before the 16 MB cap.
- Slice 43 — one subagent spawn path; settings declared once by their owner (audit S7, S8).
  - Spawn: one host handler, `assembly.janet` `spawn-handler` (the hosted op `rlm-spawn`),
    with an async mode: synchronous children run in the pool within the cell's time; async
    ones (`(request "rlm-spawn" tasks "async")`) become jobs as before (own cancel under
    the parent's, `:task-seconds`, `wake: all` waves). `task-spawn-handler` and the
    `task-spawn` op are gone. One worker function: `rlm-spawn` (documented eval API) takes
    `:async true`; it owns worktree checkout, refused-task cleanup and, synchronously, the
    row's `:worktree`/`:diff`; async rows carry `:checkout` to their job, merged on
    delivery as before. `tool/task-spawn` is `(omp-task-spawn args {:spawn |(rlm-spawn $ :async true)})`;
    its duplicated checkout/cleanup is gone. Behavior unchanged (task tool sync/async, the
    wait settle window, isolation and merge-back, notices).
  - Settings: `contracts.janet` `settings-section owner prefix rows`, rows `[path check
    default doc]` with OMP's camelCase paths; `settings-read` (the one reader, over
    `setting`, which moved there from omp-config, since omp-config also runs in the host's
    startup scratch env without contracts) gives an owner its values keyed by the path
    after its prefix in kebab case, an unset or refused value being the default. Owners:
    compaction (10 keys; `compaction-defaults` derives from the section, the mapping table
    is gone), web search (13 keys incl. `web_search.enabled`; options are the section plus
    the environment's, keys renamed accordingly, e.g. `:model-roles-web`,
    `:searxng-endpoint`; the mapping table and the nested `:searxng` are gone),
    extensions (`extensions`, `disabledExtensions`, `enabledExtensions`, `cells`), model
    (`modelRoles.default`, `defaultThinkingLevel`, default derived from `default-thinking`;
    omp-catalog), TUI (`theme.dark`/`theme.light`), session (`edit.mode`, daemon). No ad
    hoc `setting` read is left outside contracts and the generic `/settings KEY`/`config get`.
  - `/settings` lists the set values as before plus every declared key not set
    (`KEY = default  (default)`); a value its check refuses is marked
    `(invalid; the default D applies)`; `/settings KEY` of an unset declared key gives its
    default and doc. Behavior change only for refused values (e.g. `compaction.reserveTokens:
    "x"` used to reach arithmetic; now the default applies; `cells.<id>` written as a flat
    dotted top-level key is no longer read).
  - Tests: `tests/commands.janet` (every one of the 32 keys read before appears in
    `/settings`; default, invalid and doc rows); `tests/omp-task.janet` (background isolated
    task: change applied on delivery, worktree removed; a refused isolated task's worktree
    removed); web-search tests on the new option keys and declared defaults.
  - QA: full suite green; bench `--only subagents --reps 5`: 5/5 correct, 3 parent requests each.
  - Measured: agent/ +214 −145 (spawn: assembly+cell-api +49 −61; settings: +165 −84,
    of which ~45 are the 32 declared rows with docs); tests +63 −28. Concepts removed: 1
    host handler and hosted op, 1 worker spawn copy, 2 key-mapping tables, the hand-kept
    compaction defaults, ~11 ad hoc setting reads; added: `:async` on rlm-spawn, one
    settings-section contract (declare, read, list).

- Slice 42 — git worktrees and the edit tool's syntax rules move to Janet (audit R8, R10).
  - Worktrees: `worktree.odin` and its five OPS rows are gone. `agent/worktree.janet`
    (`git-worktree-create/list/diff/merge/remove`) runs in the session's worker over a new
    generic capability `run` (argv, env changes, dir, stdin → status, stdout, stderr; the
    `run_command` loop, so its process group dies with the cell), with bash's gate exactly
    (:shell, refused for untrusted turns). Every worktree op already needed :shell, and a
    :shell cell can run git itself, so native code gave no extra guarantee. git still gets
    GIT_TERMINAL_PROMPT=0 and no inherited GIT_INDEX_FILE (snapshots use a scratch index);
    the store layout, records, session scoping, legacy `prime-agent/worktree/` branches and
    every reply are unchanged (differential run against the old binary: 35 operations incl.
    carry of binary/symlink/untracked/deleted files, renames, dry/patch/three-way/conflict/
    branch/legacy merges, missing checkouts and every refusal: identical output). Where the
    store is comes from a hosted `worktree-dir` (host Janet: realpath and sha256 key), granted
    by the assembly when it has `:worktrees`; `:worktrees`/`:worktree-session` left the
    native policy. Changes: an untrusted turn's refusal names `run` (was `worktree-create`);
    a bad worktree session name fails the worktree call, not the session; a checkout left
    without its record (a create stopped at its cell's deadline, which used to get a native
    30 s cleanup) is removed by the next create of that name; a merge's patch crosses the
    cell request limit (8 MB); each op starts a few more short processes (sh for the store's
    files, mktemp/rm for the scratch index).
  - Syntax: the native `syntax` op returns the parse tree near the asked lines (JSON: root,
    nodes meeting the lines and their children, without anonymous tokens; kind, flags, child
    field names, byte and point spans) instead of answers. The block rules (doc comments,
    Rust outer attributes, statement-sequence stop, named-descendant climb, error refusal) and
    preview boundaries are `omp-syntax-blocks`/`omp-syntax-bounds` in `omp-tools.janet`;
    the 4 MB preview cap moved with them. Grammars still load only in the host. Checked
    against the old op on 215 files in 9 languages (every line's block and 1720 random
    windows): byte-identical; parse dominates (3300-line file: 18 → 22 ms per query).
  - Bench `block-op` (26/28 hashline in slices 36/38) is not a regression: it needs the
    python grammar, and those runs had no OMP_GRAMMAR_PATH. With it: 28/28 before and after.
  - Tests: capability matrix (worktree rows → `run`), trust (`run`), worktree (handlers,
    session-name refusal per call), ast (helpers over the Janet functions; expectations
    unchanged). QA: full suite green; bench `--only edits --reps 2` 28/28 + 28/28, edits.md,
    workspaces and all 169 model requests identical to before.
  - Measured: Odin 11560 → 10995 (−565); agent Janet +453 (worktree.janet 291, omp-tools
    +162). Native ops 25 → 21 (−5 worktree, +1 `run`); hosted +1 (`worktree-dir`); host and
    worker natives unchanged; tree-sitter bindings −7 +1.
- Slice 41 — `ask` is a hosted operation; isolated evaluation is a session (audit R7, R11).
  - `ask`: the question schema (parse, normalize, check a reply, settle, the clients' line
    syntax) is `agent/question.janet` (in MODULES and the client's files), replacing
    question.odin (571 lines) and the natives `ask-parse`/`ask-check`. `ask` grants no
    permission and holds no secret, so it is no longer a native op: every eval session
    hosts it (`isolation.janet` `open-eval-session`), the handler parses the cell's
    question in the host and asks through the session's `:ask` (the daemon's
    `ask-client`, now taking and returning Janet values) or settles `no_user`. Native
    confirmation stays only for the digest-pinned approvals (checkpoint restore through
    `Asking`, which lost `kind`, and `native/confirm` for generations); a session's
    `{:question}` is always a confirmation (`:kind` is gone). Deadline rule: a policy's
    `:human-hosted` names (only `ask`) wait for the human, so, like confirmations, they
    count toward the cell's 16 questions and their time is given back to the cell (up to
    15 min, one credit for both); other hosted operations still run on the cell's clock.
    Untrusted turns: refused natively as before (hosted, not in `:untrusted-hosted`).
    Checked: 13,661 generated cases (questions valid and malformed, replies, typed lines)
    give identical results under the previous binary's natives and the Janet module.
    Differences: none known except case folding of a typed choice label is ASCII-only
    (was Unicode simple folding); and a cell in file mode (tests) now reaches a given
    `:ask` (before, only `serve`-kind hosts routed questions; real verbs are unchanged).
  - Isolation: `native/isolate`, `omp --worker`, its stdin-file framing, the `isolate`
    image kind and its embedded section are gone. `isolated-eval` (generation validation)
    opens a session with no root, web or hosted operation (so no capability, not even
    `ask`) and `{:cpu 5 :memory-mb 512}`, runs one cell with the 10 s wall clock, closes
    it. `native/session-open` takes `:cpu` (default 3600 s, at most that); session workers
    already had RLIMIT_FSIZE 0, CORE 0 and no environment. Worker images now have one kind
    (`worker_image files`, `omp --image file...`). Differences for a candidate: a write to
    the raw `stdout` file fails the cell ("cell wrote to the session channel"; `print`
    is captured as before) and a resource kill reads "session worker ended (crash or
    resource limit)" instead of "CPU limit exceeded"/"output limit exceeded".
  - Tests: `capability-matrix.janet` unchanged but the `ask` row (arity nil: hosted, still
    `++++++++`/`uuuuuuuu`). `questions.janet`: the line-syntax and reply checks ported to
    the Janet functions; new schema refusals (31 malformed shapes, every message), the
    normalized form, settlements, malformed `cap/call "ask"` payloads, and the deadline
    rule (a 1 s cell waits 1.5 s for an answer and completes; a 1.5 s non-human hosted
    call times it out). `isolation.janet`: capabilities refused (`lines`, `fetch`, `ask`,
    a hosted name), the CPU limit ends a spin (and the default 5 s one within 4–9 s),
    printed output capped at 64 KB, forged frames still fail.
  - QA: full suite green; `package.sh` (reproducible image, smoke from the embedded image).
  - Measured: Odin 11560 → 10764 (+156 −952); agent +329 −66 (`question.janet` 270);
    tests +129 −40. Native ABI 49 → 46 (−isolate, −ask-parse, −ask-check; worker
    `cap/call` unchanged). Concepts removed: a second worker mode and framing, an image
    kind, the native question schema and the ask op, the confirm/ask kind; added: the
    `:human-hosted` policy list.
- Slice 40 — one credential-injecting request builder, one binding table, one credential
  fact native; provider auth shaping moved to Janet (audit R4, R6).
  - One builder: `transport.odin` `request_headers` is the one header policy and the one
    place a secret enters a request, used by `native/http-open` (models, MCP), a cell's web
    request (`web.odin`) and OAuth token grants (`oauth.odin` `token_post`). The two copies
    disagreed (web refused `cookie`, the transport did not); the stricter applies
    everywhere: unsafe names/values, `RESERVED_HEADERS`, `proxy-*` and `cookie` refused,
    and no header may override the credential's. `curl_easy` is the one easy-handle setup
    (headers, method, body too); `Buffered`/`collect_buffered` the one blocking body sink.
  - One binding table: `credentials.odin` `bindings` holds each credential's origins, its
    one header, its cell header and its secret (the `secrets` and `credential_headers`
    maps are gone). `web_search.odin` is folded in as `CELL_KEYS` (entries a cell's web
    request may carry, each in its fixed header); "web-key" is `cell_key_held`.
  - One fact native: `(native/credential-info name &opt url)` replaces `omp-credentials`,
    `credential-bound?`, `credential-available?` and `claude-code-user-id`: `:available
    :origins :header :cell-header :bound` (url), an OMP key's `:source :kind :row :store
    :gaps`, a login's `:expires :account`, a Codex token's `:claims` (allowlisted
    `chatgpt_account_id`, `chatgpt_data_residency`, `chatgpt_compute_residency`, no
    control bytes). Never a token, refresh token, key or signature. Janet's
    `credential-info` (providers.janet) wraps it; `omp-apply-providers` asks it per
    provider (`info-of` replaces it in tests).
  - To Janet (no secret needed): Claude Code's cch attestation (`anthropic.janet`
    `attest-cch`, through a shape's `:encode`), `metadata.user_id`
    (`claude-code-user-id` from `:account`), the Codex account/residency headers (Codex
    dialect from `:claims`; residency yields to the provider's configured header, as OMP's
    `!headers.has`). `native/digest :sha256|:sha1|:xxh64 bytes &opt seed` replaces
    `native/sha256` and `native/uuid-v5` (now Janet, `openai-responses.janet` `uuid-v5`).
    Kept native: refresh, lease, compare-and-set write, PKCE, the token-endpoint table.
  - Behavior notes: refusal texts unified ("unsafe credential header: NAME" for a bad
    prefix or secret, also in the transport); `cookie` refused in transport requests (MCP
    already refused it in config); the Codex identity headers go with the Codex dialect
    only (were added to any request carrying a Codex token); an unbound `SEARXNG_TOKEN`
    is now scrubbed from the environment too (still "not bound to origin").
  - Tests: `tests/omp-oauth.janet` and `tests/codex.janet` dump every fact Janet can reach
    for the fixture logins and token variables (with and without URLs) and grep for each
    fixture token, refresh token, JWT part and signature; the cch is recomputed from the
    body received; `tests/omp-config.janet` reads OMP keys and gaps per provider, the
    host/agent agreement through `:store`.
  - QA: full suite green. Raw request capture (anthropic OAuth with startup refresh, Codex
    token variable, Codex login 401 → recovery refresh → retry, six web search keys from a
    cell), old vs new binary: request lines, header sets and bodies byte-identical
    (cch 555b3/968c4 both); header order differs only where the Codex identity headers now
    sit among Janet's headers and where a search key now goes first, like every credential.
  - Measured: Odin 11560 → 11494 (+392 −458); agent Janet +112 −43; tests +89 −65; native
    ABI 49 → 45 (−6: omp-credentials, credential-bound?, credential-available?,
    claude-code-user-id, sha256, uuid-v5; +2: credential-info, digest).
- Slice 39 — QA fixes to the consolidation (slices 34–38). Each found failing first.
  - Host-owned cell ids: an approved generation declaring `{:id :core}` was activated
    through `replace-cell`, which stopped the daemon's core cell (then /help: "no command
    /help"). `lifecycle.janet` `declare-cell` takes `:host true` (only `new-daemon` passes
    it) and records the id in `(runtime :host)`; any other declaration of that id, and any
    `replace-cell` of it, is refused ("cell id :core is owned by the host") before
    anything stops, so every origin (generations, extension dirs, `-e`, /reload) gets the
    same rule from the one lifecycle. Tests: `tests/commands.janet` (a validated, approved
    `:core` generation is refused on activate; /help still answers), `tests/lifecycle.janet`.
  - Checkpoint limits: the walker's entry cap is now `Tree_Walk.max_visited` (0: none).
    The listing walks (walk, search, ast files) set MAX_VISITED (200,000, counting every
    entry visited, ignored ones too, but nothing under a directory not entered); captures
    set none and have only their own limits again (20,000 files, 256 MB, the deadline,
    depth, ignore budgets). The deadline is checked before every entry for every walk
    (was every 256), as the old capture did, so a capture no longer hashes on (up to
    256 MB) past it. Ignored directories were and are not entered by captures. Walk
    order: names sorted per directory, depth first. Tests (`tests/checkpoints.janet`):
    a root with 200,001 ignored files checkpoints and restores; 200 × 1 MB files under a
    0.1 s cell stores no checkpoint.
  - Key copies in old checkpoint stores: before slice 34 a capture copied a link to the
    approval key, agent.db or a literal-key models.yml into `objects/`. A restore now
    refuses, before asking, a checkpoint whose change set would write content equal to a
    guarded file's (sha256 of the key in memory and of each credential file read natively
    at its path, `store.odin` `guarded_digests`; never handed to Janet): "cannot restore
    PATH: the checkpoint holds a copy of a guarded key file ...". Objects are read only by
    restore, after this check. One-time cleanup for stores written by earlier builds:
    `for f in ~/.config/omp/approval.key <agent dir or $XDG_DATA_HOME/omp>/agent.db
    <agent dir>/models.yml; do rm -f "$OMP_DATA/checkpoints/objects/$(sha256sum < "$f" | cut -d' ' -f1)"; done`
    (a checkpoint naming a removed object then fails "object is missing"), or remove
    `$OMP_DATA/checkpoints` whole. Test: `tests/approval-key.janet` (a captured copy of
    the key is not written back once the file is gone; nothing else is restored).
  - `omp generations`: cells load only for verbs that run them. `daemon.janet`
    `generation-verbs` declares /generations' verbs (`:cells true` for activate and
    rollback) and derives the command's `:subcommands` and argument hint; `cli.janet`
    passes `false` cell options to `with-daemon` (no `load-cells`) for the others. So
    list, show, diff, evaluate, approve and prune answer even when an active generation's
    `:start` hangs. Test: `tests/cli.janet` (a generation hanging on its configured
    setting; list/show/diff/prune exit 0 under `timeout 20`).
  - Stale text: `ask`'s docstring (no terminal under run/chat), compaction's "JDN-logged
    context", the daemon's "durable log" (now the OMP session file), the gaps entry about
    the docstring.
  - QA: full suite green (the checkpoint deadline test 4 runs in a row).
  - Measured: Odin +56 −10 (mostly comments and `guarded_digests`), agent +52 −28, tests +88.

- Slice 38 — one file API, one command runner, one terminal mode owner (audit R2, R9).
  - Files: `fs-read`/`fs-find`/`fs-grep`/`fs-edit` (agent/cell-api.janet) are Janet over the
    coding tools' capabilities (`lines`, `walk`, `search`, `write`). The native `read`,
    `find`, `grep` and `edit` ops are gone, and so are their code (`Search`, `grep_file`,
    `search_entry`, `read_lines`, `edit_file`, the os.match globs) and their `OPS` rows.
    `fs-*` stay the worker's public names: the eval guide (system prompt bytes), CELLS.md,
    the example cell and the Rust-parity bench all document them; `tool/*` remain OMP's tools.
    Checked against the previous binary on a fixture tree (ranges, CRLF, a 300 KB line,
    the 256 KB read cap, the 1000-match and 2000-file caps with their notes, hidden files,
    the 500-byte row cut, edit errors, overlapping text): identical replies except as
    listed. Changes: a glob with "/" matches the path under `:path` (was: under the root;
    the same when `:path` is the root), as `tool/grep`/`tool/glob` do; a file named
    directly as `fs-grep`'s path is searched even if binary; `fs-edit` reads at most 32 MB
    (was 64), and its refusals name `write` (an untrusted turn: "refused for an untrusted
    turn: write"; a read-only session reports a missing text before the refusal).
  - Processes: process.odin owns the host's processes. `run_command` is the one "spawn,
    wait, capture" loop, used by a cell's `bash` (run_shell), `git` (worktree.odin) and
    models.yml `!command`s (omp_data.odin), each with its own loop before. `spawn_grouped`,
    `spawn_shell`, `spawn_worker`, `cloexec_pipe` and `Capture` moved there from
    capabilities.odin; `spawn_grouped` always runs /bin/sh (every caller did). Behavior
    notes: a `!command` now stops on Ctrl-C like the others, and returns once the command
    exits even if a descendant keeps its stdout open; git's exit status for a signal is
    `-signal` (was -1; callers test only 0 and 127).
  - Terminal: `terminal_mode` (terminal.odin) is the one place termios modes are made
    (the TUI's raw and raw-with-signals, a line, a quiet line), and `read_line` the one
    line reader, used by `terminal_line` (approvals and questions on /dev/tty) and the
    API-key login (`read_secret_line` is gone). The key prompt now also sets line mode
    (canonical, Ctrl-C), not only echo off.
  - `native/ast-syntax` is gone; tests/ast.janet asks a session cell's `syntax` op.
  - Tests: capability matrix without read/find/grep/edit, every other row unchanged;
    `tests/capabilities.janet` adds walk order, name-at-any-depth and path-under-:path
    globs, a grep with a glob and CR stripping; trust test expects `write` for `fs-edit`.
  - QA: full suite green; bench `--only tasks,edits --reps 2`: all correct (replace 28/28,
    hashline 26/28, `block-op` unchanged as before), system 11468 and tools 20861 bytes;
    `rust` suite (the fs-* eval cells: read, grep, edit, multi, concurrency): all correct.
  - Measured: Odin 11815 → 11626 lines (+328 −517); Janet agent +69 −19 (fs-* moved from
    four native requests to Janet), tests +13 −10. Concepts removed: 4 native ops and the
    second walker visitor with its glob dialect, 2 command loops, 2 termios setups, 1
    native. Added: `run_command` (with `Piped`/`Run_End`), `terminal_mode`, `read_line`.
- Slice 37 — the Prime-era stack retired: migrate once, then remove (user decision).
  - `omp migrate [--apply] [RUST-SESSION ...]` (`agent/migrate.janet`, one deletable module;
    `agent/import.janet` folded into it): a dry run by default (each source checked and
    counted by replaying it into memory, nothing written), `--apply` writes. Native JDN logs
    (`$OMP_DATA/sessions/*.jdn`) become new OMP sessions of the directory it runs in; Rust
    sessions named on the command line (file or id, as `import` took them; not searched for,
    since Rust's JSONL is OMP's v3 shape and its default dir is OMP's own) become sessions of
    their recorded cwd when it exists here. Every record is replayed through the context API
    into `open-omp-context`, so the OMP session writer is the only serializer. Originals are
    untouched; `$OMP_DATA/migrated.json` records source → session, and a recorded source
    whose session still exists is skipped. `providers.jdn` becomes `models.yml` only when
    every entry maps without loss (protocol, endpoint, credential as `apiKey: NAME`, headers,
    reasoning/context/max-output/cost) and no models file exists; otherwise it prints the
    YAML that converts and why each other entry does not.
  - Removed: `run`/`chat` and their parsers, `import`, `providers.jdn` loading, the JDN
    context log (`context.janet` persist/replay/`open-context`, `assembly` `:log`, the daemon's
    `.jdn` branches and `:sessions-dir`), `agent/catalog.janet` and the `prime-inference` cell
    with its three shapes, `LOCAL_BINDINGS`/`PRIME_API_KEY`, and the native terminal question
    path only run/chat used (`questions_to_terminal`, `ask_terminal`, the `Asking`
    on-terminal fields, `:can-ask` in assembly).
  - One base: `cli.janet` `with-daemon` builds every daemon (launch, `serve`, `tui`,
    `generations`) from OMP's registry (catalog + models.yml), OMP sessions and the user's
    extension cells. So `serve`/`tui` now get models.yml providers and user cells (they had
    neither), and `--no-session` keeps settings (it used to drop config.yml). A daemon
    session named by an OMP session id (exact, not a prefix) continues it; any other name
    starts a new OMP session of the request's cwd. The guard for file-only commands is
    `need-saved-session` (only `--no-session` lacks a file); `/settings` no longer needs one.
  - One verb table: `cli.janet` `verbs` (name, kind, usage, run) drives dispatch and
    `--help`; main.odin `VERB_KINDS` restates only the client and plain verbs the host needs
    before Janet loads (replacing CLIENT_COMMANDS and NON_SESSION_COMMANDS), and
    `tests/cli.janet` checks the two agree.
  - Tests: run/chat/providers.jdn users moved to the launch path (`-p`, `-c`, `--tools eval`)
    and models.yml (`tests/support.janet` `write-models-yml`); JDN-log assertions now hold on
    the OMP session file (history, compaction, subagents, todo, tui, questions). Deleted with
    their features: the chat loop and the two terminal-question (pty) tests. New
    `tests/migrate.janet`: Rust → OMP and JDN → OMP (same model context after the OMP round
    trip; every JDN record kind; torn last line; corrupt logs refused), providers.jdn
    lossless/lossy, dry run writes nothing, apply, originals byte-identical, re-run skips and
    writes nothing, and `omp -r <migrated id> -p` continues the migrated session. `serve`
    now loads a user cell (`tests/cli.janet`).
  - QA: full suite green; bench `omp --only startup,oneshot,tasks` all correct (system 11468,
    tools 20861 bytes, as in slice 35); `bench rust --port` (now `--tools eval` on the launch
    path and `ask` on `serve`) all correct; package.sh smoke passes on models.yml; manual
    migrate of a JDN log, a Rust fixture and providers.jdn: dry run, apply, re-run (all
    skipped), originals unchanged, both sessions resumed with `omp -r ID -p hi`.
  - Measured (`git diff HEAD`): agent/ without migrate.janet +236 −438 (−202); Odin +26 −138
    (−112); migrate.janet 555 lines (import.janet was 365); tests +385 −339. Concepts
    removed: 2 commands, 2 persistence formats (JDN log, providers.jdn), 1 provider, 2
    host-side verb lists, the terminal question path, `:sessions-dir`, `:can-ask` in
    assembly, the separate import command; added: `migrate` (deletable) and `with-daemon`.

- Slice 36 — one cell loader, one replace-with-fallback, one command registry.
  - Loader (`user-cells.janet` `load-cells`/`unload-cells`/`reload-cells`, state
    `(runtime :loaded)`): approved generations (`generations.janet` `generation-sources`) are
    an origin before the extension directories. `restore-active`, `switch-to` and the
    loader's own `dependency-order` are gone; ordering is `lifecycle.janet` `start-order`.
    "Replace a cell, keep the previous one if the new fails" is `lifecycle.janet`
    `replace-cell`, used by `/reload` and by generation activate/rollback.
  - Fix, confirmed: `restore-active` and activation started a generation's cell with no
    settings, so `cells.<id>` in config.yml never applied and a required setting refused it.
    The runtime's `:settings-of` now gives every start (dependencies too) its configured
    settings. Test in `tests/generations.janet`.
  - Commands: the daemon's commands are the `:core` cell (`daemon.janet` `core-cell`),
    registered through `contribute-command` when the daemon is made, before any cell
    loads. `reserved-commands`, the separate built-in list and the
    `all-commands`/`cell-command` adapter are gone. Every command runs as
    `(fn [arg info] reply)`; a reply is text or `{:text :prompt :actions}`. `/help`, the
    `commands` request (TUI completion) and dispatch read the one registry, in
    registration order. `omp generations ...` runs `/generations` through `daemon-command`
    on the terminal (`:local`), so approval still asks natively and is still refused for
    socket clients. CLI differences: the text is the command's, and an unknown verb exits 1
    with its usage (was 2). A declined approval exits 0 with "Declined ID." (was 1).
  - Found and fixed on the way: `omp` launch built its runtime on a different registry than
    the session's, so cell `:providers` never reached it (`base-config` now takes the
    registry).
  - Not done (S9): moving built-in session hooks onto `around` in a per-session scope.
    Hooks already compose through one primitive (`wrap-hooks`). The runtime is shared by
    every session, so per-session hooks there would need per-session scoping, which is
    more concept, not less. Left as is.
  - Tests: generation settings on activate, restore and reload, including a refused
    contract. A cell command shows in `/help`, the `commands` listing and TUI completion,
    disappears on `/reload` (and then goes to the model), and comes back. `omp -p /help`
    lists a project cell's command with its cell and refuses a cell taking `/help` (this
    caught a launch regression during the slice). Full suite green.
  - Measured: `agent/` +329 −269 lines (net +60, of which ~+42 comments; code +233 −215).
    Mechanisms removed: 9 (reserved-commands, the built-in command list, the all-commands
    and cell-command adapters, dependency-order, switch-to, restore-active, the CLI
    generations implementation, the runtime-optional branches). Added: 3 (`replace-cell`,
    `:settings-of`, registration `:serial`).

- Slice 35 — one worker-tool primitive and one built-in tool table (audit S1). A model tool
  reached the sandboxed worker through six encoders of a call into worker source
  (omp-tools/cell-call, omp-cell-tool, lsp-tool, debug-tool with its own `literal`,
  omp-web-search-tool with quoted dyns, lifecycle's worker-program via JSON), and the
  built-in tools were declared in eight places, `agent/omp-ast.janet` putting its two into
  `omp-tool-specs`/`omp-tool-names` from outside.
  - `agent/worker-tool.janet` (new, after lifecycle in MODULES) is the one way the host calls
    into a session's worker: `(worker-tool spec evaluate :attachment a)`, spec
    `{:name :description :params, :fn | :worker, :timeout n|fn, :dyns, :blocks}`; one value
    encoder (arrays/tables, so a value reads back as itself) behind both a tool call
    `(f :field value ...)` and `worker-program` (cells' :worker tools and commands). The read
    envelope (`tool-envelope`, unwrap) moved there as `:blocks`. A cell's :worker tool is the
    same spec (assembly `cell-tools`).
  - Each module now declares its tool as data: `omp-tool` (core six and ast, edit mode),
    `omp-todo-tool`, `omp-ask-tool`, `lsp-tool`, `debug-tool` (specs), `omp-task-tool`,
    `omp-web-search-tool` (functions of their options). `omp-tool-specs` is immutable;
    `omp-ast-tool-specs` is omp-ast's own; `omp-run-tool`, `omp-tools`, `omp-cell-tool`,
    `omp-tool-names` and dap's `literal` are gone; cell-api `tool-call` takes the spec.
  - `assembly.janet` `builtin-tools`: every built-in tool once, with its condition (OMP
    tools, ast grammars, ask/can-ask, task depth and async, wait with jobs, web and
    `web_search.enabled`, lsp/dap handlers, the proposal store); `session-tools` derives the
    session's tools and applies `--tools`/`--no-tools`. `/tools` and the prompt's Tool
    Inventory already derive from the session's tools. The eval guide's static list of tool
    names is part of the first request's system bytes and stays as text.
  - Test (`tests/omp-tools.janet`): the full tool schema list of three OMP sessions
    (write access; shell with web, ask, worktrees, proposals, hashline; synchronous task),
    snapshot `tests/fixtures/omp-tool-schemas.json` taken before the change (OMP_BLESS=1
    rewrites it), identical after. `tests/support.janet` `coding-tools` builds the coding
    tools from the table for the unit tests.
  - Measured: agent/ +206/-190 lines (+16; tests +26/-13 and the snapshot). Concepts: 6 encoders -> 1, 8
    declaration sites -> 1 table, no cross-module mutation.
  - QA: full suite green; bench `--only tasks,edits --reps 2` against the pre-change binary:
    all correct (replace 28/28, hashline 26/28 on both, `block-op` unchanged as before),
    system 11468 and tools 20861 bytes identical per tool; messages differ only by the run
    label in the paths.
- Slice 34 — native boundary consolidation (audit follow-up).
  - Security fix: checkpoint captures walked the root with plain `openat` and never applied
    the key guard that `beneath` and the search walks apply. A hard link to the approval key
    (or agent.db, or a models.yml with literal keys) inside a session root was copied into
    `$OMP_DATA/checkpoints/objects` as a new, unguarded inode. The leak was real:
    `tests/approval-key.janet` (a link named `via-link`, another named `sub/.gitignore`)
    failed before the fix. Root cause: three directory walkers, each opening files its own
    way. Now there is one walker, `walk_tree` (tools.odin), with a visitor. Walk, search,
    ast, find, grep and checkpoint captures all use it, and every entry it or a visitor opens
    goes through `open_entry`, which refuses guarded files. Kept: .gitignore files are
    always captured, ignored paths are recorded with their ctime (an ignored directory is
    not entered), and a strict walk fails on oversized ignore files or unreadable or
    too-deep directories; a guarded file is skipped like an unreadable one. Changed, which
    this entry first called "unchanged" (corrected in slice 39): entries are visited in
    name order per directory (was getdents order); captures also got the listing walks'
    200,000-entry cap, which counts ignored entries, and their deadline check every 256
    entries (was every entry). Slice 39 gives captures their own limits back. `store_object`
    uses `replace_file`, the first half of `write_atomic`, which is now split. The objects
    directory is still synced once per create, so there is no per-object directory fsync.
  - One capability-op table: `OPS` (capabilities.odin) gives each operation's name, arity,
    access, web, untrusted-admitted and perform. It replaces UNTRUSTED_ADMITTED, NATIVE_OPS,
    the arity, access and dispatch switches, the ask/fetch/web special cases and
    `worktree_perform`. The worktree store check moved into `repository`, and `ask` moved to
    question.odin `ask_user`. Hosted names admitted for untrusted turns now come from host
    Janet: `{:untrusted-hosted ["todo"]}` (assembly.janet), checked to be a subset of
    `:hosted`. `tests/capability-matrix.janet` was recorded from the old code before the
    refactor and passes unchanged after it, so permissions are identical. It covers every op
    plus hosted, ungranted and unknown names, at every access level, with web off and on,
    in owner's and untrusted turns, and checks each exact arity.
  - Credentials: DEFAULT_BINDINGS is gone. 11 of its 13 entries duplicated CATALOG_BINDINGS;
    TOGETHER_API_KEY → api.together.ai was stale (the catalog has api.together.xyz). Only
    `LOCAL_BINDINGS` remains, with PRIME_API_KEY for the local `prime-inference` cell.
    `tests/omp-catalog.janet` now checks that every provider cell's key is bound to its
    endpoint. REFERENCE_HEADERS had the same contents as AUTH_HEADERS and was folded into it.
  - Test switches (OMP_APPROVE_WITHOUT_TTY, OMP_WEB_ALLOW_LOOPBACK, OMP_OAUTH_ENDPOINTS) are
    declared once (main.odin `test_switches`) and compiled in only with
    `-define:OMP_TEST_SWITCHES=true`. only `OMP_TEST=1 build.sh` sets it, so
    plain and package.sh builds leave it out. package.sh fails if a switch name is in the release
    binary, and run-tests.sh refuses a release binary.
  - QA: full suite green; package.sh built, smoke-tested, and the switch names are absent.
    Odin: 11870 → 11815 lines (+507/−562).
- Slice 33 — `wait` settle window (the open item from slice 32). Cause: the native `wait`
  returned as soon as the first background job was deliverable. In the bench's subagents
  scenario the three `sleep 1` children finish a few ms apart, so `wait` often reported one
  ("Still Running (2)"). The model then answered, `:hold` delivered the other two as an
  async-result notice, and the model was asked once more. Result delivery was already
  single-owner (`take-results` marks jobs delivered, so nothing was delivered twice); what
  was missing was OMP's `WAIT_SETTLE_WINDOW_MS` (tools/wait.ts). Once a job settles while
  others still run, OMP's wait keeps collecting for up to 1.5 s, or until every watched
  job settles. Now `omp-jobs-await` takes an optional settle (seconds; `omp-wait-settle`
  1.5), which only the `wait` tool passes. `:hold` and the next-request hook are unchanged.
  - Test (`tests/omp-task.janet`): a scripted parent spawns two children gated on a file it
    creates when it calls `wait`. One then finishes at once, the other 0.3 s later. Checks:
    `wait` reports "Completed (2)" with nothing running, and the turn makes exactly 3 model
    requests. Before the fix: "Completed (1)" and a fourth request. The Fast/Slow wait test's
    slow child now sleeps 4 s, so it stays outside the window.
  - QA: bench `--only subagents --reps 25`: 25/25 ok, every parent run 3 requests (before:
    2 of 10 runs made 4). Full suite green.

- Slice 32 — bench harness in Janet (decision: the repository is Odin + Janet only, including
  build and bench tooling). `bench/omp_bench.py`, `run.py`, `tasks.py` and `model_server.py`
  are replaced by one harness that runs on the pinned Janet CLI and imports `agent/json.janet`:
  - `bench/core.janet`: the one scripted model server (`--serve PORT LOG [MS]`), process
    measurement, the incremental log reader, statistics and tables;
  - `bench/tasks.janet`: both task sets and the 28 edit cases, as data;
  - `bench/bench.janet`: the CLI and the two suites. `omp` covers every scenario and option of
    `omp_bench.py`. `rust` ports `run.py`: budgets, concurrency, daemon. Without `--rust` it
    judges the port's correctness only.
  - Peak RSS and CPU come from GNU or BusyBox time (`%M %U %S`, probed). The fallback is
    `/proc` sampling (`--time none` forces it). Tree RSS and detached processes are read
    from `/proc` as before.
  - Fixes: the server truncates its log at start (reusing `--out` used to double the turn
    counts). The runner reads the log behind a `/bench/sync` barrier.
  - `multi`'s parse check is `grep` instead of `python3 ast.parse`.
  - `package.sh`'s smoke model is `"${JANET:-janet}" bench/bench.janet --serve`. CI exports
    `JANET` (the CLI built with libjanet).
  - QA against OMP 19.8.2 and the native binary, in `RESULTS-omp.md` "Janet harness":
    correctness is identical, and `edits.md` is byte-identical to the Python harness's. Timings
    are in the same range as before. The server costs about 1 ms more per request (Janet JSON
    decode).
  - The `rust` suite ran against the Rust prime-agent built from `crates/`, next to `run.py`
    (`RESULTS.md` "Janet harness"): every run was correct and every budget passed, under both
    harnesses, with the same numbers.
  - Found: the native agent sometimes makes an extra model turn after its final answer in
    the subagents scenario (1–3 of 5 runs, under both harnesses). Fixed in slice 33.
  - No Python left in `omp/` (the catalog generator is Janet: slice 31).

- Slice 31 — catalog generator in Janet (decision: the repository is Odin + Janet only, no
  Python even at build time). `tools/gen-catalog.py` is replaced by `tools/gen-catalog.janet`,
  run with the pinned Janet CLI (`janet omp/tools/gen-catalog.janet /path/to/oh-my-pi`). It
  imports `agent/json.janet` for models.json, reads the provider rules' `default-model`/`env`/
  `base-url` with a minimal line-based KDL reader (comments, quoted strings, brace depth), keeps
  insertion-ordered maps so the interned compat/thinking lists and every map print in the old
  order, writes strings as `json.dumps(ensure_ascii=False)` did and gets the rev via `os/spawn`
  git. QA: for oh-my-pi 56a55dcbf7d8 both outputs `cmp` byte-identical to the Python
  generator's (header renamed in both); the only diff to the checked-in
  `agent/cells/omp-catalog.janet` and `catalog_bindings.odin` is the generator name in the
  header line. No Python remains in `omp/` (bench: slice 32).
- Slice 30 — Python eval removed (decision: the runtime is Odin + Janet only). Slices 25/26
  (OMP's `python_runner.py`/`python_prelude.py` run in the user's python3, `kernel.odin`, the
  `py-run`/`py-reply` ops, `agent/omp-eval.janet`, the cell `py` and the policy's
  `:python`/`:python-env`) are deleted; the eval tool is Janet only again (`code`, `timeout`).
  OMP sessions whose model asks for `language: "py"` get a contract error. Python remains
  only in bench tooling (`bench/`; the catalog generator moved to Janet in slice 31), never at runtime.
- Slice 29 — one OMP directory resolver, Prime names retired (tests `omp-config.janet`,
  `generations.janet`, `worktree.janet`, `checkpoint-store.janet`). `omp-config.janet`
  `omp-dirs` is the only resolver of OMP's directories. The new `omp-agent-dir` is just its
  `:agent-dir`, and it replaces discovery's own copy. LSP/DAP no longer fall back to
  `~/.omp/agent`: when the dirs cannot be resolved, there is no user agent dir. The host's
  startup read (`omp_data.odin`) evaluates the same file, so native and Janet agree, and a
  test checks this in a child host. The rules now follow OMP's dirs.ts exactly:
  `PI_CONFIG_DIR` is joined under HOME (normalized, even when absolute); `~` is never
  expanded, where discovery used to expand it; `PI_CODING_AGENT_DIR` resolves against the
  process cwd and is ignored for a named profile, or when it equals `PI_PROFILE`'s derived
  agent dir; Windows device names are refused as profiles; an empty HOME is an error; and
  `cli-main` reports an invalid profile first. This also fixes a bug: `omp-dirs` dropped the
  process environment's profile, because `env-reader` did not treat the cfunction
  `os/getenv` as a function, so `OMP_PROFILE`/`PI_PROFILE` were ignored outside tests.
  `$OMP_DATA` (native-only) is resolved in Odin by the one `omp_data_dir`, shared by
  credentials and tree-sitter (`client.janet` `data-dir` keeps the same rule). Renames with
  migration: "branch" worktree merges commit to `omp/worktree/<name>`, but a worktree whose
  legacy `prime-agent/worktree/<name>` exists, and whose new branch does not yet, keeps the
  legacy branch. New generation approvals sign the "omp generation" label. Tokens over the
  old "prime generation" label still verify: they pin the same hash and capabilities with
  the same key, nothing is re-signed, and a token over any other label or other capabilities
  is refused. `write_atomic` temp files are `.omp-write-*`, and the checkpoint sweep also
  removes `.prime-write-*`. The temp names `omp-isolate-*` and `omp-worktree-index-*` need
  no sweep, since each is removed by its owner. `omp/README.md` was rewritten for the port
  (build, run, layout, ownership, data, migration), and the top-level README points to it.
  The package README's approval-key location is corrected.
- Slice 28 — ownership fixes (behavior-preserving; full suite green). models.yml: the agent
  reads it only through `(native/omp-models path)` (`omp_data.odin`): the bytes are read
  natively and parsed in the startup scratch environment (kept rooted, unreachable from agent
  code) by `omp-models-redacted`, every `apiKey` replaced by its credential name `omp:<id>`;
  only `omp-startup-credentials` there sees keys. A file holding a literal key is guarded like
  agent.db (`store.odin` `protect_credential_file`: host Janet's file functions and cells'
  file capabilities refuse it by identity). `!command` apiKeys now run natively as OMP's
  resolveConfigValue (`/bin/sh -c` via `spawn_grouped` in the launch directory, 10 s, trimmed
  stdout; failure is a gap); a provider without a baseUrl binds its key to the standard
  origins. MCP: `agent/mcp.janet` keeps `${NAME}`/`${NAME:-default}` templates and
  `{"env": NAME}` references; `native/process-open ... {:expand true}` expands argv, env
  values and cwd (an unset reference refused as before), `native/http-open` `:expand` the URL
  and `:header-templates` the configured headers (the server's own headers, e.g. its session
  id, never), with one `expand_env_references` (`credentials.odin`, now exactly OMP's regex
  incl. rescanning after a non-reference `${`); refusals quote the template. Daemon socket
  (`daemon_socket.odin`): `native/daemon-listen` creates it (stale socket of this user
  replaced, any other file refused, bound under umask 077, chmod 0600, then listen),
  `native/daemon-connect` connects only to this user's socket served by this user
  (SO_PEERCRED), `native/daemon-peer-ok?` drops accepted peers of another uid. Janet gets the
  descriptors as core streams (methods resolved from core: net/read, net/write, ev/close,
  net/accept-loop ...), so its event loop only waits on Odin-made, permission-checked fds; no
  `net/listen`, `net/connect` or `os/chmod` remain in the agent. Tests: omp-config (redacted
  view, literal/command keys never in Janet, models.yml refused to host Janet, command key
  bound), mcp (stdio token expanded natively, absent from the config), mcp-http (URL and header
  templates expanded per request), omp-mcp-config (templates kept), cli (socket refusals).

- Slice 27 — simplification pass (behavior-preserving; full suite green; code −142 lines net:
  228 added incl. the new 28-line `agent/paths.janet`, 398 removed). Odin: one JSON string
  writer (`write_json_string`/`json_quote` in `janet.odin`) replaces oauth's, treesitter's and
  question's copies; one curl easy-handle policy (`curl_easy`, `curl_failure` in
  `transport.odin`: http(s) only, no environment proxies, no signals, error buffer) for
  transport, OAuth and web reads; helper processes (`process.odin`) and git
  (`worktree.odin`) now start through the one `spawn_grouped` (posix_spawn, `dir ""` keeps
  the cwd) instead of their own fork/exec; one `pread_all` (image, embedded image, git
  output) and `replace_content` for git's input memfd; `WRITE_TEMP_PREFIX` shared by
  `write_atomic` and the checkpoint sweep; unused `janet_schedule`/`janet_getfunction`
  bindings dropped; web reads' User-Agent says omp. Janet: `agent/paths.janet`
  (`normalize-path`, `parent-dir`, `base-name`, `file-extension`, `dir?`, `file?`,
  `real-path`; also in the startup scratch environment) replaces copies in discovery, lsp
  (`lsp-normalize-path`), dap, omp-config, omp-session and user-cells; `utf8-encode` (json)
  shared by yaml and html; `omp-grouped-files` (omp-tools) is the one formatGroupedFiles for
  grep, ast_grep/ast_edit and LSP diagnostics; `code-point-slice` and `text-content` (model),
  `strings?` (contracts), `seconds-left` (mcp, also lsp), `openai-wire-effort` (Chat and
  Responses); a second public `omp-base64` (omp-session, silently redefining omp-tools') and
  dead `position-of`/`cancelled?` (lsp) removed. Found, not changed: `native/ast-syntax` is
  only used by tests. (Fixed in slice 28: the daemon socket, MCP expansion and models.yml keys
  reaching Janet; in slice 29: the two agent-dir resolvers and the Prime names.)


- Slice 24 — hosted web search, Claude Code OAuth attribution, MCP server lists
  (`agent/omp-web-search.janet`, `assembly.janet`, `cell-api.janet`, `model.janet`,
  `protocols/anthropic.janet`, `protocols/openai-responses.janet`, `transport.janet`,
  `loop.janet`, `omp-session.janet`, `omp-catalog.janet`, `mcp.janet`, `json.janet`,
  `tools/gen-catalog.janet`, `transport.odin`, `oauth.odin`; tests `web-search-hosted.janet`,
  `omp-oauth.janet`, `omp-mcp-config.janet`): the catalog carries OMP's `web-search`
  grounding and `web-search-model` swap for Anthropic-on-Messages and OpenAI-on-Responses
  models (provider-level groups). `web/hosted` expands as OMP's expandHostedCandidate (swap,
  then the session model, grounded ones; an explicit placeholder fails "no web search
  grounding"), `provider/model` chain entries resolve to that model; both run as two more
  engine declarations (`:hosted`) whose request goes through the session's one model path:
  the worker asks the host (`web-hosted` handler, registered only for `:web` sessions;
  untrusted turns refused natively) and the host calls `provider-call` with the new request
  field `:hosted-search` — Anthropic's `web_search_20250305` server tool (site: →
  allowed_domains, else -site: → blocked_domains, no thinking, 4096 default cap) or
  Responses' `web_search` tool (required, filters, `providers.openaiExternalWebAccess`,
  sources included, system prompt as instructions). Protocols stream server blocks as new
  `:hosted` events (server_tool_use input, web_search_tool_result, web_search_call,
  annotated message items, a refusal's classifier verdict) and `citations_delta` onto text;
  OMP's parseResponse/readResponse map them (page ages, refusal answers, url_citation
  slices, consulted sources, dedupe), then OMP's no-sources rejection and "synthesized
  answer" note. Anthropic OAuth requests now carry Claude Code's full shaping: the beta
  profile by request class (agent loop vs side query) and compat flags (five new projected
  Anthropic flags), the billing system block (cc_version fingerprint, cc_prev_req,
  cc_prompt_id/origin/index; `cch` patched natively with XXH64 at send, `:attest`), the
  identity block per applyHeadCaching, 1-hour breakpoints with the extended-TTL beta,
  `_`-prefixed custom tool names (stripped on decode via the request's `:decode` state),
  `X-Claude-Code-Session-Id`, `x-claude-1p-request-class`, `x-claude-code-prompt-id`,
  `x-claude-code-request-class`, `x-claude-code-sandy-plover`, `x-client-request-id`,
  `metadata.user_id` (`native/claude-code-user-id`: device id from OMP's install id and the
  login's account, kept natively), `diagnostics` on api.anthropic.com. The attribution
  comes from the new `:turn` request field (prompts, prompt time, previous `req_`/`msg_`
  ids): prompts record their time, answers their response id and Anthropic's `request-id`
  response header (now readable), written to OMP's session as `timestamp`, `responseId`,
  `requestId` and restored on resume. MCP: OMP's user `mcp.json` `disabledServers` (wins)
  and `enabledServers` (re-enables `enabled: false`). Refresh-on-401 for a token variable:
  OMP has no refresh token for one either, so nothing to port.
- Slice 23 — remaining slash commands and generations on OMP sessions (`agent/daemon.janet`,
  `tui.janet`, `omp-session.janet`, `generations.janet`, `loop.janet` `agent-tools`; tests
  `commands.janet`, `tui.janet`): every command is still one registry entry (now with optional
  `:subcommands`, served in `command-list`) dispatched for every client. New: `/tree` is OMP's
  tree selector (whole tree, default filter hiding settings entries and empty replies, a
  fork's branches one deeper, leaf marked; an assistant entry becomes the leaf, a user message
  rewinds before it) and `/branch` (`/rewind`) the user-message selector; `/session
  [info|delete]` and `/delete` (closes the agent, removes the file, starts fresh); `/export
  [path]` (active branch as one escaped HTML page, OMP's default `omp-session-<file>.html`);
  `/dump` (OMP's formatSessionAsText headings over the model's view) and `/copy
  [code|cmd|link]` — text without a TUI, a `copy` action (OSC 52) in it; `/tools`; `/mcp
  [list]`; `/settings [key [value]]` (effective settings; a value overrides it for the daemon
  session, layered by `omp-settings` overrides and applied by reopening; files untouched);
  `/theme [name]` (TUI picker over bundled and `themes/*.json`, applied live — cached rows now
  carry the styles' version) and `/hotkeys` (the TUI's declared key table). The TUI keeps
  `/session NAME` for daemon sessions except the registry's subcommands. Self-improvement:
  `/generations` (`/gen`) `list` (picker), `show`, `diff` (line diff against the active or
  parent generation, `generation-diff` on `omp-diff-runs`), `evaluate` (validates a staged
  candidate in the worker, else shows its evidence), `propose REQUEST` (a model turn through
  its `propose-improvement` tool), `approve` (unchanged `approve-generation`: native/confirm
  on this process's terminal; refused for socket clients, which carry no `:local`),
  `activate`/`rollback` on the daemon's live runtime (native token and hash checks as
  before), `prune`; `omp generations list` shares `list-generations`.
- Slice 22 — compaction methods (`agent/compaction.janet`, `assembly.janet`, `daemon.janet`;
  tests `compaction.janet`, `commands.janet`): `compaction.methodOrder` (OMP's ids, default
  order, first-occurrence filtering) drives every pass: automatic passes walk it (unported
  remote/snapcompact/spotlight/shake/smolscan are unavailable and skipped; handoff skipped for
  input overflow; a failed method advances), manual `/compact` appends soft, `/compact <mode>`
  and `/handoff [focus]` pin OMP's chains. `handoff` ported: the live request (system prompt,
  tools with tool choice none — new `:tool-choice` on all four protocols, retried without on
  refusal), OMP's handoff prompt and auto focus, 16384-token cap, `handoffTimeoutSeconds`;
  committed as OMP's `compaction` entry (`method "handoff"`, no shortSummary).
  `compaction.asyncEnabled`: OMP's speculation (band `[threshold − lead, threshold)`, lead
  clamp(12.5%, 8192, 32000)) runs the first LLM method on a snapshot as a background job
  (`omp-jobs-start`, under the agent's cancel), commits the armed result at the threshold with
  post-snapshot entries kept verbatim, defers blocking passes up to the grace cap, discards
  results on a newer compaction, no shrink, or growth; a manual pass supersedes it.
  `compaction.midTurnEnabled` honoured (subagents always check). One owner of model wiring:
  `open-agent`'s `set-model` (call/caller, thinking, provider, recorded model) and one
  `compaction-hooks` object (hook, `/compact`, speculation state, close); the daemon's
  `apply-model` duplicate (which also dropped the background-task results hook after `/model`),
  its pre-open backend-model update and `context-window` are gone.
- Slice 21 — Codex lane (`agent/protocols/openai-responses.janet` Codex dialect, `oauth.odin`
  `token_headers` + forced refresh, `transport.odin`, `agent/transport.janet`,
  `tools/gen-catalog.janet`, `store.odin` `native/uuid-v5`; test `codex.janet` on the
  `http-server.janet` fixture): `openai-codex` is a generated catalog cell (13 bundled models,
  `OPENAI_CODEX_OAUTH_TOKEN` bound to chatgpt.com) on the one Responses protocol with
  `:options {:codex true}` (provider field; models.yml `api: openai-codex-responses` too).
  The dialect is OMP's SSE turn (`buildCodexRequestBody`, `transformRequestBody` without
  Lite, `createCodexHeaders`): `<base>/codex/responses`; the system prompt as the leading
  `model.base_instructions` developer message (id `msg_<uuidv5>` from the cache key), no
  `instructions`; `store:false`, `stream`, encrypted reasoning always included, effort +
  `summary:auto`, no output cap or sampling params, replayed items without ids; the OMP session
  id (new request field `:session-id`, set by the loop) as `prompt_cache_key`, `session-id`,
  `x-client-request-id`; `originator: omp`, `version` 0.172.0 (`PI_AI_CODEX_CLIENT_VERSION`),
  `omp/<version>` user agent, routing hint, per-session thread/window ids and per-turn ids
  (tool results continue a turn) as headers, `x-codex-turn-metadata` (OMP's key order) and
  `client_metadata`; OMP's `~/.omp/install-id`. The token's `chatgpt-account-id` and
  residency header are derived from its JWT claims natively for the oauth row and the
  variable (a request's own residency wins); Janet never sees them. A 401 to an OAuth login
  renews it natively (`refresh_reason=unauthorized_recovery`, a peer's newer token adopted)
  and retries once (`native/credential-fresh name true`), for every OAuth provider.
- Slice 20 — hashline block locators, registers and OMP's edit preview (`agent/omp-tools.janet`,
  `treesitter.odin`, capability op `syntax`, `agent/cell-api.janet`; tests `omp-tools.janet`,
  `ast.janet`): `PUT N*:`, `PUT >N*:`, `CUT N*`, `PUT N* @r` resolve through crates/ast's
  block rules ported natively (outermost node beginning on the line, statement-sequence stop,
  Rust outer attributes/doc comments through their item, markdown sections; markdown grammar
  added), with OMP's resolution notes, single-line/unresolved/blank-anchor diagnostics and
  `>N*` lowering warnings. Registers as clipboard.rs: `CUT … @name` / colonless anonymous
  `CUT`, gap and span pastes, ambiguity/empty errors and warnings; named registers persist
  for the session (io `:registers`). Locators parse as OMP's tokenizer (`N-M`, `N..M`, single
  `N`, `<N*`), error rows count per section body, blank rows between body rows are kept.
  The post-edit preview is OMP's: jsdiff Myers runs over newline-terminated line tokens,
  numbered rows with 2 context lines, tree-sitter enclosing-block boundary rows (lexical
  bracket scan without a grammar), gap normalization and the compact renumbered preview
  (diffs past a step budget fall back to one removed/added run). One native `ast_syntax`
  serves both the host (`native/ast-syntax`) and cells (`syntax`, pure, reads no file).
  Bench (`--only edits`, 10 reps, grammars via `OMP_GRAMMAR_PATH`, now passed to native):
  replace 140/140 and hashline 140/140 for both agents; all 28 read and 28 edit result texts
  byte-identical to OMP 19.8.2 (was 20/28); 18 extra block/register/preview probes also
  identical. Edit wall p50 122 ms native vs 1841 ms OMP.
- Slice 19 — benchmark rerun on the full feature set (`bench/omp_bench.py`,
  `bench/RESULTS-omp.md` "Rerun"): both agents configured identically through `models.yml`/
  `config.yml` in an isolated HOME, 1500 runs, all correct. Native vs OMP (p50): `--version`
  25 vs 874 ms (23 vs 210 MB); one-shot 84 vs 1706 ms; 8-turn task 213 vs 3950 ms; `-c` resume
  112 vs 1916 ms; 3 parallel subagents 1191 vs 4369 ms (110 vs 739 MB); replace edits 140/140
  both; hashline 120/140 vs 140/140 (block locators and registers unsupported); read results
  byte-identical (incl. hashline tags), edit previews identical in 20/28. First-request bytes now
  equal OMP's (OMP's system prompt; 15 tools). Fixed from its findings: `ask` was offered in
  print mode (nobody answers; OMP does not offer it) and `--tools LIST`/`--no-tools` were
  missing (now an allowlist applied in `open-agent`); the packaged binary not binding
  models.yml/agent.db keys was fixed in slice 16.
- Slice 18 — `web_search` (`agent/omp-web-search.janet`, `web_search.odin`, `web.odin`
  `web_request`, capability ops `web-api`/`web-key`; test `web-search.janet`): one shared
  request/normalize/format path with a declaration per engine (Parallel, Exa, Firecrawl,
  SearXNG, DuckDuckGo, Brave, Tavily, Kagi, Jina, Perplexity, TinyFish, Keenable, Sofya,
  Synthetic, DeepSeek); OMP's chain selection (`modelRoles.web`, fallback chains, keyless gate,
  429 cool-down, `provider` pin), OMP's output text and `site:`/date directives. Search keys are
  bound natively to each engine's origin and header; requests carrying a key never redirect;
  untrusted turns and sessions without `:web` are refused natively.
- Slice 17 — extension cells (`agent/user-cells.janet`, `lifecycle.janet`, `cell_env.odin`,
  `CELLS.md`, `examples/cells/`; test `cells-user.janet`): OMP's extension point as one cell
  contract (`defcell`: version, dependencies with minimum versions, settings contract, tools,
  commands, hooks, providers, start); registration, validation, schemas, `/help` and
  `/extensions` derive from it; every registration records its inverse, so unload restores the
  runtime exactly. Discovery as OMP (`.omp/extensions`, `~/.omp/agent/extensions`,
  `extensions:` setting, `-e`, `--no-extensions`, enable/disable lists); `/reload` hot-reloads
  (a failing new version keeps the previous one). Cell source is evaluated in the capability
  environment (no os/file/net/ffi/eval); `:worker` tools run under the session's native policy.
  New hook points `:session-start`, `:input`, `:turn` on the same around-hook primitive.
  Generations now need the matching capability to declare hooks/providers/commands.
- Slice 16 — OAuth and MCP config (`oauth.odin`, `omp_data.odin`, `credentials.odin`,
  `agent/protocols/anthropic.janet`, `agent/cli.janet`; tests `omp-oauth.janet`,
  `omp-mcp-config.janet`): OMP's plaintext `oauth` rows (anthropic, openai-codex) bound
  natively, refreshed natively before expiry with OMP's grant and written back in OMP's row
  shape under OMP's refresh lease (a peer's fresher token is adopted); Anthropic OAuth requests
  shaped as Claude Code. `omp login <provider>` (PKCE; loopback callback or pasted code),
  `--api-key` (stdin, no echo), `omp logout`. Janet sees `{:kind :expires}` only. MCP servers
  from OMP's locations (project and agent-dir `mcp.json`/`.mcp.json`, then `$OMP_DATA`), one
  native reader, `${VAR}` expansion. The packaged binary now carries the startup credential
  readers (it bound no OMP keys before).
- Slice 14 — review fixes (`regex.odin`, `tools.odin`, `capabilities.odin`, `store.odin`,
  `omp_data.odin`): an independent review confirmed and fixed (with tests) a host crash from
  short hostile regexes (count overflow, unbounded repeat expansion, parser/optimizer stack
  overflow) reachable from untrusted turns and TTSR rules — one `regex_compile` with node and
  depth limits, unoptimized, for every caller; agent.db (and -wal/-journal) readable by cells and
  host Janet — now guarded natively like the approval key; per-file memory retention in
  search/grep (718 MB → 31 MB on 677 MB of text); search ignoring the cell deadline inside a file.
- Slice 13 — AST tools, image and URL reads (`treesitter.odin`, `agent/omp-ast.janet`,
  `omp-tools.janet`; tests `ast.janet`, `omp-tools.janet`): `ast_grep`/`ast_edit` with
  ast-grep metavariables (`$X`, `$$$X`, `$_`, repeated captures) matched natively over
  tree-sitter (libtree-sitter linked; grammars dlopened in the host only, from `OMP_GRAMMAR_PATH`,
  `$OMP_DATA/grammars` or system `libtree-sitter-<lang>.so`), tested for TS/JS, Python, Rust, Go,
  C, JSON; edits checked against snapshot tags and staged before writing. `read` of images
  (PNG/JPEG/GIF/WebP, 20 MB, image blocks reach the model through `run-tool`) and URLs
  (reader-mode markdown under OMP's header, `:raw`, line windows).
- Slice 12 — DAP and async tasks (`agent/dap.janet`, shared framed exchange factored out of
  `lsp.janet`, `omp-task.janet`, `assembly.janet`, `loop.janet` `:hold`; tests `dap.janet`,
  `omp-task.janet`, lldb-dap smoke test): OMP's `debug` tool (14 adapter defaults; launch,
  attach, breakpoints, stepping, threads, stack, scopes, variables, evaluate, output, terminate)
  for `:shell` sessions. `task` spawns in the background and returns OMP's spawn text; results
  arrive as OMP's `<system-notice>` at the next request or through the new `wait` tool;
  `wake: all` batches; a turn stays open while results are owed (OMP's print mode); parent
  cancel reaches every child; no leftover workers or worktrees.
- Slice 11 — TUI and one command registry (`agent/daemon.janet`, `agent/tui.janet`,
  `agent/omp-session.janet`; tests `commands.janet`, `tui.janet`): every built-in command is
  declared once (name, aliases, hint, description → `/help`, completion, dispatch) and served by
  the daemon to every client: `/model` (writes `model_change`), `/effort`/`/thinking`,
  `/compact`, `/new`, `/resume`, `/fork` (OMP fork file), `/tree`/`/branch` (leaf moves persisted
  with `activeLeafId`), `/rename` (title_change + in-place slot), `/session`, `/usage`, `/todo`,
  `/context`, `/clear` (`reset_boundary`), `/exit`. TUI: completion menu, model/session/tree/
  thinking pickers, OMP status line, Shift+Tab thinking cycle, Alt+M model picker, OMP's dark and
  light themes (+ user themes), one write per frame. Reopened sessions resume their recorded
  model and thinking level unless `--model` pins one.
- Slice 10 — embedded agent image and packaging (`agent_image.odin`, `build.sh` two stages,
  `image.odin`, `worker.odin`, `package.sh`; test `image.janet`): the loaded host environment
  is marshalled at build time (natives by name, version-checked) and embedded; the binary runs
  from anywhere without `OMP_ROOT` (which still loads sources for development). Workers read the
  same embedded image (single source). Startup `--version` 136 → 17 ms p50, `-p` turn 182 → 64 ms,
  RSS 24 → 18 MB; reproducible image. `package.sh` builds a stripped release tarball with
  licenses (OMP MIT notice, Janet, Odin) and smoke-tests it from a clean HOME.
- Slice 9 — one launch path (`agent/cli.janet`, `agent/daemon.janet`, `agent/assembly.janet`,
  `agent/tui.janet`, `main.odin`; test `cli.janet`): `omp [flags] [@file...] [prompt...]` is
  OMP's launch: interactive TUI on a terminal (prompt = first turn), print mode with `-p` or
  without a terminal (`--mode json` = protocol messages as JSON lines). Every client goes through
  the daemon contract (in-process for launch): OMP sessions by id (`-c` newest of the cwd,
  `-r/--session` id, id prefix or path, `--no-session`), the cwd's settings (`edit.mode`,
  `defaultThinkingLevel`, `modelRoles.default`, `compaction.*`), model selection through the
  catalog (`--model provider/id[:level]`, fuzzy, `--provider`, default pick; an unlisted id of a
  known provider is used as named), `--thinking`. `open-agent` now builds OMP's system prompt
  (context files, skills, rules; eval section appended), installs TTSR, the date/cwd reminder
  and compaction hooks, and exposes `:compact`. The daemon's prompt handler runs session
  commands (`/compact [focus]`) and expands file commands/templates/`/skill:` for every client.
  Flags are one declaration table (parsing + `--help`). `omp models [search]` lists the
  catalog, `omp config list|get|path`, `omp sessions-list`. `ANTHROPIC_BASE_URL` reroutes
  Anthropic to a gateway as OMP does (key bound natively to its origin, sent as bearer).
  `omp` alone launches; `--version` prints the version.
- Slice 8 — benchmark vs original OMP (`bench/omp_bench.py`, `bench/RESULTS-omp.md`): OMP
  19.8.2 (npm, bun 1.4.5) vs native, same loopback fake model, isolated network, 10 reps x 8
  scenarios, 240/240 correct (byte-identical edits). Native: `--version` 110 vs 1017 ms;
  one-shot 131 vs 1877 ms; 8-turn tool task 250 vs 3915 ms; peak RSS 21 vs 350–400 MB (+290 MB
  OMP daemon); first request 10.5 vs 35.3 KB. Tool results byte-identical for read/grep/glob/
  edit/write. Caveat at measurement time: native still used the eval-only system prompt.
- Slice 7 — LSP (`agent/lsp.janet`, `agent/lsp-defaults.json` = OMP's 55 servers verbatim,
  `process.odin` `native/process-frame`; tests `lsp.janet` + fixture server, clangd smoke test
  when on PATH): user/project `lsp.*` overrides, root markers, project-local bins; one lazy
  client per (server, root) shared by subagents; Content-Length JSON-RPC over the native helper
  process; server requests answered; diagnostics (push and pull); UTF-16 columns; every request
  bounded by deadline and turn cancel (`$/cancelRequest`). Actions: diagnostics, definition,
  type_definition, implementation, references, hover, symbols, rename, code_actions, status,
  capabilities, reload, request; OMP's output texts. Only `:shell` sessions get it; edits are
  applied by the cell through the native write path.
- Slice 6 — `todo`, `ask`, `task` (`agent/todo.janet`, `omp-ask.janet`, `omp-task.janet`,
  `agent/agents/*.md` = OMP's bundled agents; test `omp-task.janet`): one contract per tool over
  the existing native machinery. todo: OMP's ops, auto-start, all-or-nothing batches, exact
  summary text; context holds `{phases [...]}` persisted as OMP's `user_todo_edit`. ask: OMP's
  `{html}` form parsed in Janet onto the native question machinery, OMP's result texts and
  refusals. task: batch contract onto the subagent machinery with agent definitions (bundled,
  `~/.omp/agent/agents`, `.omp/agents`), `tools:` restriction, `yield`, `isolated` worktrees
  merged home, `<task-result>` blocks, depth 1.
- Slice 5 — compaction (`agent/compaction.janet`; test `compaction.janet`): OMP's "soft"
  method: threshold (`resolveThresholdTokens`), context tokens (last usage + estimate),
  `findCutPoint` incl. split-turn prefix, OMP's summary prompts with `<previous-summary>` and
  `<files>`; a real OMP `compaction` entry that reopens to the identical projection; triggers:
  `compact-context` (manual) and `compaction-hooks` (before a request over threshold; on
  overflow compact and retry once). Overflow evidence = OMP's `flags.ts` patterns.
- Slice 4 — model catalog (`tools/gen-catalog.janet` → generated `agent/cells/omp-catalog.janet`
  + `catalog_bindings.odin`, `agent/omp-catalog.janet`, four protocols): 65 OMP providers /
  ~5400 models on the four wire protocols as declarative data (interned compat/thinking sets);
  each provider's key variables bound natively to its origins (`native/credential-available?`
  is boolean only). Thinking `:off`..`:max` clamped per model and encoded per protocol as OMP
  does; Chat/Responses/Anthropic/Gemini compat flags; Anthropic cache breakpoints as OMP;
  `resolve-model`, `default-model` (pickDefaultAvailableModel), `list-models`.
- Slice 3 — prompt and stream rules (`agent/frontmatter.janet`, `discovery.janet`, `ttsr.janet`,
  `system-prompt.janet`, `regex.odin`; tests `omp-prompt.janet`, `ttsr.janet`): OMP's context
  files (native `.omp/AGENTS.md` nearest-dir, `.claude/CLAUDE.md`, `.agent(s)/AGENTS.md`,
  standalone `AGENTS.md`/`CLAUDE.md`; provider priority, one per depth, paragraph containment,
  `@` imports), skills (`skill://` reads since slice 56), rules (incl. sticky `RULES.md`), slash
  commands and prompt templates (`expand-command`, `/skill:<name>`), the system prompt as two
  blocks from OMP's `system-prompt.md`/`project-prompt.md` text (tool sections follow the
  session's tool names), the date/cwd `<system-reminder>` on the first user turn per request,
  and TTSR: a per-session watcher as a `:model-request` around-hook that cancels the stream on a
  match, drops the partial reply and has the loop record a hidden `<system-interrupt>` and ask
  again (repeat once/after-gap/always, scopes, path globs, restore from history). Loop: agents
  carry their own `:hooks` (inside the runtime's) and a hook may answer `:inject`. Native
  `native/regex-find` (core:text/regex, unoptimized; no multiline). Frontmatter reads through
  the one YAML reader (`agent/yaml.janet`) with OMP's per-line fallback; no second YAML parser.
- Slice 2 — OMP user data (`agent/yaml.janet`, `agent/omp-config.janet`, `agent/omp-session.janet`,
  `agent/omp-providers.janet`, `sqlite.odin`, `omp_data.odin`; tests `yaml`, `omp-config`,
  `omp-session`; fixtures `tests/fixtures/omp/`). Read and written natively, non-destructively:
  - Layout as `dirs.ts`: `~/.omp` (`PI_CONFIG_DIR`), profiles (`OMP_PROFILE` else `PI_PROFILE`),
    `PI_CODING_AGENT_DIR`, XDG data relocation once `$XDG_DATA_HOME/omp` exists,
    `PI_CODING_AGENT_SESSION_DIR`, the cwd → session-dir encoding (`-tmp-…`, `-…`, `--…--`).
  - YAML reader (block maps/sequences, scalars, quoted strings, `|`/`>`, flow `[]`/`{}`,
    comments, anchors/aliases/`<<`); settings = global `config.yml` (else `config.yaml`, legacy
    `settings.json`) < project `.omp/settings.json` < `.omp/config.yml` < overrides, deep merge,
    `(setting s "a.b")`; `models.yml` (legacy `models.json`) → provider cells for the apis spoken
    here (`omp-apply-providers`).
  - Sessions: title slot, header, tolerant lines, v1/v2→v3 migration in memory, leaf with
    `activeLeafId`, `buildSessionContext` for model context (latest model/thinking, reset boundary,
    latest compaction summary + kept tail, branch/custom/bash/python/fileMention messages,
    rewind-report dedupe, dangling tool calls stripped with their turn's signatures, errored and
    aborted turns dropped with their results), blob-store images. Writing appends OMP v3 entries
    (key order as `JSON.stringify`, 8-hex ids, parentId chain, `model_change` when the model
    changes, 256-byte title slot and header for new files, named `<fileSafeTs>_<uuidv7>.jsonl`).
  - Decision: the runtime's durable history IS the OMP session. `context.janet` gained a
    persistence backend (`(ctx :backend)` with `:append`/`:sync`, given the same records as the JDN
    log); `open-omp-context` opens a session as a context with the unchanged interface
    (`record-entry`, `visible-messages`, `sync-context`, `recall-entry`, `fit-context`, todos).
    History ids stay positional integers (exact recall and the stubs unchanged); each entry's
    meta holds its OMP id, and evictions/restores/todos are OMP `custom` entries
    (`omp-native/context`, `omp-native/todos`) naming OMP ids, which OMP keeps but never sends,
    replayed on reopen. A parallel log was rejected: two sources of truth diverge as soon as OMP
    itself continues the session. Files that need migration are continued in a new v3 file
    (`parentSession`), so no OMP file is ever rewritten; an append refuses when the file changed
    since it was read (another omp process writes it).
  - Credentials: `sqlite.odin` (system libsqlite3, generic open/query, read-only `mode=ro`) reads
    `agent.db` `auth_credentials` at startup; the first enabled plaintext `api_key` row per
    provider and `models.yml` `apiKey` (env var, else literal) are bound natively as
    `omp:<provider>` to the models.yml `baseUrl` origin or the provider's standard key origin.
    The file locations and models.yml come from the same Janet (`omp-startup-credentials`, in a
    scratch environment before agent code). Janet sees `(native/omp-credentials)`: providers,
    sources, origins and per-row gaps (sealed, disabled, oauth, duplicate, unknown endpoint,
    unset variable, `!command`); never a secret. Build needs libsqlite3 (CI: `libsqlite3-dev`;
    Nix: add its lib dir to `OMP_LDFLAGS`).
- Slice 1 — OMP coding tools (`agent/omp-tools.janet`, `agent/cell-api.janet` `tool/*`,
  `tools.odin`, `capabilities.odin`, `agent/assembly.janet`): read (selectors `:N`, `:N-`,
  `:N-M`, `:N+K`, `:-K`, lists, `:raw`; 300-line window, 1-before/3-after padding, continue
  and beyond-EOF notices, 768-column cut, depth-2 directory tree), edit (replace with OMP's
  fuzzy matching, re-indentation and error texts; hashline `PUT`/`CUT` with snapshot tags and
  stale-tag rejection), write (line-ending and BOM convention kept), grep (grouped `*N|` rows,
  per-file caps, 20-file pages, gitignore probe), glob (`;` lists, `!` exclusions, braces,
  newest first, folded headers, limit notices), bash (head+tail middle elision, `[took]`,
  `[exit code]`, timeout notices). One implementation: the pure logic and the contracts live
  in a MODULES file; the cell functions (`tool/read` …) add I/O through `cap/call`; the model
  tools (`omp-tools evaluator :edit-mode`) evaluate a cell that calls the same function, so
  every file and command operation stays behind the session's native policy (untrusted
  turns: `lines`/`walk`/`search` admitted as reads; writes and shell refused).
  New capability ops `lines` (line window + total + XXH32 tag), `walk` (gitignore, hidden,
  mtime-ordered, depth/limit), `search` (regex per file with caps and tags); new pure natives
  `native/hashline-tag` (XXH32 seed 0 over blank-trimmed lines, low 16 bits) and
  `native/similarity` (Levenshtein ratio over code points), bound in workers too. `bash`
  replies now carry elapsed ms and keep the output's head and tail
  (`[output truncated: N bytes in L lines elided]`). Regex: Odin `core:text/regex` kept over
  PCRE2 — no new C dependency, linear-time matching on model-supplied patterns, already in
  the binary; lookaround is refused as an invalid pattern and backreferences do not match as
  in PCRE.
  `open-agent` offers the six tools beside `eval` by default (`:tools :omp`); `:tools :eval`
  restores eval only; `:edit-mode :hashline` selects hashline edits and hashline reads.
  Verified by `tests/omp-tools.janet` (XXH32 vectors, selectors, every tool's success,
  error and edge paths in a sandboxed session, model tools, untrusted refusals, assembly) and
  the full suite.
- Slice 0 — rename and build (`omp/`, `build.sh`, CI `odin-janet.yml`): `odin-port` → `omp`,
  binary `omp`, environment `OMP_*` (`OMP_ROOT`, `OMP_DATA` default `~/.omp/native`,
  `OMP_CREDENTIAL_BINDINGS`, …), Janet host symbols `omp/*`. Prime session import and the
  `prime-inference` provider cell are kept as optional compatibility.

## Architectural decisions

- One durable owner per concern stays as in the foundation (`ARCHITECTURE.md`): Odin holds
  transport, credentials, storage, permissions, isolation, terminal; Janet holds protocols,
  loop, cells, context, commands.
- OMP's tool surface is one set of Janet functions running inside the sandboxed eval worker
  under the native policy. The same function is a conventional model tool (schema derived
  from its contract) and an eval-session function; no second implementation.
- OMP data stays OMP's: sessions are read and written in OMP's v3 JSONL tree format under
  OMP's agent dir; native-only state (approval key, generations, daemon socket) lives
  under `OMP_DATA`.

## Remaining (ordered)

1. Live verification against real providers (the sandbox gateway was rate-limited).
2. The slice-56 audit's highest-impact gaps, in order: LSP diagnostics after write/edit;
   bash's 300 s cap and lost shell state; `@path` mentions; model roles for subagents.
3. OMP slash commands tied to unported subsystems (listed under TUI/commands below).
4. Delete `agent/migrate.janet` (with its MODULES line, verb, `tests/migrate.janet` and the
   Rust fixtures `tests/compat.janet` reads through `rust-messages`) once Prime-era data is
   gone.

## Compatibility gaps (known)

- Found by the slice-56 audit (not listed before): no LSP diagnostics after
  write/edit (OMP's `lsp.diagnosticsOnWrite`, on by default); `@path` mentions in a prompt
  are not read in; no steering/queued messages while a turn runs (`/queue`, `/btw`); OMP's
  default edit mode `sloppy` (and `patch`/`apply_patch`) is missing; no `find` tool; no
  `/temperature`; no automatic session titles.
- Everything in "Remaining". Sealed (AES-GCM, OS-keychain key) credential rows cannot be
  opened natively without OMP's keychain entry.
- OMP tools (slice 1): bash's timeout is capped by the session cell's 300 s wall limit; spills
  (slice 55) hold at most the native capture's 256 KB (a head/tail sample beyond), only bash
  saves them (no minimizer, column-cut or job-result spills), `local://` holds only `N.log`
  (no listing, no model writes), an untrusted turn cannot read them and spill reads keep
  the 768-column cut (OMP skips it for spills); the model's bash has no `&` jobs,
  auto-backgrounding, services or PTY (background bash is eval's `(bash … :background true)`)
  and each call is a fresh `/bin/sh` (OMP's shell keeps state). Hashline:
  no `REM`/`MV`, stale-tag relocation/recovery or seen-line guard; OMP's apply heuristics are
  not ported (echo/boundary repair, `>N*` landing rejection, parse-regression checks, bare-row
  auto-piping, duplicate-hunk coalescing, no-change loop diagnostics); invalid-range errors
  lack the "block at N" suggestion; block locators and preview context need the grammar
  installed (not bundled). read: no PDFs, notebooks,
  archives, sqlite or `:conflicts`; a directory read ignores selectors. write: no
  shebang chmod. grep: no context lines or `[col N]`; regex is `core:text/regex` syntax.
  glob: OMP's space-separated pattern heuristic is not implemented.
- OMP data: OAuth rows other than anthropic's and openai-codex's are not used (reported); `!command` apiKeys run once at startup (no
  OMP-style cache invalidation or 30 s retry); an unset name-shaped `apiKey` variable is a
  gap, where OMP would send the name as a literal key. models.yml `headers` are sent as
  literal values only (OMP resolves them like apiKey) and reach Janet as written; a models.yml
  replaced (new inode) after startup is not guarded. MCP templates are expanded natively, but
  host Janet can still `os/getenv` variables that are not credential-bound (only bound ones
  are scrubbed from the environment).
  Context rebuild leaves out provider-native compaction replay (OpenAI remote/Anthropic
  payloads, snapcompact frames, rollover interjections), context notes, `/shake` projections and
  bash output notices (each reported as a gap); custom/developer messages go to the model as
  user text (no developer role here); summary prompts are OMP's templates as rendered text.
  Written entries carry no `runtime` identity; images are written inline (no blob store
  writes); a JSON `null` value is read as absent (except `activeLeafId`); OMP's session lease
  is not taken (an append only refuses a file that changed). YAML: no tags, complex keys or
  multi-line plain/quoted scalars (an error, not a guess); YAML `null` keys are dropped.
- Prompt: no SYSTEM.md/APPEND_SYSTEM.md/SYSTEM_TEMPLATE.md, `contextFiles.extra`,
  disabledProviders/disabledExtensions, plugin/opencode/codex sources, workspace tree,
  `<dir-context>`, cgroup limits, rich-render sections; command files with template
  syntax (`{{args}}`) get only `$` placeholders; the date reminder is not journaled per turn.
- TTSR: non-interrupting matches are not delivered afterwards, no contextMode keep, no AST or
  judged (`question`) rules, no `agents` filter, inline `(?m)`/`(?s)` ignored, regex dialect
  is core:text/regex (no lookarounds/backreferences; such conditions are rejected).
- Catalog: bespoke apis not ported (bedrock, cursor, devin, vertex, copilot,
  gitlab-duo, xai-oauth); account-configured endpoints (azure, cloudflare, snowflake) only via
  models.yml; no whenThinking, strict tools, storeResponses, stream healing flags, cache TTL,
  model discovery merge, role/glob resolution.
- Compaction: methods soft and handoff only (remote/snapcompact/spotlight/shake/smolscan count
  as unavailable; no idle maintenance, context promotion, `modelThresholds`, `remoteEndpoint`,
  `handoffSaveToDisk`, legacy `strategy`/`remoteEnabled` migration, `autoContinue` — moot, as
  compaction runs before the next request rather than at turn end); bytes/4 token estimates;
  handoff and manual `/compact` run inline (OMP generates a manual handoff in the background);
  speculation results are checked against estimates only (no non-message token accounting) and
  a failed speculation is retried at the next in-band request; no status-line speculation icon.
- todo/ask/task: max 6 tasks per call, no per-call model/effort/schema, no model roles
  (`@smol` agents such as scout run on the parent's model; `thinking-level` ignored); ask has
  no images.
- LSP: no `rename_file`, workspace-wide diagnostics, lspmux, idle shutdown, file watching or
  server-specific heuristics.
- Image/packaging: stack traces from the embedded image name functions without line numbers
  (`OMP_ROOT` restores them); release binaries link libcurl, libsqlite3, zlib and
  libtree-sitter dynamically; Nix builds are not portable (release from CI's Ubuntu).
- TUI/commands: subagents keep the opening model after `/model`; tree moves, `/clear`,
  `/settings KEY VALUE` and reopen restart the eval worker (definitions lost); `/tree` has no
  filter tabs, search, labels or branch summaries; `/export` is a static page (not OMP's
  template/`--themes`), `/dump all|anon`, `/copy` picker/`local` and `/rename` title generation
  are missing; `/settings` and `/theme` do not write config.yml; `/mcp` lists only. Not ported
  (their subsystems are not): advisor, trace, share, collab/join/leave, browser, open, commit,
  force, live, record, pause, forget-approvals, ssh, fresh, shake, pin/unpin, btw, tan, omfg,
  cleanse, retry, debug, memory, move/cd, wt, add-dir/remove-dir/dirs, restart, marketplace,
  plugins, fast/ultrafast, sampling, security, setup, plan/plan-review, vibe, precise,
  goal/guided-goal, loop, queue, switch, slow, skillful, extended-context, computer, ratchet,
  prewalk, modelpreset, skills, secrets, schedule, jobs, wrapped, stats, perf, changelog,
  agents, git, local, hub, login/logout (use `omp login`); OMP's `titanium` palette.
- Generations on sessions: approval is only from an in-process client (the launch TUI or
  `omp -p`); a `serve` daemon's clients approve with `omp generations approve` on its host;
  `evaluate` does not re-run an already judged generation against newer regressions.
- DAP/tasks: socket/TCP adapters (dlv, js-debug server) refused; no child debug sessions,
  disassembly or memory ops. Interactive turns stay open while background tasks run (OMP
  ends the turn and follows up later); notices are plain user messages, not OMP's custom entry.
- AST/read: no image resizing or model-capability check, no PDF/notebook/archive reads,
  `ast_edit` writes without a preview step; only OMP's default matching mode; grammars are not
  bundled.
- Review leftovers: a literal `apiKey` in models.yml is readable by cells rooted over
  `~/.omp/agent`; an agent.db `-wal` created after startup is unguarded; session appends check
  file size only (small race with a concurrent OMP writer); a single huge line with a costly
  regex cannot be interrupted.
- OAuth/MCP: Anthropic OAuth shaping omits `Accept-Encoding: gzip, deflate, br, zstd`
  (libcurl advertises what it decodes), cache keepalive, session-learned demotions and
  Claude Code version adoption from `claude_code_version_too_old`; prompts are counted
  from the request's user messages (no steering/synthetic/peer origins; compaction
  summaries are user messages here); `ANTHROPIC_OAUTH_TOKEN` is not read. No other OAuth
  providers or device-code logins; MCP's legacy `sse` transport, `auth` blocks (stored MCP
  OAuth logins) and Claude/Cursor imports are not read.
- Cells: no `ctx.ui`, renderers, shortcuts, flags, `appendEntry` or timers; the system prompt's
  tool list is fixed at session open; host-run hooks have no CPU budget. `serve` loads the
  cells (and models.yml) of the directory it starts in, not of each client's cwd.
- web_search: hosted search covers the `anthropic` and `openai` groundings only (no `codex`,
  `gemini`, `xai`, `openrouter` engines, Copilot hosts or extension-owned search); its
  token usage is not journaled; no `ANTHROPIC_SEARCH_API_KEY`, server-side refusal
  fallback (`fallbacks: "default"`), OAuth's extra "web search capabilities" instruction
  or OpenAI error `type/code/param` details; the system instructions travel as one block;
  family names of `provider/model` entries are the provider, not the model's grounding.
  No keyless Parallel/Exa, scraped engines or per-provider timeouts.
- eval: Janet only — OMP's Python and JS kernels are intentionally not ported (slice 30).
- Migration (slice 37): Rust sessions are migrated only when named; JDN logs recorded no
  cwd, so they become sessions of the directory `omp migrate` runs in; the old daemon
  sessions' checkpoints are not attached to the new sessions; `ask --session NAME` no
  longer continues NAME across daemon restarts (use the OMP session id); the TUI's session
  list shows an open daemon session's name beside its id; `omp models --provider ID`
  (asks the endpoint) remains beside `omp models`.
- Codex: SSE only (no WebSocket transport, Responses Lite, `x-codex-turn-state`/models-etag
  sticky routing — response headers are not exposed — or attestation); the client version is
  the pin or the variable (no npm/disk record); no `/models?client_version=` discovery, so
  OMP's default `gpt-5.5` is not listed and selection skips Codex unless `--model` names one;
  no remote compaction, service tiers, access programs, stable-effort `configuration_update`,
  text verbosity, freeform `apply_patch` tools, orphan tool-pair repair, Harmony token
  escaping, routing-fields-first body order, zstd bodies, `wham` usage/limits, `persistent`
  effort or Codex-specific error retries; compaction summaries go without `:session-id`.
