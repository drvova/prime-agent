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
  `tools/gen-catalog.py`, `store.odin` `native/uuid-v5`; test `codex.janet` on the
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
- Slice 4 — model catalog (`tools/gen-catalog.py` → generated `agent/cells/omp-catalog.janet`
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
  `@` imports), skills (`skill-body` for `skill://`), rules (incl. sticky `RULES.md`), slash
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

1. Hosted web search; remaining OMP slash commands; eval for py/js kernels (eval here is Janet).
2. Live verification against real providers (the sandbox gateway was rate-limited).
3. Self-improvement surface on OMP sessions (generations exist; propose/approve from the TUI).

## Compatibility gaps (known)

- Everything in "Remaining". Sealed (AES-GCM, OS-keychain key) credential rows cannot be
  opened natively without OMP's keychain entry.
- OMP tools (slice 1): bash's timeout is capped by the session cell's 300 s wall limit; no
  artifact spill files (long output is elided, not saved); no background/PTY bash. Hashline:
  no `REM`/`MV`, stale-tag relocation/recovery or seen-line guard; OMP's apply heuristics are
  not ported (echo/boundary repair, `>N*` landing rejection, parse-regression checks, bare-row
  auto-piping, duplicate-hunk coalescing, no-change loop diagnostics); invalid-range errors
  lack the "block at N" suggestion; block locators and preview context need the grammar
  installed (not bundled). read: no images, PDFs,
  notebooks, archives, URLs or `:conflicts`; a directory read ignores selectors. write: no
  shebang chmod. grep: no context lines or `[col N]`; regex is `core:text/regex` syntax.
  glob: OMP's space-separated pattern heuristic is not implemented.
- OMP data: OAuth rows are not used (reported); `!command` apiKeys are not run; an unset
  name-shaped `apiKey` variable is a gap, where OMP would send the name as a literal key.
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
- todo/ask/task: tasks complete synchronously (no background spawn + `wait`, `wake` ignored),
  max 6 per call, no per-call model/effort/schema, no model roles; ask has no images.
- LSP: no `rename_file`, workspace-wide diagnostics, lspmux, idle shutdown, file watching or
  server-specific heuristics.
- Image/packaging: stack traces from the embedded image name functions without line numbers
  (`OMP_ROOT` restores them); release binaries link libcurl, libsqlite3, zlib and
  libtree-sitter dynamically; Nix builds are not portable (release from CI's Ubuntu).
- TUI/commands: subagents keep the opening model after `/model`; tree moves, `/clear` and
  reopen restart the eval worker (definitions lost); `/tree` is a flat list without summaries
  or labels; OMP's other commands and its default `titanium` palette are not ported.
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
- OAuth/MCP: Anthropic OAuth shaping lacks the billing header, tool-name prefix and per-turn
  headers; refresh-on-401 retries once and only for agent.db logins (not a token variable);
  no other OAuth providers or device-code logins; MCP `disabledServers`, `sse`, `auth` blocks and
  Claude/Cursor imports are not read.
- Cells: no `ctx.ui`, renderers, shortcuts, flags, `appendEntry` or timers; the system prompt's
  tool list is fixed at session open; host-run hooks have no CPU budget; cells load on the
  launch path only (not `serve`/`tui`/`run`).
- web_search: no hosted (Anthropic/OpenAI server-tool) search, keyless Parallel/Exa, scraped
  engines or per-provider timeouts.
- Codex: SSE only (no WebSocket transport, Responses Lite, `x-codex-turn-state`/models-etag
  sticky routing — response headers are not exposed — or attestation); the client version is
  the pin or the variable (no npm/disk record); no `/models?client_version=` discovery, so
  OMP's default `gpt-5.5` is not listed and selection skips Codex unless `--model` names one;
  no remote compaction, service tiers, access programs, stable-effort `configuration_update`,
  text verbosity, freeform `apply_patch` tools, orphan tool-pair repair, Harmony token
  escaping, routing-fields-first body order, zstd bodies, `wham` usage/limits, `persistent`
  effort or Codex-specific error retries; compaction summaries go without `:session-id`.
