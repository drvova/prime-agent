# pa-telemetry

Modular telemetry: the event schema, queueing/batching, sinks, and the
pseudonymous installation identity for Prime Agent product analytics.

## Scope

- `Properties`: primitive-only property maps (the privacy boundary — strings,
  numbers, booleans, null; structured values are rejected at insertion).
- `TelemetryEvent`: `{id, name, timestamp, properties}` records.
- `TelemetryClient`: non-blocking `track(event, properties)`, `flush`,
  `shutdown`. One background worker, capped queue (drop-oldest), batched
  flush (size + interval + explicit), fan-out to every sink. Best-effort by
  contract: never blocks, never panics, never fails the agent.
- `TelemetrySink` trait + shipped sinks: `AnalyticsSink` (the one product
  destination: the TS endpoint `ANALYTICS_ENDPOINT` and wire format
  `{installation_id, events: [{id, name, timestamp, properties}]}`, no
  credentials, 1.5s timeout; the platform backend forwards to PostHog),
  `FileSink` (local JSONL transparency mirror at `<agentDir>/telemetry.jsonl`),
  `NoopSink` (opt-out fast path), `MockSink` (tests, also re-exported for
  downstream crate tests).
- The kernel capabilities' standalone adoption events: one rule file per capability under
  `src/catalog/capabilities/`, holding the events that capability's manifest
  (`crates/pa-core/src/kernel/capabilities/<name>.toml`) claims (a pair that shares one event
  shares one file: todo+ask, notify+model, resource_reload+settings, mcp+session; fs owns six
  events, bash, core and ctx two each; the web search counts ride `agent session ended`, whose
  rule stays in the catalog), listed in emission order as
  `CAPABILITY_EVENTS_BEFORE_SESSION_END` / `CAPABILITY_EVENTS_AFTER_SESSION_END`, which
  pa-core's generic capability counter emits as they stand: a rule's counted properties in rule
  order, then its derived ones.
- The `agent run completed` harness properties (pa-core `run_metrics`): `end_reason` (the
  `stop_reason` words plus `empty`, `loop_guard`, `context_unreducible` and `turn_budget`), `eval_cell_count`,
  `eval_cell_duration_ms`, `output_limit_continuation_count`, `stalled_reply_recovery_count`, `stream_drop_continuation_count`, `subagent_spawn_count`, `cache_read_break_count`, `cache_hit_percent`,
  `stub_compaction_count` (compactions under `compaction.strategy: "stub"`),
  `background_compaction_started_count`/`_used_count`/`_discarded_count` (summaries started
  ahead of the threshold under `compaction.backgroundPercent`, then adopted or discarded),
  `idle_compaction_count` (prepared summaries committed before a prompt that found the
  prompt cache expired), `fast_model_summary_count` (compaction summaries that ran on the default fast
  model, `auxiliaryModel` unset), `native_compaction_count` (compaction summaries the provider's
  own compaction wrote; `provider_category` names the provider)
  and `compaction_context_percent_min`/`_max`, beside the existing token split
  (`input_tokens` is the uncached input).
- `install_id`: `<agentDir>/telemetry.json` `{version, installationId}`,
  exclusive 0600 create, validated on load (TS parity).
- The TS boolean env parsing (`parse_bool_override`); the opt-out
  precedence (`PI_OFFLINE`, `DO_NOT_TRACK`, `PRIME_AGENT_TELEMETRY`,
  settings) lives in pa-core's `telemetry_switch`.

## Non-goals

- No settings reading: the enabled/disclosure flow is owned by pa-core
  settings + pa-cli wiring (this crate only answers "does the environment
  override?").
- No event emission from this crate: seams live in pa-core/pa-runtime/pa-cli,
  which call `track` with schema-documented events.
- No prompt/session content, tool arguments, file paths, or user identity —
  by construction (primitives-only properties).
- No retries or delivery guarantees: batches are best-effort and offline-safe
  (dropped on failure), matching the TS product.

## Public API

- `TelemetryClient` / `TelemetryClientConfig` (`track`, `flush`, `shutdown`,
  `dropped_count`, `install_id`, `spawn`)
- `TelemetrySink` trait, `SinkOutcome`
- `Properties`, `TelemetryEvent`
- `install_id(agent_dir)`
- `parse_bool_override(value)`, `existing_install_id(agent_dir)`
- Sinks: `AnalyticsSink` (+ `ANALYTICS_ENDPOINT`), `FileSink`, `NoopSink`, `MockSink`
  (+ `RecordedBatch`)
- `CAPABILITY_EVENTS_BEFORE_SESSION_END`, `CAPABILITY_EVENTS_AFTER_SESSION_END`: the capability
  rule files' events (`&[&EventRule]`), in the order pa-core emits them around
  `agent session ended`.
- `AnalyticsSink::new(endpoint)` and `with_timeout(endpoint, duration)` retain
  their default HTTP clients. `with_http_builder(endpoint, builder)` lets the
  caller supply its trust configuration while retaining the product timeout;
  pa-core composition supplies the shared extra-CA builder without adding a
  workspace dependency to this leaf crate.

## Placement

Depends on no workspace crate (sits beside pa-types at the bottom of the
dependency graph). Consumers: pa-core, pa-runtime, pa-cli.
