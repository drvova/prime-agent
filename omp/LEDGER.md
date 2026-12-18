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

1. Wire the slices into the CLI/daemon/TUI: OMP sessions via `open-omp-context` (`-c` =
   `omp-latest-session`, `-r` = `omp-list-sessions`), registry via `omp-apply-providers`,
   settings via `omp-settings`/`setting`; daemon history reads the OMP file.
2. Wire `open-prompt` into `open-agent` (`:system`, `:hooks`, `ttsr-restore`), `expand-command`
   into CLI/TUI input, `skill://`/`rule://` reads into `read`.
3. CLI parity (`-p`, `-c`, `-r`, `--model`, `--thinking`), slash commands from files.
4. Compaction, subagent `task` tool, LSP/DAP, remaining tools, benchmarks vs OMP.

## Compatibility gaps (known)

- Everything in "Remaining". Sealed (AES-GCM, OS-keychain key) credential rows cannot be
  opened natively without OMP's keychain entry.
- OMP tools (slice 1): bash's timeout is capped by the session cell's 300 s wall limit; no
  artifact spill files (long output is elided, not saved); no background/PTY bash. Hashline:
  no block locators (`N*`), registers, `REM`/`MV`, or stale-tag relocation/recovery. Edit
  previews use a plain LCS diff without OMP's bracket-context rows. read: no images, PDFs,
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
