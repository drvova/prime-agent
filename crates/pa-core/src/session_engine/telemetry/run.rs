//! The run state machine: each agent event's step, the run's trigger, and
//! the finalize that emits `agent run completed`.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use pa_agent::types::{AgentEvent, AssistantMessage, StopReason};
use pa_telemetry::{base_properties, RunTrigger, TelemetryClient, ToolCategory};
use serde_json::Value;

use super::classify::{error_category, model_category, opt_value, provider_category, run_outcome};
use super::{
    observe_turn_boundary, sever_off_period_run, uuid, ActiveRun, BackgroundCompactionCounts,
    LoopGuardCounts, TelemetryState, UsageTotals,
};
use crate::session_engine::error_classify::classify_error_message;
use crate::session_engine::provider_retry::{provider_stream_failure_kind, REPETITION_LOOP_KIND};

/// One agent event → state machine step; split out so tests can drive
/// scripted sequences without a live agent.
pub(super) fn handle_event(
    client: &TelemetryClient,
    execution_mode: &str,
    state: &Arc<Mutex<TelemetryState>>,
    event: AgentEvent,
) {
    let mut state = state.lock().expect("telemetry state poisoned");
    // The switch is asked at the turn boundaries only: a run or turn
    // start refreshes the cached decision, every other event consults
    // the cache, and the client's flush drops everything queued while
    // the switch is off. While recording is off nothing records, and the
    // run severs: its facts never enter the aggregates, so a later
    // enable can neither complete it nor merge the next run into it.
    if matches!(event, AgentEvent::AgentStart | AgentEvent::TurnStart) {
        observe_turn_boundary(&mut state);
        if !state.recording {
            return;
        }
    } else if !state.recording {
        sever_off_period_run(&mut state);
        return;
    }
    let now = (state.now)();
    match event {
        AgentEvent::AgentStart => {
            // A retried attempt continues its turn's run (TS keeps one run
            // across `auto_retry_start`: `activeRun ??= ...`).
            if let Some(run) = state.active_run.as_mut().filter(|run| run.retry_pending) {
                run.retry_pending = false;
                run.ended = false;
                run.ended_at = None;
                // The failed call is behind a retry now: the run's cost
                // stays reported (with the failed attempts' usage
                // included) unless the final attempt fails too.
                run.usage_complete = true;
                return;
            }
            // The previous run finalizes here (not at AgentEnd): a post-run
            // compaction drained in between must land in that run.
            finalize_run_locked(client, execution_mode, &mut state);
            let run_index = state.totals.run_count + 1;
            state.active_run = Some(ActiveRun {
                started_at: now,
                ended: false,
                ended_at: None,
                first_turn_started_at: None,
                first_model_event_ms: None,
                visible_ttft_ms: None,
                current_turn_started_at: None,
                model_latency_ms: 0,
                max_model_latency_ms: 0,
                turn_count: 0,
                tool_call_count: 0,
                tool_error_count: 0,
                compaction_count: 0,
                retry_count: 0,
                usage: UsageTotals::default(),
                last_assistant: None,
                retry_pending: false,
                run_id: uuid(),
                run_index,
                trigger_pending: true,
                trigger: RunTrigger::Unknown,
                first_reasoning_ms: None,
                run_to_first_text_ms: None,
                tool_duration_ms: 0,
                retry_wait_ms: 0,
                max_stream_gap_ms: None,
                last_stream_event_at: None,
                successful_model_call_count: 0,
                usage_complete: true,
                cost_usd: 0.0,
                model_latencies: Vec::new(),
                model_error_count: 0,
                error_category_counts: std::collections::BTreeMap::new(),
                compaction_duration_ms: 0,
                stub_compaction_count: 0,
                background_compactions: BackgroundCompactionCounts::default(),
                fast_model_summary_count: 0,
                native_compaction_count: 0,
                tool_summary: HashMap::new(),
                loop_guard: LoopGuardCounts::default(),
                cache_prefix_breaks: 0,
                cache_prefix_break_bytes: 0,
            });
        }
        AgentEvent::MessageStart { message } => {
            if message.role() == "user" {
                state.totals.prompt_count += 1;
                // A prompt-run's user message lands right after
                // `AgentStart`: the run's trigger is a fresh prompt.
                resolve_trigger(&mut state, RunTrigger::Prompt);
            }
        }
        AgentEvent::TurnStart => {
            if let Some(run) = state.active_run.as_mut() {
                if run.first_turn_started_at.is_none() {
                    run.first_turn_started_at = Some(now);
                }
                run.current_turn_started_at = Some(now);
                run.turn_count += 1;
            }
        }
        AgentEvent::MessageUpdate {
            assistant_message_event,
            ..
        } => {
            if state.active_run.is_some() {
                // A continuation-run's first event is a model event (no
                // user message ever lands inside it): the retry/goal
                // re-entry disambiguates the trigger.
                resolve_trigger(&mut state, RunTrigger::Continuation);
                let Some(run) = state.active_run.as_mut() else {
                    return;
                };
                if run.first_model_event_ms.is_none() {
                    if let Some(first_turn) = run.first_turn_started_at {
                        run.first_model_event_ms = Some(now.saturating_sub(first_turn));
                    }
                }
                if run.visible_ttft_ms.is_none() {
                    if let Some(first_turn) = run.first_turn_started_at {
                        let is_text_delta = matches!(
                            assistant_message_event.as_ref(),
                            pa_agent::stream::AssistantMessageEvent::TextDelta { delta, .. } if !delta.is_empty()
                        );
                        if is_text_delta {
                            run.visible_ttft_ms = Some(now.saturating_sub(first_turn));
                        }
                    }
                }
                if run.run_to_first_text_ms.is_none() {
                    let is_text_delta = matches!(
                        assistant_message_event.as_ref(),
                        pa_agent::stream::AssistantMessageEvent::TextDelta { delta, .. } if !delta.is_empty()
                    );
                    if is_text_delta {
                        run.run_to_first_text_ms = Some(now.saturating_sub(run.started_at));
                    }
                }
                if run.first_reasoning_ms.is_none() {
                    let is_reasoning_delta = matches!(
                        assistant_message_event.as_ref(),
                        pa_agent::stream::AssistantMessageEvent::ThinkingDelta { delta, .. } if !delta.is_empty()
                    );
                    if is_reasoning_delta {
                        if let Some(first_turn) = run.first_turn_started_at {
                            run.first_reasoning_ms = Some(now.saturating_sub(first_turn));
                        }
                    }
                }
                if let Some(last) = run.last_stream_event_at {
                    let gap = now.saturating_sub(last);
                    run.max_stream_gap_ms =
                        Some(run.max_stream_gap_ms.map_or(gap, |max| max.max(gap)));
                }
                run.last_stream_event_at = Some(now);
            }
        }
        AgentEvent::MessageEnd { message } => {
            if let pa_agent::types::AgentMessage::Standard(pa_agent::types::Message::Assistant(
                assistant,
            )) = message
            {
                // A continuation-run without stream events (a non-streamed
                // response) still disambiguates at its first assistant
                // message end.
                resolve_trigger(&mut state, RunTrigger::Continuation);
                let is_error = assistant.stop_reason == StopReason::Error;
                let repetition_loop = provider_stream_failure_kind(&assistant).as_deref()
                    == Some(REPETITION_LOOP_KIND);
                let category = error_category(Some(&assistant))
                    .as_str()
                    .and_then(|category| {
                        pa_telemetry::ERROR_CATEGORIES
                            .iter()
                            .find(|known| **known == category)
                            .copied()
                    });
                let cost_total = assistant.usage.cost.total;
                if state.active_run.is_some() {
                    state.meter.request(&assistant);
                }
                if let Some(run) = state.active_run.as_mut() {
                    run.usage.add(&assistant.usage);
                    run.last_assistant = Some(assistant);
                    if let Some(turn_started) = run.current_turn_started_at.take() {
                        let latency = now.saturating_sub(turn_started);
                        run.model_latency_ms += latency;
                        run.max_model_latency_ms = run.max_model_latency_ms.max(latency);
                        run.model_latencies.push(latency);
                    }
                    if is_error {
                        run.usage_complete = false;
                        run.model_error_count += 1;
                        if repetition_loop {
                            run.loop_guard.trips += 1;
                        }
                        if let Some(category) = category {
                            *run.error_category_counts.entry(category).or_default() += 1;
                        }
                    } else {
                        run.successful_model_call_count += 1;
                    }
                    run.cost_usd += cost_total;
                }
            }
        }
        AgentEvent::ToolExecutionStart { tool_call_id, .. } => {
            state.tool_starts.insert(tool_call_id, now);
        }
        AgentEvent::ToolExecutionEnd {
            tool_call_id,
            tool_name,
            result,
            is_error,
        } => {
            let started_at = state.tool_starts.remove(&tool_call_id);
            let duration_ms = started_at.map_or(0, |start| now.saturating_sub(start));
            let category = ToolCategory::from_tool_name(&tool_name);
            if state.active_run.is_some() {
                state
                    .meter
                    .tool_result(&tool_name, is_error, &result.details);
            }
            if let Some(run) = state.active_run.as_mut() {
                run.tool_call_count += 1;
                if is_error {
                    run.tool_error_count += 1;
                }
                run.tool_duration_ms += duration_ms;
                let tool_stats = run.tool_summary.entry(category).or_default();
                tool_stats.calls += 1;
                tool_stats.failures += u64::from(is_error);
                tool_stats.duration_ms += duration_ms;
                tool_stats.max_duration_ms = tool_stats.max_duration_ms.max(duration_ms);
            }
        }
        AgentEvent::AgentEnd { .. } => {
            if let Some(run) = state.active_run.as_mut() {
                run.ended = true;
                run.ended_at = Some(now);
            }
        }
        // TurnEnd carries no facts the TS subscriber used (turn_count comes
        // from TurnStart); ToolExecutionUpdate is mid-execution progress.
        // Both are still run-scoped events: while the cached decision is
        // off they sever (a tool whose execution spans an opt-out observed
        // at a boundary never counts into a surviving run).
        AgentEvent::TurnEnd { .. }
        | AgentEvent::ToolExecutionUpdate { .. }
        | AgentEvent::ToolExecutionProgress { .. } => {}
    }
}

/// Record the run's trigger the first time it disambiguates.
fn resolve_trigger(state: &mut TelemetryState, trigger: RunTrigger) {
    if let Some(run) = state.active_run.as_mut().filter(|run| run.trigger_pending) {
        run.trigger_pending = false;
        run.trigger = trigger;
    }
}

/// Finalize the active run and emit `agent run completed`.
pub(super) fn finalize_run(
    client: &TelemetryClient,
    execution_mode: &str,
    state: &mut TelemetryState,
) {
    finalize_run_locked(client, execution_mode, state);
}

fn finalize_run_locked(client: &TelemetryClient, execution_mode: &str, state: &mut TelemetryState) {
    let Some(mut run) = state.active_run.take() else {
        return;
    };
    let now = (state.now)();
    let run_end = run.ended_at.unwrap_or(now);
    let metrics = state
        .meter
        .finish_run(run_end.saturating_sub(run.started_at));
    let outcome = run_outcome(run.last_assistant.as_ref());
    state.totals.run_count += 1;
    state.totals.tool_call_count += run.tool_call_count;
    state.totals.compaction_count += run.compaction_count;
    match outcome {
        "success" => state.totals.successful_run_count += 1,
        "aborted" => state.totals.aborted_run_count += 1,
        _ => state.totals.failed_run_count += 1,
    }
    state.totals.usage.merge(&run.usage);

    state.totals.retry_count += run.retry_count;
    state.totals.model_error_count += run.model_error_count;

    let mut properties = base_properties(execution_mode);
    properties.set("session_id", Value::from(state.session_id.as_str()));
    properties.set("outcome", Value::from(outcome));
    properties.set(
        "duration_ms",
        Value::from(run_end.saturating_sub(run.started_at)),
    );
    properties.set("visible_ttft_ms", opt_value(run.visible_ttft_ms));
    properties.set("first_model_event_ms", opt_value(run.first_model_event_ms));
    properties.set("model_latency_ms", Value::from(run.model_latency_ms));
    properties.set(
        "max_model_latency_ms",
        Value::from(run.max_model_latency_ms),
    );
    properties.set("model_call_count", Value::from(run.usage.model_call_count));
    properties.set("turn_count", Value::from(run.turn_count));
    properties.set("tool_call_count", Value::from(run.tool_call_count));
    properties.set("tool_error_count", Value::from(run.tool_error_count));
    properties.set("input_tokens", Value::from(run.usage.input));
    properties.set("output_tokens", Value::from(run.usage.output));
    properties.set("cache_read_tokens", Value::from(run.usage.cache_read));
    properties.set("cache_write_tokens", Value::from(run.usage.cache_write));
    properties.set("total_tokens", Value::from(run.usage.total_tokens));
    properties.set("compaction_count", Value::from(run.compaction_count));
    properties.set(
        "stub_compaction_count",
        Value::from(run.stub_compaction_count),
    );
    properties.set(
        "background_compaction_started_count",
        Value::from(run.background_compactions.started),
    );
    properties.set(
        "background_compaction_used_count",
        Value::from(run.background_compactions.used),
    );
    properties.set(
        "background_compaction_discarded_count",
        Value::from(run.background_compactions.discarded),
    );
    properties.set(
        "idle_compaction_count",
        Value::from(run.background_compactions.idle),
    );
    properties.set(
        "fast_model_summary_count",
        Value::from(run.fast_model_summary_count),
    );
    properties.set(
        "native_compaction_count",
        Value::from(run.native_compaction_count),
    );
    properties.set("retry_count", Value::from(run.retry_count));
    properties.set("loop_guard_trip_count", Value::from(run.loop_guard.trips));
    properties.set(
        "loop_guard_retry_count",
        Value::from(run.loop_guard.retries),
    );
    properties.set(
        "loop_guard_tool_repeat_nudge_count",
        Value::from(run.loop_guard.tool_repeat_nudges),
    );
    properties.set(
        "cache_prefix_break_count",
        Value::from(run.cache_prefix_breaks),
    );
    properties.set(
        "cache_prefix_break_bytes",
        Value::from(run.cache_prefix_break_bytes),
    );
    properties.set(
        "provider_category",
        Value::from(provider_category(
            run.last_assistant.as_ref().map(|m| m.provider.as_str()),
        )),
    );
    properties.set(
        "model_category",
        Value::from(
            run.last_assistant
                .as_ref()
                .map_or("unknown", |m| model_category(&m.model)),
        ),
    );
    properties.set(
        "error_category",
        error_category(run.last_assistant.as_ref()),
    );
    properties.set("run_id", Value::from(run.run_id.as_str()));
    properties.set("run_index", Value::from(run.run_index));
    properties.set("trigger", Value::from(run.trigger.as_str()));
    properties.set(
        "stop_reason",
        Value::from(stop_reason(run.last_assistant.as_ref())),
    );
    properties.set("terminal_outcome", Value::from(terminal_outcome(outcome)));
    properties.set(
        "successful_model_call_count",
        Value::from(run.successful_model_call_count),
    );
    if run.usage.model_call_count > 0 {
        properties.set("usage_complete", Value::from(run.usage_complete));
    }
    if run.usage_complete && run.usage.model_call_count > 0 && run.cost_usd > 0.0 {
        // Estimated cost requires known pricing and complete usage; otherwise
        // null (the conservative direction).
        properties.set("estimated_cost_usd", Value::from(run.cost_usd));
    }
    if run.last_assistant.as_ref().map(|m| m.stop_reason) == Some(StopReason::Error) {
        properties.set(
            "error_subtype",
            Value::from(
                classify_error_message(
                    run.last_assistant
                        .as_ref()
                        .and_then(|m| m.error_message.as_deref())
                        .unwrap_or_default(),
                )
                .subtype,
            ),
        );
    }
    properties.set("first_reasoning_ms", opt_value(run.first_reasoning_ms));
    properties.set("run_to_first_text_ms", opt_value(run.run_to_first_text_ms));
    properties.set("tool_duration_ms", Value::from(run.tool_duration_ms));
    properties.set("retry_wait_ms", Value::from(run.retry_wait_ms));
    properties.set("max_stream_gap_ms", opt_value(run.max_stream_gap_ms));
    properties.set(
        "compaction_duration_ms",
        Value::from(run.compaction_duration_ms),
    );
    properties.set(
        "model_latency_p50_ms",
        opt_value(median(&mut run.model_latencies)),
    );
    properties.set("model_error_count", Value::from(run.model_error_count));
    if metrics.bash_waits_completed + metrics.bash_waits_yielded > 0 {
        properties.set(
            "bash_wait_completed_count",
            Value::from(metrics.bash_waits_completed),
        );
        properties.set(
            "bash_wait_yielded_count",
            Value::from(metrics.bash_waits_yielded),
        );
    }
    // The harness metrics (`crate::session_engine::run_metrics`): input_tokens above is the
    // uncached split already.
    properties.set("end_reason", Value::from(metrics.end_reason.as_str()));
    properties.set("eval_cell_count", Value::from(metrics.eval_cells));
    properties.set(
        "output_limit_continuation_count",
        Value::from(metrics.output_limit_continuations),
    );
    properties.set(
        "stalled_reply_recovery_count",
        Value::from(metrics.stalled_reply_recoveries),
    );
    properties.set(
        "stream_drop_continuation_count",
        Value::from(metrics.stream_drop_continuations),
    );
    properties.set("eval_cell_duration_ms", Value::from(metrics.eval_cell_ms));
    if let Some(spawns) = metrics.subagent_spawns {
        properties.set("subagent_spawn_count", Value::from(spawns));
    }
    if let Some(breaks) = metrics.cache_breaks {
        properties.set("cache_read_break_count", Value::from(breaks));
    }
    if let Some(rate) = metrics.cache_hit_rate {
        properties.set("cache_hit_percent", Value::from(rate * 100.0));
    }
    let percents = metrics
        .compactions
        .iter()
        .filter_map(|point| point.context_fraction.map(|fraction| fraction * 100.0));
    if let Some(min) = percents.clone().reduce(f64::min) {
        properties.set("compaction_context_percent_min", Value::from(min));
    }
    if let Some(max) = percents.reduce(f64::max) {
        properties.set("compaction_context_percent_max", Value::from(max));
    }
    for (category, count) in &run.error_category_counts {
        properties.set(&format!("error_{category}_count"), Value::from(*count));
    }
    // Per built-in tool by name; every MCP and custom tool folds into the
    // `mcp_tool_*` / `custom_tool_*` aggregates (no raw tool names).
    for (category, stats) in &run.tool_summary {
        let prefix = match category {
            ToolCategory::Mcp => "mcp_tool".to_string(),
            ToolCategory::Custom | ToolCategory::Unknown => "custom_tool".to_string(),
            builtin => format!("tool_{}", builtin.as_str()),
        };
        for (suffix, value) in [
            ("call_count", stats.calls),
            ("error_count", stats.failures),
            ("duration_ms", stats.duration_ms),
            ("max_duration_ms", stats.max_duration_ms),
        ] {
            let key = format!("{prefix}_{suffix}");
            let total = properties.get(&key).and_then(Value::as_u64).unwrap_or(0);
            let value = if suffix == "max_duration_ms" {
                total.max(value)
            } else {
                total + value
            };
            properties.set(&key, Value::from(value));
        }
    }
    client.track("agent run completed", properties);
}

/// The median of the run's model-call latencies (the lower middle for an
/// even count); `None` without calls.
fn median(values: &mut [u64]) -> Option<u64> {
    if values.is_empty() {
        return None;
    }
    values.sort_unstable();
    Some(values[(values.len() - 1) / 2])
}

/// The #2117 `terminal_outcome` vocabulary: the legacy run outcome
/// (`success`/`error`/`aborted`) onto the terminal vocabulary (the legacy
/// `aborted` is the terminal `cancelled`).
fn terminal_outcome(run_outcome: &str) -> &'static str {
    match run_outcome {
        "success" => "success",
        "error" => "error",
        "aborted" => "cancelled",
        _ => "unknown",
    }
}

/// The #2117 `stop_reason` vocabulary for the final assistant message.
fn stop_reason(last_assistant: Option<&AssistantMessage>) -> &'static str {
    match last_assistant.map(|message| message.stop_reason) {
        Some(StopReason::Stop) => "stop",
        Some(StopReason::Length) => "length",
        Some(StopReason::ToolUse) => "toolUse",
        Some(StopReason::Error) => "error",
        Some(StopReason::Aborted) => "aborted",
        None => "unknown",
    }
}
