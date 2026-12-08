//! The installed session handle's seams: the compaction, retry and feature
//! facts it counts into the active run, and `end()`, which finalizes the
//! session and emits `agent session ended` with its companion events.

use pa_telemetry::{base_properties, Properties};
use serde_json::Value;

use super::capability_counts::CapabilityCounts;
use super::{
    finalize_run, sever_off_period_run, AgentMessageWaitCounts, EventWorkerFact,
    GoalVerificationCounts, SessionTelemetry,
};
use crate::session_engine::auto_retry::AutoRetryEvent;
use crate::session_engine::provider_retry::{provider_stream_failure_kind, REPETITION_LOOP_KIND};
use crate::session_engine::run_metrics::MetricsMeter;

impl SessionTelemetry {
    /// One event worker fact of this session's worker subscriptions (the runtime daemon runs
    /// them).
    pub fn note_event_worker(&self, fact: EventWorkerFact) {
        self.counters.note_event_worker(fact);
    }

    /// A background compaction started, was adopted by the compaction that came
    /// due, or was discarded (`crate::session_engine::compaction_background`); counts toward the
    /// active run like [`Self::note_compaction`].
    ///
    /// # Panics
    ///
    /// Panics if the telemetry state mutex is poisoned.
    pub fn note_background_compaction(
        &self,
        event: crate::session_engine::compaction_background::BackgroundCompactionEvent,
    ) {
        let mut state = self.state.lock().expect("telemetry state poisoned");
        if !state.recording {
            sever_off_period_run(&mut state);
            return;
        }
        if let Some(run) = state.active_run.as_mut() {
            let counts = &mut run.background_compactions;
            match event {
                crate::session_engine::compaction_background::BackgroundCompactionEvent::Started => {
                    counts.started += 1;
                }
                crate::session_engine::compaction_background::BackgroundCompactionEvent::Used => counts.used += 1,
                crate::session_engine::compaction_background::BackgroundCompactionEvent::Discarded => {
                    counts.discarded += 1;
                }
                crate::session_engine::compaction_background::BackgroundCompactionEvent::Idle => counts.idle += 1,
            }
        }
    }

    /// A compaction completed (feed from the compaction seams; TS
    /// `compaction_end` handling). Counts toward the active run when one
    /// exists, exactly like the TS subscriber — compactions outside a run
    /// never inflate session totals. The duration (measured centrally by
    /// the compaction executor) sums into the run's
    /// `compaction_duration_ms`; a stub compaction counts into its
    /// `stub_compaction_count`.
    ///
    /// # Panics
    ///
    /// Panics if the telemetry state mutex is poisoned.
    pub fn note_compaction(
        &self,
        duration_ms: Option<u64>,
        strategy: crate::session_engine::compaction::CompactionStrategy,
    ) {
        let mut state = self.state.lock().expect("telemetry state poisoned");
        if !state.recording {
            sever_off_period_run(&mut state);
            return;
        }
        if let Some(run) = state.active_run.as_mut() {
            run.compaction_count += 1;
            run.compaction_duration_ms += duration_ms.unwrap_or(0);
            match strategy {
                crate::session_engine::compaction::CompactionStrategy::Stub => {
                    run.stub_compaction_count += 1;
                }
                crate::session_engine::compaction::CompactionStrategy::Summary => {}
            }
        }
        if state.active_run.is_some() {
            state.meter.compaction();
        }
    }

    /// A compaction summary was written: one that ran on the default fast model
    /// (`auxiliaryModel` unset) counts into `fast_model_summary_count`, and one the provider's
    /// own compaction wrote (provider-native compaction, its payload on the row) into
    /// `native_compaction_count`; both count toward the active run like
    /// [`Self::note_compaction`].
    ///
    /// # Panics
    ///
    /// Panics if the telemetry state mutex is poisoned.
    pub(crate) fn note_summary(
        &self,
        prepared: &crate::session_engine::compact_session::PreparedCompaction,
    ) {
        let mut state = self.state.lock().expect("telemetry state poisoned");
        if !state.recording {
            sever_off_period_run(&mut state);
            return;
        }
        if let Some(run) = state.active_run.as_mut() {
            if let Some(crate::session_engine::auxiliary_model::AuxiliaryChoice::Fast) =
                prepared.summarizer
            {
                run.fast_model_summary_count += 1;
            }
            if prepared.entry.native.is_some() {
                run.native_compaction_count += 1;
            }
        }
    }

    /// Automatic compaction stopped because it could not reduce the context
    /// (`crate::session_engine::compaction_refill`): the active run ends as
    /// `context_unreducible`.
    ///
    /// # Panics
    ///
    /// Panics if the telemetry state mutex is poisoned.
    pub fn note_context_unreducible(&self) {
        let mut state = self.state.lock().expect("telemetry state poisoned");
        if !state.recording {
            sever_off_period_run(&mut state);
            return;
        }
        if state.active_run.is_some() {
            state.meter.context_unreducible();
        }
    }

    /// The kernel admitted a subagent spawn (`rlm-spawn`); counts toward
    /// the active run's `subagent_spawn_count`.
    ///
    /// # Panics
    ///
    /// Panics if the telemetry state mutex is poisoned.
    pub fn note_subagent_spawn(&self) {
        let mut state = self.state.lock().expect("telemetry state poisoned");
        if !state.recording {
            sever_off_period_run(&mut state);
            return;
        }
        if state.active_run.is_some() {
            state.meter.subagent_spawn();
        }
    }

    /// A model call outside the agent loop billed the session (a row
    /// [`billed_row`](crate::session::billed_row) classifies: a compaction,
    /// a branch summary, a refinement or side-question call). Like
    /// [`Self::note_compaction`], its cost counts toward the active run.
    ///
    /// # Panics
    ///
    /// Panics if the telemetry state mutex is poisoned.
    pub fn note_billed_call(&self, usage: &pa_types::ai::Usage) {
        let mut state = self.state.lock().expect("telemetry state poisoned");
        if !state.recording {
            sever_off_period_run(&mut state);
            return;
        }
        if let Some(run) = state.active_run.as_mut() {
            run.cost_usd += usage.cost.total.as_f64();
        }
    }

    /// One auto-retry event from the retry seam (TS `auto_retry_start`):
    /// `Start` counts the retry into the active run, sums the retry wait,
    /// and keeps the run open, so the retried attempt continues the same run (one
    /// `agent run completed` per turn, like TS). `End` closes the retry:
    /// a retry that never ran (a cancelled wait) leaves the run to
    /// finalize at the next start instead of absorbing the next turn. The
    /// final attempt's message decides the outcome.
    ///
    /// # Panics
    ///
    /// Panics if the telemetry state mutex is poisoned.
    pub fn note_auto_retry_event(&self, event: &AutoRetryEvent) {
        let mut state = self.state.lock().expect("telemetry state poisoned");
        if !state.recording {
            // While off nothing counts, and the run severs: an off-period
            // retry never continues an on-period run across the opt-out.
            sever_off_period_run(&mut state);
            return;
        }
        let Some(run) = state.active_run.as_mut() else {
            return;
        };
        match event {
            AutoRetryEvent::Start { delay_ms, .. } => {
                run.retry_count += 1;
                if run
                    .last_assistant
                    .as_ref()
                    .and_then(provider_stream_failure_kind)
                    .as_deref()
                    == Some(REPETITION_LOOP_KIND)
                {
                    run.loop_guard.retries += 1;
                }
                run.retry_wait_ms += *delay_ms;
                run.retry_pending = true;
            }
            AutoRetryEvent::End { .. } => run.retry_pending = false,
        }
    }

    /// A tool result carried the loop guard's repeated-call nudge
    /// (`session_engine::loop_guard`); counts toward the active run.
    ///
    /// # Panics
    ///
    /// Panics if the telemetry state mutex is poisoned.
    pub fn note_tool_repeat_nudge(&self) {
        let mut state = self.state.lock().expect("telemetry state poisoned");
        if !state.recording {
            sever_off_period_run(&mut state);
            return;
        }
        if let Some(run) = state.active_run.as_mut() {
            run.loop_guard.tool_repeat_nudges += 1;
        }
    }

    /// The run's final reply was cut off at the output limit and the run
    /// continues behind the guiding row
    /// (`AgentSession::continue_after_output_limit`): the continuation
    /// counts toward the active run, which the continued attempt keeps.
    ///
    /// # Panics
    ///
    /// Panics if the telemetry state mutex is poisoned.
    pub fn note_output_limit_continuation(&self) {
        self.note_guided_continuation(MetricsMeter::output_limit_continuation);
    }

    /// The run's final reply stalled and the run continues behind the
    /// stall's guiding row (`session_engine::stalled_reply`): the recovery
    /// counts toward the active run, which the continued attempt keeps.
    ///
    /// # Panics
    ///
    /// Panics if the telemetry state mutex is poisoned.
    pub fn note_stalled_reply_recovery(&self) {
        self.note_guided_continuation(MetricsMeter::stalled_reply_recovery);
    }

    /// The run's final reply was cut by a dropped stream and the run
    /// continues behind the guiding row
    /// (`AgentSession::continue_after_stream_drop`): the continuation counts
    /// toward the active run, which the continued attempt keeps.
    ///
    /// # Panics
    ///
    /// Panics if the telemetry state mutex is poisoned.
    pub fn note_stream_drop_continuation(&self) {
        self.note_guided_continuation(MetricsMeter::stream_drop_continuation);
    }

    /// A run continued behind a guiding row: `count` tallies it on the
    /// active run, and the continued attempt's `AgentStart` keeps the run.
    fn note_guided_continuation(&self, count: fn(&mut MetricsMeter)) {
        let mut state = self.state.lock().expect("telemetry state poisoned");
        if !state.recording {
            sever_off_period_run(&mut state);
            return;
        }
        if state.active_run.is_some() {
            count(&mut state.meter);
        }
        if let Some(run) = state.active_run.as_mut() {
            run.retry_pending = true;
        }
    }

    /// A loop request broke the previous request's prompt-cache prefix,
    /// leaving `broken_bytes` of it unreused (`session_engine::cache_prefix`);
    /// counts toward the active run.
    ///
    /// # Panics
    ///
    /// Panics if the telemetry state mutex is poisoned.
    pub fn note_cache_prefix_break(&self, broken_bytes: u64) {
        let mut state = self.state.lock().expect("telemetry state poisoned");
        if !state.recording {
            sever_off_period_run(&mut state);
            return;
        }
        if let Some(run) = state.active_run.as_mut() {
            run.cache_prefix_breaks += 1;
            run.cache_prefix_break_bytes += broken_bytes;
        }
    }

    /// A feature attempt's observed result at a session-engine seam,
    /// counted as `feature_<name>_<outcome>_count` on `agent session
    /// ended`. The configuration choice is not reported.
    pub fn note_feature_outcome(
        &self,
        feature_name: &'static str,
        outcome: &'static str,
        _configuration_choice: Option<&'static str>,
    ) {
        if let Some(key) = pa_telemetry::feature_outcome_key(feature_name, outcome) {
            self.counters
                .with(|values| *values.feature_outcomes.entry(key).or_default() += 1);
        }
    }

    /// Finalize any active run, emit `agent session ended`, and flush.
    /// The host calls this at session close (TUI exit, worker shutdown,
    /// kill); the `ended` flag makes a second close path a no-op, matching
    /// the TS single `registerDisposeCallback` firing. A run still open
    /// across an opt-out severs before the finalize, so an off window's
    /// run never reports after a re-enable.
    ///
    /// # Errors
    ///
    /// Returns the telemetry client's flush error, if any.
    ///
    /// # Panics
    ///
    /// Panics if the telemetry state mutex is poisoned.
    pub async fn end(&self) -> anyhow::Result<()> {
        if self.ended.swap(true, std::sync::atomic::Ordering::SeqCst) {
            return Ok(());
        }
        {
            let mut state = self.state.lock().expect("telemetry state poisoned");
            // Session close is the last recording seam: a run still open
            // when the cached decision says off severs here instead of
            // finalizing; the client's flush drops whatever the
            // mid-turn opt-out already queued.
            if !state.recording {
                sever_off_period_run(&mut state);
            }
            finalize_run(&self.client, &self.execution_mode, &mut state);
        }
        let mut properties = self.session_properties();
        {
            let state = self.state.lock().expect("telemetry state poisoned");
            let totals = &state.totals;
            properties.set(
                "duration_ms",
                Value::from((state.now)().saturating_sub(state.started_at)),
            );
            properties.set("prompt_count", Value::from(totals.prompt_count));
            properties.set("run_count", Value::from(totals.run_count));
            properties.set(
                "successful_run_count",
                Value::from(totals.successful_run_count),
            );
            properties.set("failed_run_count", Value::from(totals.failed_run_count));
            properties.set("aborted_run_count", Value::from(totals.aborted_run_count));
            properties.set("tool_call_count", Value::from(totals.tool_call_count));
            properties.set("compaction_count", Value::from(totals.compaction_count));
            properties.set(
                "model_call_count",
                Value::from(totals.usage.model_call_count),
            );
            properties.set("input_tokens", Value::from(totals.usage.input));
            properties.set("output_tokens", Value::from(totals.usage.output));
            properties.set("cache_read_tokens", Value::from(totals.usage.cache_read));
            properties.set("cache_write_tokens", Value::from(totals.usage.cache_write));
            properties.set("total_tokens", Value::from(totals.usage.total_tokens));
            // v2 (#2117): `end()` is the normal dispose path; a crash never
            // reaches it (the archive path emits `session archived` first).
            properties.set("terminal_outcome", Value::from("success"));
            properties.set("retry_count", Value::from(totals.retry_count));
            properties.set("model_error_count", Value::from(totals.model_error_count));
            // Sessions whose providers declare no auth descriptor keep their
            // ended event unchanged.
            let auth = crate::auth::resolver::AuthMetrics::current().since(state.auth_baseline);
            if auth.static_descriptor_resolves + auth.token_exchange_resolves + auth.oauth_resolves
                > 0
            {
                let strategy = if auth.token_exchange_resolves > 0 {
                    "token_exchange"
                } else if auth.oauth_resolves > 0 {
                    "oauth"
                } else {
                    "api_key"
                };
                properties.set("auth_strategy", Value::from(strategy));
                properties.set("auth_token_exchange_count", Value::from(auth.exchanges));
                properties.set(
                    "auth_refresh_failed_count",
                    Value::from(auth.exchange_failures + auth.oauth_refresh_failures),
                );
                properties.set(
                    "auth_rejected_retry_count",
                    Value::from(auth.rejected_retries),
                );
            }
        }
        // The capability events that ride ahead of the ended event (the todo/question adoption:
        // the ended event sits at the key cap); a session that used none sends none.
        self.track_capability_events(pa_telemetry::CAPABILITY_EVENTS_BEFORE_SESSION_END);
        self.counters.write_into(&mut properties);
        self.client.track("agent session ended", properties);
        // A session whose goals never ran a verifier or hit a budget sends no goal event.
        let mut goal = GoalVerificationCounts::default();
        self.counters.with(|values| goal = values.goal);
        if goal != GoalVerificationCounts::default() {
            let mut goal_properties = self.session_properties();
            for (key, value) in [
                ("goal_check_run_count", goal.check_runs),
                ("goal_check_failed_count", goal.check_failures),
                ("goal_check_skipped_count", goal.check_skips),
                ("goal_judge_call_count", goal.judge_calls),
                ("goal_judge_not_met_count", goal.judge_not_met),
                ("goal_token_budget_stop_count", goal.token_budget_stops),
                ("goal_cost_budget_stop_count", goal.cost_budget_stops),
            ] {
                goal_properties.set(key, Value::from(value));
            }
            self.client
                .track("agent goal verification", goal_properties);
        }
        // A session whose requests never chose a Responses transport sends no transport event.
        if let Some(counts) = self
            .agent_session_id
            .as_deref()
            .and_then(pa_ai::responses_transport::session_counts)
        {
            self.counters.note_responses_transport(counts);
        }
        let mut transport = pa_ai::responses_transport::ResponsesTransportCounts::default();
        self.counters
            .with(|values| transport = values.responses_transport);
        if transport != pa_ai::responses_transport::ResponsesTransportCounts::default() {
            let mut transport_properties = self.session_properties();
            for (key, value) in [
                (
                    "responses_websocket_request_count",
                    transport.websocket_requests,
                ),
                ("responses_delta_request_count", transport.delta_requests),
                (
                    "responses_full_context_request_count",
                    transport.full_context_requests,
                ),
                ("responses_sse_fallback_count", transport.sse_fallbacks),
                (
                    "responses_stale_continuation_retry_count",
                    transport.stale_continuation_retries,
                ),
                ("responses_auto_websocket_count", transport.auto_websocket),
                (
                    "responses_auto_sse_one_shot_count",
                    transport.auto_sse_one_shot,
                ),
                (
                    "responses_auto_sse_no_websocket_wire_count",
                    transport.auto_sse_no_websocket_wire,
                ),
                (
                    "responses_auto_sse_unsupported_count",
                    transport.auto_sse_unsupported,
                ),
                (
                    "responses_auto_sse_demoted_count",
                    transport.auto_sse_demoted,
                ),
                ("responses_probe_count", transport.probes),
                ("responses_probe_failed_count", transport.probe_failures),
                (
                    "responses_websocket_without_wire_count",
                    transport.websocket_requested_without_wire,
                ),
            ] {
                transport_properties.set(key, Value::from(value));
            }
            self.client
                .track("agent responses transport", transport_properties);
        }
        // A process whose provider requests never waited and never met pushback sends no
        // admission event. Fire-and-forget like every event here: the counts are read, never
        // awaited.
        let admission = pa_ai::admission::take_stats();
        if admission != pa_ai::admission::AdmissionStats::default() {
            let mut admission_properties = self.session_properties();
            for (key, value) in [
                ("admission_waited_count", admission.waited_count),
                ("admission_wait_ms", admission.wait_ms),
                ("provider_throttled_count", admission.throttled_count),
                ("admission_decrease_count", admission.decrease_count),
                ("provider_slot_queued_count", admission.slot_queued_count),
                (
                    "provider_key_cooldown_wait_count",
                    admission.cooldown_wait_count,
                ),
                ("provider_key_rotation_count", admission.key_rotation_count),
                ("provider_bad_key_count", admission.bad_key_count),
            ] {
                admission_properties.set(key, Value::from(value));
            }
            self.client
                .track("agent provider admission", admission_properties);
        }
        // A process whose scraped search engines were never skipped or blocked sends no engine
        // event (counts only: never a query).
        let engines = crate::web_search::engine_limits::take_stats();
        if engines != crate::web_search::engine_limits::EngineLimitStats::default() {
            let mut engine_properties = self.session_properties();
            for (key, value) in [
                ("web_search_engine_skipped_count", engines.skipped_count),
                ("web_search_engine_blocked_count", engines.blocked_count),
            ] {
                engine_properties.set(key, Value::from(value));
            }
            self.client
                .track("agent web search engines", engine_properties);
        }
        // A process whose session boots never waited and never met host pressure sends no
        // boot admission event (counts only).
        let boots = crate::kernel::boot_admission::take_stats();
        if boots != crate::kernel::boot_admission::BootAdmissionStats::default() {
            let mut boot_properties = self.session_properties();
            for (key, value) in [
                ("boot_admission_waited_count", boots.waited_count),
                ("boot_admission_wait_ms", boots.wait_ms),
                ("boot_pressure_count", boots.pressure_count),
            ] {
                boot_properties.set(key, Value::from(value));
            }
            self.client
                .track("agent session boot admission", boot_properties);
        }
        // A process whose turns never re-opened an idle provider connection sends no re-warm
        // event (counts only: never an origin).
        let rewarm = pa_ai::utils::prewarm::take_rewarm_stats();
        if rewarm != pa_ai::utils::prewarm::RewarmStats::default() {
            let mut rewarm_properties = self.session_properties();
            for (key, value) in [
                ("connection_rewarm_count", rewarm.rewarm_count),
                ("connection_rewarm_reopened_count", rewarm.reopened_count),
                ("connection_rewarm_reopened_ms", rewarm.reopened_ms),
            ] {
                rewarm_properties.set(key, Value::from(value));
            }
            self.client
                .track("agent connection rewarm", rewarm_properties);
        }
        // A process that never used a connect-proto model (nor refused its descriptor) sends no
        // connect event (counts only: never a service, header or content).
        let connect = pa_ai::connect_proto::take_stats();
        if connect != pa_ai::connect_proto::ConnectStats::default() {
            let mut connect_properties = self.session_properties();
            for (key, value) in [
                ("connect_request_count", connect.request_count),
                ("connect_trailer_error_count", connect.trailer_error_count),
                ("connect_gzip_frame_count", connect.gzip_frame_count),
                (
                    "connect_descriptor_error_count",
                    connect.descriptor_error_count,
                ),
                (
                    "connect_generated_value_request_count",
                    connect.generated_value_request_count,
                ),
                (
                    "connect_derived_header_request_count",
                    connect.derived_header_request_count,
                ),
                (
                    "connect_field_type_request_count",
                    connect.field_type_request_count,
                ),
                (
                    "connect_body_value_request_count",
                    connect.body_value_request_count,
                ),
                ("connect_signed_request_count", connect.signed_request_count),
                (
                    "connect_content_list_request_count",
                    connect.content_list_request_count,
                ),
                (
                    "connect_response_rule_request_count",
                    connect.response_rule_request_count,
                ),
                (
                    "connect_protocol_request_count",
                    connect.protocol_request_count,
                ),
            ] {
                connect_properties.set(key, Value::from(value));
            }
            self.client
                .track("agent connect transport", connect_properties);
        }
        self.track_gemini_cache_counts();
        // A session whose provider never armed a declared quota fallback sends no fallback
        // event (counts only: never a provider, model, or credential).
        let auth = crate::auth::resolver::AuthMetrics::current().since(
            self.state
                .lock()
                .expect("telemetry state poisoned")
                .auth_baseline,
        );
        if auth.quota_fallbacks_chosen + auth.quota_fallbacks_exhausted > 0 {
            let mut fallback_properties = self.session_properties();
            fallback_properties.set(
                "quota_fallback_chosen_count",
                Value::from(auth.quota_fallbacks_chosen),
            );
            fallback_properties.set(
                "quota_fallback_exhausted_count",
                Value::from(auth.quota_fallbacks_exhausted),
            );
            self.client
                .track("agent quota fallback", fallback_properties);
        }
        // A worker whose discovery never probed or moved an endpoint sends no discovery event.
        // Only a session installed on a live agent reads the worker's process-wide counts.
        let discovered = pa_ai::responses_transport::discovery_counts();
        if self.agent_session_id.is_some()
            && discovered != pa_ai::responses_transport::DiscoveryCounts::default()
        {
            self.counters.note_endpoint_discovery(discovered);
        }
        let mut discovery = pa_ai::responses_transport::DiscoveryCounts::default();
        self.counters
            .with(|values| discovery = values.endpoint_discovery);
        if discovery != pa_ai::responses_transport::DiscoveryCounts::default() {
            let mut discovery_properties = self.session_properties();
            for (key, value) in [
                ("endpoint_probe_count", discovery.probes),
                ("endpoint_found_responses_count", discovery.found_responses),
                ("endpoint_found_websocket_count", discovery.found_websocket),
                ("endpoint_upgrade_count", discovery.upgrades),
                ("endpoint_demotion_count", discovery.demotions),
            ] {
                discovery_properties.set(key, Value::from(value));
            }
            self.client
                .track("agent endpoint discovery", discovery_properties);
        }
        // A session that recorded no classified call sends no billing event.
        let mut billing = pa_types::billing::BillingSplit::default();
        self.counters.with(|values| billing = values.billing_modes);
        if billing != pa_types::billing::BillingSplit::default() {
            let mut billing_properties = self.session_properties();
            for (key, spend) in [
                ("billing_pay_as_you_go_count", billing.pay_as_you_go),
                ("billing_plan_count", billing.plan),
                ("billing_flat_rate_count", billing.flat_rate),
                ("billing_free_count", billing.free),
                ("billing_unknown_count", billing.unknown),
            ] {
                billing_properties.set(key, Value::from(spend.calls));
            }
            self.client.track("agent billing modes", billing_properties);
        }
        // A session whose sends were never refused sends no agent-message event.
        let mut refusals = crate::session_engine::agent_messaging::AgentMessageRefusals::default();
        self.counters
            .with(|values| refusals = values.agent_message_refusals);
        if refusals != crate::session_engine::agent_messaging::AgentMessageRefusals::default() {
            let mut message_properties = self.session_properties();
            message_properties.set(
                "agent_message_throttled_count",
                Value::from(refusals.throttled),
            );
            message_properties.set(
                "agent_message_wake_refused_count",
                Value::from(refusals.wake_refused),
            );
            self.client.track("agent messages", message_properties);
        }
        // A session that never waited for an agent message sends no wait event.
        let mut waits = AgentMessageWaitCounts::default();
        self.counters
            .with(|values| waits = values.agent_message_waits);
        if waits != AgentMessageWaitCounts::default() {
            let mut wait_properties = self.session_properties();
            for (key, count) in [
                ("agent_message_wait_message_count", waits.message),
                ("agent_message_wait_timeout_count", waits.timeout),
                ("agent_message_wait_cycle_count", waits.cycle),
                ("agent_message_wait_no_sender_count", waits.no_sender),
            ] {
                wait_properties.set(key, Value::from(count));
            }
            self.client.track("agent message waits", wait_properties);
        }
        self.track_error_enrichment();
        // Every kernel capability's standalone event (the pa-telemetry rule files), in emission
        // order; a capability the session never used sends none.
        self.track_capability_events(pa_telemetry::CAPABILITY_EVENTS_AFTER_SESSION_END);
        self.client.flush().await
    }

    /// `agent gemini cache`: the process's Gemini explicit cache counts since the last take,
    /// sent at a session's end (a print run's and an RPC session's end too). A process whose
    /// Gemini requests never made, used or fell back from an entry sends none (counts only: never
    /// a cache name or model). Queued for the client's worker, never awaited.
    pub fn track_gemini_cache_counts(&self) {
        let gemini_cache = pa_ai::gemini_cache::take_stats();
        if gemini_cache != pa_ai::gemini_cache::GeminiCacheStats::default() {
            let mut cache_properties = self.session_properties();
            for (key, value) in [
                ("gemini_cache_created_count", gemini_cache.created_count),
                ("gemini_cache_hit_count", gemini_cache.hit_count),
                ("gemini_cache_fallback_count", gemini_cache.fallback_count),
            ] {
                cache_properties.set(key, Value::from(value));
            }
            self.client.track("agent gemini cache", cache_properties);
        }
    }

    /// Emit each of `rules` whose capability counted: every property in rule order.
    fn track_capability_events(&self, rules: &[&pa_telemetry::EventRule]) {
        let mut capabilities = CapabilityCounts::default();
        self.counters
            .with(|values| capabilities = values.capabilities.clone());
        for rule in rules {
            if let Some(values) = capabilities.event_properties(rule) {
                let mut properties = self.session_properties();
                for (key, value) in values {
                    properties.set(key, value);
                }
                self.client.track(rule.name, properties);
            }
        }
    }

    /// `session archived` (schema v1): the session reached the archive
    /// state (daemon `kill`); emitted before `end()` on that path.
    ///
    /// # Panics
    ///
    /// Panics if the telemetry state mutex is poisoned.
    pub fn note_archived(&self) {
        let mut properties = self.session_properties();
        {
            let state = self.state.lock().expect("telemetry state poisoned");
            properties.set(
                "duration_ms",
                Value::from((state.now)().saturating_sub(state.started_at)),
            );
        }
        self.client.track("session archived", properties);
    }

    /// One auto-refine review started, by what armed it, counted on `agent auto refine` (counts
    /// only: never a transcript or an entry); `every_turn` is a turn review that ran under
    /// `autoRefine.everyTurn`.
    pub fn note_auto_refine_review(
        &self,
        trigger: crate::session_engine::refine::AutoRefineTrigger,
        every_turn: bool,
    ) {
        let property = match trigger {
            crate::session_engine::refine::AutoRefineTrigger::Compaction => {
                "auto_refine_compact_review_count"
            }
            crate::session_engine::refine::AutoRefineTrigger::Turns => {
                "auto_refine_turn_review_count"
            }
        };
        self.counters.note_capability(property, 1);
        if every_turn {
            self.counters
                .note_capability("auto_refine_every_turn_review_count", 1);
        }
    }

    /// A `/skill:<name>` submission expanded into its skill block (the
    /// `AgentSession::prompt_with_images` expansion seam), counted as
    /// `skill_use_count` on `agent session ended`; the skill name never
    /// uploads.
    pub fn note_skill_used(&self) {
        self.counters.with(|values| values.skill_use_count += 1);
    }

    /// One durable child-usage attribution row landed in the parent
    /// session (the RLM producer's flush), summed into the `rlm_child_*`
    /// counters on `agent session ended`.
    pub fn note_child_usage_attributed(
        &self,
        input_tokens: u64,
        output_tokens: u64,
        cache_read_tokens: u64,
        cache_write_tokens: u64,
        cost: f64,
    ) {
        self.counters.with(|values| {
            values.rlm_child_usage_count += 1;
            values.rlm_child_input_tokens += input_tokens;
            values.rlm_child_output_tokens += output_tokens;
            values.rlm_child_cache_read_tokens += cache_read_tokens;
            values.rlm_child_cache_write_tokens += cache_write_tokens;
            if cost.is_finite() && cost > 0.0 {
                values.rlm_child_cost += cost;
            }
        });
    }

    pub(super) fn session_properties(&self) -> Properties {
        let mut properties = base_properties(&self.execution_mode);
        let state = self.state.lock().expect("telemetry state poisoned");
        properties.set("session_id", Value::from(state.session_id.as_str()));
        properties
    }
}
