<p align="center">
  <a href="https://primeintellect.ai">
    <picture>
      <source media="(prefers-color-scheme: light)" srcset="https://github.com/user-attachments/assets/40c36e38-c5bd-4c5a-9cb3-f7b902cd155d">
      <source media="(prefers-color-scheme: dark)" srcset="https://github.com/user-attachments/assets/6414bc9b-126b-41ca-9307-9e982430cde8">
      <img alt="Prime Intellect" src="https://github.com/user-attachments/assets/6414bc9b-126b-41ca-9307-9e982430cde8" width="312" style="max-width: 100%;">
    </picture>
  </a>
</p>

<h3 align="center">
Prime Agent: A Self-Improving RLM Harness
</h3>

<p align="center">
  <a href="#install">Documentation</a> &bull;
  <a href="https://github.com/PrimeIntellect-ai/verifiers">Verifiers</a> &bull;
  <a href="https://github.com/PrimeIntellect-ai/prime-rl">PRIME-RL</a>
</p>

<p align="center">
  <a href="https://github.com/PrimeIntellect-ai/prime-agent/actions/workflows/ci.yml">
    <img src="https://github.com/PrimeIntellect-ai/prime-agent/actions/workflows/ci.yml/badge.svg" alt="CI" />
  </a>
  <a href="https://arxiv.org/abs/2608.23552">
    <img src="https://img.shields.io/badge/arXiv-2608.23552-b31b1b.svg" alt="arXiv" />
  </a>
</p>

<p align="center">
  <a href="https://trendshift.io/repositories/104249?utm_source=repository-badge&amp;utm_medium=badge&amp;utm_campaign=badge-repository-104249" target="_blank" rel="noopener noreferrer">
    <img src="https://trendshift.io/api/badge/repositories/104249" alt="PrimeIntellect-ai%2Fprime-agent | Trendshift" width="250" height="55" />
  </a>
</p>

> **Native OMP port.** [`omp/`](omp/README.md) holds `omp`, a separate product. It is a native
> port of [oh-my-pi](https://github.com/can1357/oh-my-pi) (an Odin host with an embedded Janet
> agent) that runs on OMP's own `~/.omp` data. To build it, run it or migrate to it from OMP,
> see [`omp/README.md`](omp/README.md); its progress is tracked in [`omp/LEDGER.md`](omp/LEDGER.md).
>
> **Native Prime Agent port.** [`odin-port/`](odin-port/README.md) holds `prime-odin`, the same
> Odin + Janet architecture applied to Prime Agent itself (its progress: [`odin-port/LEDGER.md`](odin-port/LEDGER.md)).
> The rest of this README is about the Rust Prime Agent in `crates/`.

## Install (drvova build)

This repository (`drvova/prime-agent`) publishes the Prime Agent (drvova build). Install it from a Linux shell (or Git Bash on Windows):

```bash
curl -fsSL https://github.com/drvova/prime-agent/releases/latest/download/install.sh | sh
```

On Windows, from PowerShell:

```powershell
irm https://github.com/drvova/prime-agent/releases/latest/download/install.ps1 | iex
```

The command is `prime`. For example, run `prime`, `prime --version` or `prime update`.

It installs side by side with the official `prime-agent` and never touches it. It keeps its own sessions, settings and logins in `~/.prime/agent-fork`, so `prime --continue` and `/resume` show only its own chats, never the ones the official build or the TypeScript Prime Agent keep in `~/.prime/agent`. Its first run copies your configuration (settings, logins, MCP servers, custom models, keybindings, skills) from `~/.prime/agent` once. Its daemon then copies your chats in the background the first time it starts, and `/resume` lists them when it's done. That copy never moves or links anything, and never overwrites a file the fork already has. `prime import-sessions` runs the import again, and `--skip` turns it off. Releases are published for Linux x64/arm64 and Windows x64. macOS builds aren't published. See [FORK.md](FORK.md) for `prime-switch` and the details.

Prime Intellect's own CLI is also called `prime`. The installer never replaces it. If it's already in `~/.local/bin`, the installer puts the fork's `prime` in `~/.local/share/prime-agent-fork/bin` and tells you which `prime` comes first on PATH.

### Releases

Every release is listed at [github.com/drvova/prime-agent/releases](https://github.com/drvova/prime-agent/releases). Releases are tagged `vX.Y.Z-drvova.N` and published automatically when CI passes on `main` and the shipped code changed. The commands above always install the latest release.

To install a specific release, set `PRIME_AGENT_VERSION` to its version (the tag without the leading `v`):

```bash
curl -fsSL https://github.com/drvova/prime-agent/releases/latest/download/install.sh | PRIME_AGENT_VERSION=0.10.3-drvova.2 sh
```

```powershell
$env:PRIME_AGENT_VERSION = "0.10.3-drvova.2"; irm https://github.com/drvova/prime-agent/releases/latest/download/install.ps1 | iex
```

Run `prime update` to move to the latest release, or `prime update --rollback` to go back to the version you had before.

Prime Agent is an open-source coding and research agent for general and long-running work. It is designed around two core abstractions:

- The **[Recursive Language Model (RLM)](https://www.primeintellect.ai/blog/rlm)** treats context as variables (*prompt-as-a-variable*) and tools like recursive subagents as function calls (*programmatic tool /sub-agent calling*) inside a persistent REPL.
- The **[Continual Harness](https://arxiv.org/abs/2605.09998)** stores supplemental prompts, memories, skill descriptions, and reusable subagent specifications as durable state that Prime Agent can refine through small, evidence-backed updates, local to the session by default.

## Install

Install the latest stable version with the one-command installer:

```bash
curl -fsSL https://app.primeintellect.ai/prime-agent/install.sh | sh
```

On Windows, install from PowerShell:

```powershell
irm https://app.primeintellect.ai/prime-agent/install.ps1 | iex
```

The Windows installer downloads the latest stable Windows x64 build and verifies its checksum before installation.

Builds are published for Linux (x64 and arm64) and Windows (x64). macOS builds are no longer published: the installer stops on a Mac, and an existing Mac install keeps its version (`prime-agent update` reports that no build is published for its platform).

## Why Prime Agent

Prime Agent combines a persistent Scheme control environment with durable harness state, so useful working context and reusable operating patterns can outlive a single chat window.

- **Everything is programmatic:** a persistent Scheme kernel, reached through the `eval` tool, is the built-in model tool; file operations, shell commands, tool use, subagents, and context management happen through code.
- **Subagents are built in:** `(rlm-spawn ...)` spawns real child agents for parallel or background work and returns their results programmatically.
- **The harness can improve:** `/refine` reviews the current trajectory and can apply small, evidence-backed updates to supplemental harness state. It never rewrites the immutable base system prompt, and recorded snapshots support rollback. It also reviews on its own after a compaction and every `autoRefine.turnInterval` settled turns (25), with a 20-minute cooldown; `"autoRefine": {"everyTurn": true}` reviews after every turn instead (a reflection per turn, one extra model call each), and `"autoRefine": {"enabled": false}` turns automatic reviews off. An automatic review and the refinement it approves go out on the session's own cached prompt, so the conversation is served from the provider's prompt cache instead of being sent again; `"autoRefine": {"sharedPrefix": false}` gives each call a request of its own, as before.
- **Skills can be executable:** skills in your user configuration may carry Scheme source that is loaded into the kernel; repository skills provide Markdown instructions without automatic code execution.
- **Sessions run in the background:** daemon-backed agents keep running when the terminal disconnects and can be reattached later.
- **Agents communicate directly:** running agents can exchange messages and orchestrate one another without routing everything through the user.
- **Long tasks keep moving:** automatic compaction, persistent goals, heartbeats, schedules, autonomous mode, and retained subagents preserve progress across turns and terminal sessions.

## Slack

Connect Slack from `/mcp` or run `/mcp login slack` inside Prime Agent to search
your workspace and use Slack tools. See the [Slack connector guide](docs/slack-mcp.md)
for OAuth setup and troubleshooting.

## Desktop computer use (Cua Driver)

Install [cua-driver](https://github.com/trycua/cua), then connect **Cua Driver**
from `/mcp` in one step to let the agent see and operate the desktop apps on
your computer through `cua/...` kernel functions. See the
[Cua Driver guide](docs/cua-driver.md) for setup and safety notes.

## Google Drive and Google Sheets

Connect Google's official Drive and Sheets MCP servers with your own Google
OAuth client: add them to `mcpServers` with `clientId`, `clientSecret`,
`callbackPort`, and `scopes`, then run `/mcp login <name>`. See the
[Google Drive and Google Sheets guide](docs/google-workspace-mcp.md) for the
Google Cloud setup and the tool mapping.

## MCP tools in the system prompt

The agent calls each MCP server's tools as kernel functions, `(server/tool argument: value)`.
The `mcpPromptDocs` setting chooses how much of the tool catalog (each server's tools as
they were when it last connected) the system prompt carries:

- `"catalog"` (default): each enabled server's function names.
- `"full"`: also each function's keywords and the first line of its tool's description.
- `"off"`: only the enabled servers' names; the agent lists a server's tools itself.

A server that connects or changes its tools during a session is announced in the output
of the cell that connected it, with an `[mcp]` line naming its functions.

## MCP result transforms

A server's `mcpServers` entry can list `resultTransforms`, built-in transforms applied
in order to each tool call's result before the agent sees it:

```json
"mcpServers": {
  "docs": {"type": "http", "url": "https://example.com/mcp",
           "resultTransforms": ["parse-json", {"pick": "/data/items"}, {"maxChars": 20000}]}
}
```

- `"parse-json"`: a text result that is JSON becomes that value.
- `"html-to-markdown"`: a text result that is HTML becomes Markdown.
- `{"pick": "/json/pointer"}`: the value at that JSON pointer (an error when absent).
- `{"maxChars": N}`: text longer than N characters is cut, with a note of how much.

An unknown transform fails the server with an error naming the built-ins. The agent
gets the untransformed result with `(mcp-call server tool arguments raw: #t)`.

## Shared MCP servers

Sessions and subagents running in one daemon share a stdio MCP server instead of each
starting its own copy, as long as they resolve it to the same configuration, environment
and working directory. Each session keeps its own calls, cancellations, resource
subscriptions and tool namespace; the server stops when the last session using it ends.
Set `"shared": false` in a stdio server's `mcpServers` entry to give every session its own
process. HTTP servers and servers an ACP client supplies are never shared.

## Clipboard over SSH and tmux

Prime Agent uses the local clipboard tool (such as `pbcopy`) when available. In tmux it asks the attached tmux client to forward a clipboard buffer if that client advertises the `Ms` capability. This works with tmux's default `set-clipboard external`, unlike application-origin OSC 52. Without tmux, remote copies request delivery using OSC 52. Terminal requests cannot confirm that your local clipboard changed, so Prime Agent reports them as unconfirmed.

Nested tmux servers and terminals may still block delivery. An outer tmux with `set-clipboard external` can reject the inner server's OSC 52. In that case, run `tmux set -s set-clipboard on` on the outer server, or use native terminal selection (Shift-drag in most terminals; Option-drag in iTerm2) followed by Cmd-C. macOS Terminal.app does not support OSC 52; iTerm2 requires its “Applications in terminal may access clipboard” setting.

## Custom certificate authorities

HTTPS requests trust your operating system's trust store together with the bundled Mozilla roots. For servers behind a custom CA, point `NODE_EXTRA_CA_CERTS` at a PEM bundle of your CA certificates — the same variable the Node/TypeScript build honors:

```bash
export NODE_EXTRA_CA_CERTS=/path/to/your-ca.pem
```

Each transport reads the variable once when its first client is initialized. The background daemon keeps the environment it started with, so run `prime-agent shutdown` after changing it.

## Getting Started

Start Prime Agent from the repository or directory you want it to work in:

```bash
cd /path/to/project
prime-agent
```

On first launch, run `/login` to choose a subscription or API-key provider. Prime Agent works in the current directory and can run commands and modify files there. Use a disposable clone, clean worktree, or another checkpoint you can inspect and restore.

> [!WARNING]
> Prime Agent executes model-generated Scheme and project commands with your user permissions. Its worker processes improve lifecycle isolation and recovery; they are **not** a security sandbox. Review changes and use trusted repositories, instructions, and skills only. Run untrusted code or instructions in an external sandbox or restricted environment.

Useful commands:

```bash
prime-agent agents                   # Browse running, idle, and saved sessions
prime-agent attach <agent>           # Reattach to a running session
prime-agent --resume [path|id]       # Browse sessions or resume one directly
prime-agent status                   # Inspect background service state
prime-agent doctor [--fix]           # Inspect or repair background services
prime-agent update [--force]         # Update Prime Agent
prime-agent shutdown [--force]       # Stop every agent, worker, and background service
```

### Rewind and code checkpoints

Press Esc twice with an empty editor (or run `/tree`) to open the session tree, pick a point, and choose what to put back:

- **Restore code and conversation** (the default): the conversation returns to that point and the files the agent changed since go back too, new files removed and deleted ones restored.
- **Restore conversation only**: the conversation moves and the files stay as they are.
- **Restore code only**: the files go back and the conversation stays.

Every turn checkpoints the working directory in a shadow git store under the agent directory (`checkpoints/`), never touching your own repository. A point inside a turn (a tool call, a reply) restores the workspace as it was before that turn. Files you changed outside the session since the agent's last turn are left alone and counted in the note; files your `.gitignore` excludes are not checkpointed. The note after a rewind says how many files were restored, that there was nothing to restore, or why the code could not be restored (for example, the directory is your home directory or too large to checkpoint). Navigating back to the point you left restores the abandoned files.

## Built for Long-Running Work
Prime Agent is built for long-running work, especially for evaluations in research. These features are available in the TUI, and when run autonomously.

- **Continual Harness:** `/refine` can persist focused, reviewable lessons as supplemental prompts, memories, reusable skill descriptions, or subagent specifications, with recorded refinement history. It does not replace packaging and reviewing new executable skills.
- **Direct agent-to-agent communication:** running agents and retained subagents can discover one another, exchange messages, and steer active work.
- **Daemon-backed continuity:** active sessions, kernel state, schedules, and subagents keep running when the terminal detaches and can be reattached later.
- **Heartbeats and schedules:** `/heartbeat`, `rlm_heartbeat`, and `prime-agent schedule` can re-enter a session periodically or at a specific time.
- **Persistent goals:** `/goal` keeps an objective and its progress active across turns until it is completed, paused, or cleared.
- **Bounded autonomous mode:** `/autonomous` continues within configured turn, token, and time budgets and can run user-defined quality gates. A passed gate checks only what that gate verifies; reaching a limit does not imply task success.

## Contributing

Start with a GitHub Discussion for [general questions](https://github.com/PrimeIntellect-ai/prime-agent/discussions/categories/general), [bug reports](https://github.com/PrimeIntellect-ai/prime-agent/discussions/categories/bug-reports), and [feature requests](https://github.com/PrimeIntellect-ai/prime-agent/discussions/categories/feature-requests). Maintainers promote accepted work into Issues, and pull requests are reviewed from maintainers and vouched contributors.

## License

Prime Agent is fully open source and released under the [MIT License](LICENSE).

## Citation

If you use this codebase in your research, please cite Prime Agent:

```bibtex
@article{karten2026prime,
  title={Prime Agent: A Self-Improving RLM Harness},
  author={Karten, Seth and Zhang, Alex L. and Thomas, Kevin and Müller, Sebastian and Bakouch, Elie and Auras, Daniel and Senghaas, Mika and Obeid, Fares and Dunas, Konstantin and Hagemann, Johannes and Jaghouar, Sami},
  journal={arXiv preprint arXiv:2608.23552},
  year={2026}
}
```

Available at [https://arxiv.org/abs/2608.23552](https://arxiv.org/abs/2608.23552).

### Automatic compaction settings

`/settings` exposes the global automatic compaction percentage in five-point steps,
with a 95% default. A saved off-grid percentage stays selectable. The effective
trigger also reserves room for retained history and summaries; the model's input
and requested-output ceiling always takes priority. Manual compaction budgets are
unchanged. The underlying `compaction.thresholdPercent` setting accepts 1–100,
including fractional values; project settings can override the global setting.

For per-model early compaction, use the existing provider-scoped
`modelOverrides.<id>.contextWindow` option in `models.json`, for example:

```json
{
  "providers": {
    "prime-inference": {
      "modelOverrides": {
        "your-model-id": { "contextWindow": 524288 }
      }
    }
  }
}
```

Use the actual model ID for your provider. This sets that model's effective context
window; it does not change every model's global compaction percentage.

`compaction.strategy` picks what stands in for the turns a compaction removes:
`"summary"` (the default) asks a model for a summary; `"stub"` (experimental) makes no
model call and writes a fixed stub from the removed rows instead: each prompt's first
line, each cell's first `;` comment line with its tool call id, and each final reply's
first line, with the previous compaction's text at its head. The removed rows stay in
the transcript, and the agent reads them back with `history-read`. A `/compact` that
names instructions still asks for a summary.

`compaction.native` (on by default; `false` turns it off) uses the provider's own
compaction where the session's model supports it: Anthropic's on-demand compaction for the
Claude models its compaction documentation lists, and OpenAI's `/responses/compact` for the
gpt-5, gpt-6, gpt-4.1 and o3 families on OpenAI's own API (a model's catalog
`compat.supportsNativeCompaction` overrides either list). The provider's compaction is kept
on the compaction row and sent back, in place of the summary text, on later requests to the
model that wrote it; any other model reads the readable summary. Claude's compaction is
readable and stands as the summary; OpenAI's is encrypted, so the session still writes its
own summary beside it (a second summary call). A request that fails or comes back without a
compaction falls back to the session's own summary.

`compaction.backgroundPercent` (85 by default, `0` turns it off) starts the summary
early, in the background: once the context passes that percentage of the point where
compaction fires, the summary is written while the agent keeps working, and the
compaction that comes due commits it at once instead of waiting for a summary call.
The summary covers the conversation as it was when it started; everything after that
stays verbatim behind it. A summary that no longer fits (the branch moved or was
compacted meanwhile, its call failed or was aborted, a `/compact` names instructions,
or what it would leave is still past that percentage) is thrown away and the
compaction summarizes as before. A summary thrown away is a model call spent for
nothing, and the turns written while it ran stay whole after the compaction, so the
compacted context starts larger; set `0` to keep every summary in the foreground.

A session left idle with such a summary ready compacts before its next prompt once its
prompt cache has expired (the cache warmer keeps it warm while that pays): the summary
was written at the end of the last turn, while the cache was still warm, and committing
it makes no model call, so the prompt sends the compacted context instead of re-sending
the whole conversation uncached. A summary still being written, or one that no longer
fits, is left for the compaction that comes due.

Summaries (compaction, background compaction and branch summaries) run on a fast model:
unless `auxiliaryModel` names one (`"provider/id"`), it is the cheapest model on the
session's own provider that costs less than the session model, fits the summary and has
auth. Set `"auxiliaryModel": "session"` to keep summaries on the session model.

### Prompt cache settings

On providers with explicit cache markers (Anthropic, and Claude on Bedrock), the
system prompt goes out as two cached blocks: the static layers every session shares,
then the session-specific tail. A new session or subagent on the same model reads the
static layers from the cache instead of writing them again.

- `cacheRetention`: `"short"` (default, the provider's five-minute cache) or `"long"`
  (one hour; cache writes cost 2x input instead of 1.25x). The `PI_CACHE_RETENTION`
  environment variable (`long` or `short`) overrides the setting.
- `cacheWarming`: `"active"` (default), `"idle"`, or `"off"`. Shortly before the cache
  entry expires, a waiting session re-sends its last request with a one-token reply to
  keep the cache alive, but only when the expected saving is at least $0.05: the cache
  write the next request avoids, weighted by how likely that request is, minus the
  refresh's own cache read. `active` warms only while the next request is near-certain:
  a tool, a background `bash()` job, or a subagent is still running, or a subagent is
  waiting on its parent. `idle` also warms an idle session, weighted at a 15% chance of
  a next turn. Warming stops after 60 minutes (30 when nothing is running) or 12
  refreshes, never delays a real request, and is cancelled the moment one starts.
  Requests that think on a fixed token budget are never warmed.
- `geminiExplicitCache`: `true` (default) or `false`. Gemini 3 and Gemini 2.5 on the
  Gemini API keep the system prompt and tool definitions in an explicit cache entry
  (`cachedContents`) for the session, so each request sends only the conversation and
  the cached part bills at the reduced cached rate. The entry lives as long as
  `cacheRetention` asks (five minutes for `short`, one hour for `long`), is extended
  while the session keeps using it, and is deleted when the session ends (a print run
  and the RPC mode included: their exit waits up to 10 s for the delete once the
  output is written; an interrupted run leaves the entry to its lifetime). It is made
  only for a prefix of at least 2,048 tokens (2.5) or 4,096 (3), on Google's own
  endpoint (not a custom `baseUrl` or Vertex); if Google refuses it, the request goes
  out uncached and the turn carries on.

### Spending limits

`costLimits` in the global settings (`~/.prime/agent/settings.json`; a project's
settings cannot lift it) puts a hard stop on spend, in USD:

```json
{ "costLimits": { "perSession": 5, "perDay": 20 } }
```

- `perSession`: a session's spend, its subagents' included.
- `perDay`: the spend of every session in the sessions folder on the local calendar
  day, the `today` total the `/usage` page shows.

Each is optional; unset means no limit. Once spend reaches a limit, the next model
request is refused before it starts: the turn ends with "Spending limit reached: $X of
$Y per session (costLimits.perSession)", the session stays open, and the session's
subagents stop at their next request too. Raise the limit in settings and send the next
prompt to continue. A notice warns once when spend passes 80% of a limit. Spend counts
the replies of the agent loop as they arrive; a limit is checked before each request,
never mid-reply, so one request can carry spend past it.

### Images on any model

`(attach-image path ask: "question")` shows an image and a question to a model that sees
images in a request of its own and returns its answer, without putting the image in the
session's context; it combines with `crop:`. It asks the session's model when that takes
images, else the `imageModel` setting's (`"imageModel": "anthropic/claude-sonnet-4-5"` in
settings.json). On a session whose model takes no images, a plain `(attach-image path)` has
the `imageModel` describe the image as text (all visible text verbatim, the layout, notable
details) and puts that description in the context instead. Both calls are billed to the
session. Without an image-capable model either way, `attach-image` says how to set
`imageModel`.

### Image budget settings

Providers cap the images one request carries: 100 on Anthropic, 20 on Bedrock, 500 on
OpenAI, 3,000 on Gemini, 8 on Mistral, and a conservative 20 on OpenAI-compatible
backends, with a per-image and a per-request size limit. Each request carries the
newest images that fit; an older image, or one too large, stands as a one-line
placeholder in that request only, and the transcript keeps it. The oldest go in steps of a tenth of the limit, so the prompt cache does not
break on every new screenshot. `images.maxInContext` lowers the count further, for
example `"images": {"maxInContext": 10}` sends at most the newest ten. Automatic
compaction counts each image the request sends at the provider's token cost (on Claude,
`width * height / 750`).

### Secret masking

What a cell hands back to the model (its output, value and error) has secret-like
values replaced with `[REDACTED:<kind>]` before the model reads it, and the
transcript stores the masked text: AWS access key ids, GitHub, Slack and `sk-` API
tokens, Google API keys, private key blocks, JSON Web Tokens, the value of an
env-style `NAME=value` line whose name says secret (`GITHUB_TOKEN=...`,
`export DB_PASSWORD=...`), and the credentials `auth.json` holds. A masked result
ends with a note counting the values masked. Files and commands are unchanged. To
turn it off, set `"maskSecrets": false` in the global settings (a project's settings
cannot).

### Provider auth descriptors

A `models.json` provider entry can declare how the provider authenticates with an
optional `auth` block. Without one, the provider keeps its usual API key (stored,
environment, or the entry's `apiKey`). Three strategies exist:

- `"api-key"`: the usual key. Use it to add a `sessionHeader` only.
- `"token-exchange"`: before inference calls, Prime Agent trades long-lived
  credentials from `auth.json` for a short-lived token at `tokenUrl`, and caches the
  token until shortly before it expires.
- `"oauth"`: you sign in once in the browser (or with a device code), and Prime
  Agent refreshes the access token before it expires. See
  [OAuth sign-in](#oauth-sign-in) below.

```json
{
  "providers": {
    "example-gateway": {
      "baseUrl": "https://gateway.example.com/v1",
      "api": "openai-completions",
      "auth": {
        "strategy": "token-exchange",
        "tokenUrl": "https://auth.example.com/v1/token",
        "method": "POST",
        "requestHeaders": { "x-account": "{{accountId}}" },
        "requestBody": {
          "refresh_token": "{{refresh}}",
          "account": "{{accountId}}",
          "org": "{{orgId}}"
        },
        "tokenPath": "/access_token",
        "refreshPath": "/refresh_token",
        "expiresInPath": "/expires_in",
        "header": { "name": "Authorization", "prefix": "Bearer " },
        "sessionHeader": "x-example-session",
        "timeoutMs": 10000
      },
      "models": [{ "id": "example-model" }]
    }
  }
}
```

The long-lived credentials live in `auth.json` under the same provider id:

```json
{
  "example-gateway": {
    "type": "token_exchange",
    "refresh": "<long-lived refresh credential>",
    "accountId": "acc_123",
    "orgId": "org_456"
  }
}
```

Fields:

- `tokenUrl` (required for `token-exchange`): must use `https`; plain `http` is
  accepted only for loopback hosts.
- `method`: `POST` (default), `PUT`, or `GET` (a `GET` carries no body).
- `requestHeaders` / `requestBody`: templates for the token request only. The
  placeholders are the stored credential fields `{{refresh}}`, `{{accountId}}`, and
  `{{orgId}}`; nothing else (such as environment variables) renders. The body is JSON,
  or form-encoded with `"requestEncoding": "form"` (string values only).
- `tokenPath`: a JSON pointer to the token in the response.
- `refreshPath` (optional): a JSON pointer to a rotated refresh credential in the
  response. For providers that issue a new refresh credential on every exchange and
  invalidate the old one: a non-empty string there replaces the stored `refresh` in
  `auth.json`, together with the new token. Without it, or when the response has no
  value there, the stored `refresh` is kept.
- `expiresAtPath` or `expiresInPath` (at most one): a JSON pointer to an absolute
  expiry (values at or above 10^12 are epoch milliseconds, smaller values epoch
  seconds) or to a lifetime in seconds. With neither, the token serves until the
  provider rejects it.
- `header`: how the token is attached (default `Authorization` with prefix
  `Bearer `). The token also fills the provider's own key slot.
- `sessionHeader` (any strategy): a header that carries the conversation's session id,
  the same on every request of one conversation.
- `timeoutMs`: the token request deadline, 1 to 60000 (default 10000).
- `fallback` (any strategy, optional): provider ids, in order, whose stored
  credential serves this provider's requests once its own usage quota is spent. See
  [Quota fallback](#quota-fallback) below.

The exchange runs only before inference calls, never at startup. Concurrent sessions
(including subagent workers) share one exchange per provider and account. When the
provider answers 401, the cached token is dropped and the call is retried once with a
fresh token; a second 401 is reported. A 429 reports the provider's reset time
(`Retry-After` or `x-ratelimit-reset*`) under the usual retry policy. An unknown field
or a malformed block is a `models.json` load error that names the provider.

#### Quota fallback

A provider can name other providers whose credential takes over when its own quota
is spent. Built-in providers take an `auth` block too, as a `models.json` provider
override; only the providers that declare `fallback` get it:

```json
{
  "providers": {
    "opencode": {
      "auth": { "strategy": "api-key", "fallback": ["opencode-go"] }
    }
  }
}
```

When a request fails with a usage-limit reset beyond `retry.provider.maxRetryDelayMs`
(the case that otherwise fails the turn at once), Prime Agent picks the first
listed provider that has a usable credential and serves the same model id, and
retries the request once, right away, with that provider's credential, base URL,
and API. The session keeps its provider and model; the retry status shows
`using opencode-go credential (opencode usage limit reached until 14:47 UTC)`.
Until that reset, later requests in the same process go straight to the fallback.
A fallback provider must list the model id (in its catalog or in `models.json`).
When no fallback can serve, or the fallback's quota is spent too, the turn fails
with the provider's own error and a note saying which fallback was tried.
Fallbacks are not chained: a fallback's own `fallback` is never followed. Each
entry must be a built-in or `models.json` provider other than the provider
itself, listed once, with no cycles.

#### OAuth sign-in

The `"oauth"` strategy lets any OAuth 2.0 provider sign in through the browser, with
no provider-specific code:

```json
{
  "providers": {
    "example-gateway": {
      "baseUrl": "https://gateway.example.com/v1",
      "api": "openai-completions",
      "auth": {
        "strategy": "oauth",
        "authorizationUrl": "https://auth.example.com/oauth/authorize",
        "deviceAuthorizationUrl": "https://auth.example.com/oauth/device/code",
        "tokenUrl": "https://auth.example.com/oauth/token",
        "clientId": "prime-agent-cli",
        "clientSecret": "EXAMPLE_GATEWAY_CLIENT_SECRET",
        "scopes": ["openid", "offline_access"],
        "redirect": { "port": 8976, "path": "/callback" },
        "audience": "https://gateway.example.com",
        "extraAuthParams": { "prompt": "consent" }
      },
      "models": [{ "id": "example-model" }]
    }
  }
}
```

Sign in with `prime-agent login example-gateway`, or pick the provider in `/login`.
Prime Agent opens the authorization page in your browser and always prints the URL
too. The sign-in uses the authorization code flow with PKCE (S256), and the callback
listens only on `127.0.0.1`. A callback whose `state` does not match is refused, and
the browser sign-in gives up after five minutes. When the provider has a
`deviceAuthorizationUrl` and no browser can open here (an SSH session or a host
without a display), or you pass `--device`, Prime Agent shows a code and a
verification URL to open on any device, then waits for you to finish there.

The tokens are stored in `auth.json` under the provider id, as an `oauth` credential
bound to the `tokenUrl` and `clientId` it was issued for. Before an inference call,
a token that expires within a minute is refreshed with the refresh token. A new
refresh token from the provider replaces the stored one. Concurrent sessions share
one refresh. When a refresh fails, the call fails with
`Sign in again: prime-agent login <provider>`. When the provider answers 401, the
token is refreshed once and the call is retried. `prime-agent logout <provider>`
removes the stored credential.

Fields:

- `authorizationUrl` (browser sign-in) and/or `deviceAuthorizationUrl` (device
  code): at least one is required. Each must use `https`; plain `http` is accepted
  only for loopback hosts.
- `tokenUrl` (required): the token endpoint for the code exchange, the device poll,
  and the refresh. Same `https` rule.
- `clientId` (required) and `clientSecret` (optional). The secret is a config value:
  an environment variable name, a `!command`, or a literal. It is resolved only when a
  token request is sent, and it is sent as `client_secret` in the form body.
- `scopes`: a list of scopes, sent space-separated.
- `redirect`: the loopback callback's `port` (default: a free port in 53700-53709) and
  `path` (default `/callback`). The redirect URI is `http://127.0.0.1:<port><path>`.
  Register it with the provider.
- `audience` and `extraAuthParams`: extra authorization (and device authorization)
  request parameters. `extraAuthParams` cannot set the parameters the sign-in sets
  itself (`state`, `redirect_uri`, `scope`, and so on).
- `tokenPath` (default `/access_token`), `refreshPath` (default `/refresh_token`),
  and `expiresInPath` (default `/expires_in`, optional in the response) or
  `expiresAtPath`: JSON pointers into the token response, as for `token-exchange`.
- `header`, `sessionHeader`, and `timeoutMs`: as for `token-exchange`.

### Connect-protocol providers

A provider that speaks the [Connect protocol](https://connectrpc.com/docs/protocol/) with
protobuf messages, rather than an OpenAI- or Anthropic-style JSON API, is added with
`"api": "connect-proto"` and a descriptor under the provider's `compat.connect`. The
descriptor is the whole wire contract: which service and method to call, which headers to
send, how the conversation fills the request message, and where a response message keeps
its text. No provider-specific code is involved, so any Connect service whose layout you
know can be described this way.

```jsonc
{
  "providers": {
    "example-connect": {
      "baseUrl": "https://chat.example.com",
      "api": "connect-proto",
      "apiKey": "EXAMPLE_API_KEY",
      "compat": {
        "connect": {
          "service": "example.chat.v1.ChatService",
          "method": "StreamChat",
          "headers": { "x-client-name": "prime-agent" },
          "dynamicHeaders": { "x-session-id": "{{sessionId}}" },
          "request": {
            "root": [
              { "name": "model", "field": 1, "type": "string", "from": "modelId" },
              { "name": "system", "field": 2, "type": "string", "from": "systemPrompt" },
              {
                "name": "messages", "field": 3, "type": "repeated message", "from": "messages",
                "fields": [
                  { "name": "role", "field": 1, "type": "varint", "from": "role",
                    "map": { "user": 1, "assistant": 2, "toolResult": 3 } },
                  { "name": "text", "field": 2, "type": "string", "from": "text" },
                  { "name": "toolCallId", "field": 3, "type": "string", "from": "toolCallId" }
                ]
              },
              {
                "name": "tools", "field": 4, "type": "repeated message", "from": "tools",
                "fields": [
                  { "name": "name", "field": 1, "type": "string", "from": "name" },
                  { "name": "description", "field": 2, "type": "string", "from": "description" },
                  { "name": "parameters", "field": 3, "type": "json", "from": "parameters" }
                ]
              }
            ]
          },
          "response": {
            "text": "1.2",
            "thinking": "1.1",
            "toolCalls": { "path": "2", "id": "1", "name": "2", "arguments": "3" },
            "usage": { "input": "3.1", "output": "3.2" },
            "done": "4"
          }
        }
      },
      "models": [{ "id": "example-model", "headers": { "x-extra": "1" } }]
    }
  }
}
```

The descriptor's keys:

- `service`, `method` (required): the call goes to `<baseUrl>/<service>/<method>`.
- `protocol` (default `connect-stream`): the wire protocol.
  - `connect-stream`: a server-streaming Connect call, its request and replies sent as frames
    and ended by an end-of-stream trailer.
  - `connect-unary`: one bare message each way (also what `"streaming": false` selects).
  - `connect-get`: a unary call as a GET, its message in the query
    (`?connect=v1&encoding=proto&base64=1&message=<base64url>`, with `&compression=gzip` under
    `gzip`), with no body.
  - `grpc-web`: binary gRPC-Web (`application/grpc-web+proto`, `x-grpc-web: 1`): enveloped
    frames each way, the reply ending in a trailers frame whose `grpc-status` other than `0`
    fails the turn with its `grpc-message`.
  - `connect-bidi`: a full-duplex call. The request message is the first frame of a streamed
    request body, and each turn's replies are read up to the `done` marker (required). When a
    turn ends in tool calls, the call stays open for the session's next turn, which sends each
    tool result as a later frame on the same stream (laid out by `followUp.root`, read against
    the request with `messages` holding only that result, or by `request.root` when there is
    no `followUp`). A turn that does not continue that way (another model, an edited
    conversation) opens a new call. Without a session id, the request side ends after its
    first message.
- `streaming`: the older switch between `connect-stream` (`true`) and `connect-unary`
  (`false`); one that contradicts `protocol` is a load error.
- `encoding` (`proto`, the default, or `json` for `connect-unary` and `connect-get`): `json`
  writes the request as protobuf's JSON mapping keyed by each field's `name` (a nested
  message an object, a repeated field an array, bytes as base64, numbers as JSON numbers), and
  reads the reply's paths as JSON keys joined by `.` (`"reply.text"`).
- `contentType` (default `application/connect+proto`, `application/proto` or
  `application/json` for a unary call, `application/grpc-web+proto` for gRPC-Web) and
  `compression` (`identity`, the default, or `gzip`): the encoding the request is sent in.
  Compressed reply frames are read as gzip whatever this says.
- `auth`: where the API key goes. Without it, `authorization: Bearer <apiKey>`.
  `{ "header": "x-api-key" }` sends the key alone in that header, and
  `{ "header": "authorization", "scheme": "Token" }` sends `Token <apiKey>`.
  `{ "none": true }` sends no key header (for a provider a signature alone authenticates);
  the request then goes out even with no API key configured.
- `headers`: sent on every request. The request's headers are layered, a later layer
  replacing an earlier one of the same name: the transport's own (the key as `auth` says, the
  content type, `connect-protocol-version: 1`, and on a streaming call
  `connect-accept-encoding: gzip`, plus the request's own encoding header under `gzip`), the descriptor's `headers`,
  the provider's `headers`, the model's `headers`, then `dynamicHeaders`. A descriptor
  default never replaces a header you set on the provider or the model.
- `dynamicHeaders`: headers whose values are filled per request from `{{sessionId}}`,
  `{{clientVersion}}` (the Prime Agent version), `{{modelId}}`, and values the request
  derives:
  - `{{sha256ApiKey}}`: the lowercase hex SHA-256 of the API key;
    `{{sha256ApiKey:<salt>}}` appends the salt (letters, digits, `_` and `-` only; an empty
    salt is the plain digest) to the key before hashing;
  - `{{uuid}}`: a random UUID, the same for every `{{uuid}}` of one request;
  - `{{timestampSeconds}}`: the request's time in unix seconds, the same instant its body's
    `timestampMillis` fields carry;
  - `{{checksumScramble}}`: that instant in units of 1,000 seconds, its low six bytes
    (big-endian) chained as `b[i] = ((b[i] ^ t) + i) & 0xff; t = b[i]` from `t = 165`, in
    unpadded base64url.
  - `{{timestampMillis}}` and `{{timestampIso8601}}`: the same instant in unix milliseconds,
    and as UTC ISO 8601 text with milliseconds (`2025-12-06T05:46:40.123Z`);
  - `{{sessionUuid}}`: the session's stable conversation id (below).
  - `{{sha256:<parts>}}` and `{{hmacSha256:<parts>}}`: a signature of the request as sent.
    `<parts>` is a comma-separated list from `method`, `path` (the URL path), `query` (the URL
    query, without `?`), `body` (the exact bytes of the HTTP body, a Connect envelope
    included), `timestampSeconds`, `timestampMillis` and `sessionId`, joined with `\n` in the
    order written. `sha256` is the plain digest; `hmacSha256` is keyed by the API key. The
    value is lowercase hex, or standard base64 with a `:base64` suffix
    (`{{hmacSha256:method,path,body:base64}}`). These headers are computed after the body is
    encoded, so the signature covers the bytes the server receives.

  A header whose placeholder has no value (a request with no session, or no API key for a
  key digest or an HMAC) is left out rather than sent empty. Any other placeholder is a load error.

  ```jsonc
  "dynamicHeaders": {
    "x-request-id": "{{uuid}}",
    "x-key-digest": "{{sha256ApiKey}}",
    "x-key-digest-salted": "{{sha256ApiKey:machineId}}",
    "x-scramble": "{{checksumScramble}}"
  }
  ```
- `request.root`: the request message's fields. Each field has a `name` (used in error
  messages), a protobuf field number `field`, a `type` (`string`, `bytes`, `bool`,
  `varint`, `json`, `fixed32`, `fixed64`, `sfixed32`, `sfixed64`, `sint32`, `sint64`,
  `float`, `double`, `repeated <scalar>`, `map<key,value>`, `message`, `repeated message`),
  and either a constant `value` or a source `from`. A `message` field nests `fields` read from the same item; a
  `repeated message` field writes one message per item of the list it names. A `json`
  field is written as a `google.protobuf.Struct`. A `varint` field read from a text source
  translates it through `map`. A field whose source has no value on an item (a user
  message has no `toolCallId`) is left out. The sources, by the item a field list reads:
  - the request: `modelId`, `systemPrompt`, `sessionId`, `maxTokens`, `reasoning` (the
    thinking level's name, such as `high`, through a `map`), `uuid`, `timestampMillis`,
    `timestampSeconds`, `timestampIso8601`, `sessionUuid`, and the lists `messages` and
    `tools`;
  - a message: `role` (`user`, `assistant` or `toolResult`), `text`, `thinking`,
    `toolCallId`, `toolName`, `isError`, `uuidPerItem`, and the lists `toolCalls`,
    `images` and `blocks`;
  - a tool call: `id`, `name`, `arguments` (a `json` field, or JSON text in a `string`
    field), `uuidPerItem`;
  - a tool: `name`, `description`, `parameters`, `uuidPerItem`;
  - an image (a message's `images`: a user turn's images and a tool result's, in order):
    `mimeType`, `data` (the image's bytes in a `bytes` field, its base64 text in a `string`
    field), `uuidPerItem`;
  - a block (a message's `blocks`, its content in order): `kind` (`text`, `image`,
    `toolCall`, `toolResult` or `thinking`, through a `map` into a `varint`), `text` (a text
    block's, or a tool result's joined text), `thinking`, `mimeType` and `data` (an image
    block's), `id` and `name` (a tool call's, or the call a tool result answers), `arguments`
    (a tool call's), `isError` (a tool result's), `uuidPerItem`. A source a block's kind does
    not have leaves the field out. A user turn's blocks are its text and images; an
    assistant's its thinking, text and tool calls; a tool result's one `toolResult` block and
    then its images.

  Three sources are generated by the request rather than read from the conversation, and
  always have a value: `uuid` is a random UUID (version 4, lowercase), drawn afresh for each
  field that reads it; `uuidPerItem` is a random UUID per message, tool call or tool, shared
  by that item's fields (a nested `message` field included); `timestampMillis` is the time the
  request was built, in unix milliseconds, as decimal text in a `string` field or the number in
  a `varint` field. Every `timestampMillis` field of one request carries the same instant, and
  no generated id repeats. Reading one outside the scope listed is a load error naming the
  source and the scope. `timestampSeconds` is the same instant in seconds (text or a number)
  and `timestampIso8601` the same instant as UTC ISO 8601 text with milliseconds.
  `sessionUuid` is a conversation id that stays the same across turns and restarts with
  nothing stored: the first 16 bytes of `sha256("prime-agent.connect.session:" +
  sessionId)`, with the UUID version 4 and variant bits set; a request with no session id
  has none. For example, a conversation id and a per-message id:

  ```jsonc
  { "name": "conversationId", "field": 23, "type": "string", "from": "uuid" },
  { "name": "messages", "field": 1, "type": "repeated message", "from": "messages",
    "fields": [{ "name": "id", "field": 13, "type": "string", "from": "uuidPerItem" }] }
  ```

  A field with `from` or `template` may give a `default`: the value written when its source
  (or a template placeholder) has no value on an item, instead of leaving the field out. A
  `string` field may take a `template` in place of `from` or `value`: its text with each
  `{{placeholder}}` replaced, and nothing else (no operators, functions or conditions). A
  placeholder names a source of the field's own item, a request source (from any depth), or
  `{{clientVersion}}`, `{{sha256ApiKey}}`, `{{sha256ApiKey:<salt>}}` or
  `{{checksumScramble}}` as headers define them; a number is written in decimal and a JSON
  value as its text. A constant is a field's `value`.

  ```jsonc
  { "name": "title", "field": 5, "type": "string",
    "template": "{{modelId}} @ {{timestampIso8601}} for {{sessionUuid}}" },
  { "name": "system", "field": 6, "type": "string", "from": "systemPrompt",
    "default": "You are helpful." }
  ```

  The scalar types write as protobuf does: `fixed32`/`fixed64` and `sfixed32`/`sfixed64` as
  little-endian fixed-width values, `sint32`/`sint64` as zigzag varints, `float`/`double` as
  IEEE 754, `bool` as 0 or 1. A number source (`maxTokens`, `timestampMillis`) fits any
  numeric type; a constant must fit its type's range. A `repeated <scalar>` field takes a
  constant list (`"value": [1, 300]`) or a source's one value as a one-item list; numbers and
  bools are written packed, as proto3 does, unless the field says `"packed": false`. A
  `map<key,value>` field (a string, bool or integer key; any scalar value) is written as one
  entry message per pair, from a constant object or a JSON-object source such as a tool call's
  `arguments`. Fields that share a `"oneof": "<group>"` write at most one of them: the first,
  in declaration order, that has a value. A group member after one that always has a value (a
  constant, a nested message, or a source every item has) could never be written and is a load
  error, as is a repeated or map field in a group.

  ```jsonc
  { "name": "temperature", "field": 1, "type": "float", "value": 0.5 },
  { "name": "stopIds", "field": 10, "type": "repeated varint", "value": [1, 300] },
  { "name": "labels", "field": 13, "type": "map<string,string>", "value": { "team": "core" } },
  { "name": "bySession", "field": 15, "type": "string", "from": "sessionId", "oneof": "target" },
  { "name": "byModel", "field": 16, "type": "string", "from": "modelId", "oneof": "target" }
  ```
- `response`: where each reply message keeps what the turn reads, as field-number paths
  (`"1.2"` is field 2 inside field 1). `text` is required; `thinking`, `toolCalls` (the
  path of each tool call message and, inside it, its `id`, `name` and JSON-text
  `arguments`; fragments with the same id are joined), `usage.input`, `usage.output` and
  `done` are optional. A usage count is a path to a varint, or `{ "path": "2.1", "type":
  "fixed32" }` naming its integer type (`varint`, `fixed32`, `fixed64`, `sfixed32`,
  `sfixed64`, `sint32`, `sint64`), read packed or unpacked. More of a reply can be read:
  - `text` may be a list of paths (`["1.2", "1.3"]`), their text joined in that order;
  - `errorMessage` and `errorCode`: paths to an error inside an ordinary reply message (a code
    may be a string or a varint); reading either ends the turn with `Connect response error:
    <code>: <message>`;
  - `stopReason`: `{ "path": "6", "map": { "1": "stop", "2": "length" } }`, the wire value (a
    string, or a varint as its decimal text) mapped to `stop`, `length`, `toolUse` or `error`
    (which fails the turn). The wire value is kept as the message's raw stop reason; an
    unmapped value is reported that way and leaves the stop reason as it was. A mapped stop
    reason wins over the `toolUse` a reply's tool calls would give;
  - `headers` and `trailers`: `{ "errorMessage": "<name>", "errorCode": "<name>", "usage": {
    "input": "<name>", "output": "<name>" } }` read the response headers, or the trailers (a
    streaming call's end-of-stream `metadata`, a unary call's `trailer-` headers), by name. An
    error there fails the turn; a usage count there is a decimal number. `deltaMode` says whether each reply carries the next piece of text
  (`delta`, the default) or all of it so far (`cumulative`).

A thinking level other than off needs a request field that reads `reasoning`; without one
the request is refused with a message saying so. An end-of-stream trailer that reports an
error fails the turn with that error, and so does a stream that stops with neither a
`done` marker nor a trailer. A missing or malformed descriptor is a `models.json` load
error naming the key at fault (`compat.connect.response: unknown field ...`).

### Provider request limits and API key pools

Many sessions and subagents in one daemon share each provider's rate limits. Requests
already wait for a permit that adapts to the provider's rate-limit headers and to 429/529
answers; two settings and an environment variable add to that.

A global `providerLimits` setting caps how many requests to one provider run at once
across the whole process (every session and subagent). Requests beyond the cap wait their
turn, first come first served; a request stopped while it waits leaves the queue. Unset
(the default) means no cap:

```json
{
  "providerLimits": {
    "anthropic": { "maxConcurrent": 4 },
    "openai": { "maxConcurrent": 8 }
  }
}
```

A global `subagentMaxConcurrent` setting caps how many subagents run a turn at once across
the daemon (default 16; `0` means no cap). Subagents beyond the cap wait their turn, first
come first served. A subagent waiting on its own children or on a message gives its place
up while it waits, so a fan-out wider than the cap, at any depth, still finishes:

```json
{ "subagentMaxConcurrent": 8 }
```

To use several API keys for one provider, list them comma-separated in the provider's key
variable with an `S` added: `ANTHROPIC_API_KEYS`, `OPENAI_API_KEYS`, `OPENROUTER_API_KEYS`,
and so on. Requests take the keys in turn. When a key is answered with 429 (or 529 with a
requested wait), it rests until the provider's reset (`retry-after`, or the reset of the
exhausted `x-ratelimit-*` / `anthropic-ratelimit-*` window), and the request is sent again
at once with another key; only when every key is resting do requests wait, up to a minute,
for the first to come back. A key answered with 401 or 403 is skipped until the process
restarts, and the daemon log names the provider and the key's position in the list (never
the key). Rotation applies when the key a request resolves to is one of the listed keys:
a key from the single-key variable (`ANTHROPIC_API_KEY`) or from `auth.json` takes part
only when it is also in the list. A session created with its own API key, a `--api-key`,
or a named credential pinned to the session always uses that key alone.
