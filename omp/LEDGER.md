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

1. OMP tool cells: read (selectors, hashline tags XXH32/16), edit (replace + hashline), write,
   grep, glob, bash; output limits and notices as OMP formats them.
2. OMP sessions (v3 JSONL tree, title slot), `~/.omp/agent` layout, config.yml, models.yml,
   agent.db credentials (plaintext rows; sealed rows reported as a gap).
3. System prompt: AGENTS.md/CLAUDE.md discovery, skills, rules, TTSR stream rules.
4. CLI parity (`-p`, `-c`, `-r`, `--model`, `--thinking`), slash commands from files.
5. Compaction, subagent `task` tool, LSP/DAP, remaining tools, benchmarks vs OMP.

## Compatibility gaps (known)

- Everything in "Remaining". Sealed (AES-GCM, OS-keychain key) credential rows cannot be
  opened natively without OMP's keychain entry.
