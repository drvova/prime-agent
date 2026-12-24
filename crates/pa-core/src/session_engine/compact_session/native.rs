//! Provider-native compaction inside a compact run: when the session model's provider serves
//! its own compaction (`pa_ai::native_compaction`) and `compaction.native` allows it, the run
//! asks the provider to compact the messages it replaces. Every vendor detail stays in pa-ai:
//! this module asks only whether a compaction is available, whether its result is readable, and
//! to run it. A failure is traced and billed, and the run writes its own summary.

use super::{
    history_summary_completion_budget, AgentMessage, CompactOptions, CompactionAttempt, SummaryBill,
};
use pa_ai::native_compaction::{
    NativeCompactionOutput, NativeCompactionRequest, NativeCompactionSupport, NativeSummary,
};

/// What a native compaction request carries from the session besides the messages: the summary
/// request is documented as the session's normal request, so its system prompt and tools.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct NativeCompactionInputs {
    pub system_prompt: Option<String>,
    pub tools: Vec<pa_types::ai::Tool>,
}

/// A native compaction this run can ask for.
pub(super) struct NativePlan<'a> {
    support: NativeCompactionSupport,
    inputs: &'a NativeCompactionInputs,
}

impl NativePlan<'_> {
    /// Whether the provider's result is readable, so it stands as the summary.
    pub(super) fn readable(&self) -> bool {
        match self.support.summary {
            NativeSummary::Readable => true,
            NativeSummary::Opaque => false,
        }
    }
}

/// The native compaction available to this run: `compaction.native` on, the session's inputs
/// captured, and the session model's provider serving one for it.
pub(super) fn plan<'a>(
    attempt: &CompactionAttempt,
    options: &'a CompactOptions<'_>,
) -> Option<NativePlan<'a>> {
    if !options.settings.native {
        return None;
    }
    let inputs = options.native.as_deref()?;
    let support = pa_ai::native_compaction::support(&options.model)?;
    super::super::compaction_trace::trace(
        "compact.native_planned",
        &serde_json::json!({
            "format": support.format.as_str(),
            "messages": attempt.history.len() + attempt.turn_prefix_messages.len(),
        }),
    );
    Some(NativePlan { support, inputs })
}

/// Ask the provider to compact the messages this run replaces: the previous compaction's
/// summary message first (its own native payload replayed when it has one), then the summarized
/// history and a split turn's prefix. `None` when it wrote nothing usable; what it billed lands
/// in `bill` either way.
pub(super) async fn run(
    attempt: &CompactionAttempt,
    options: &CompactOptions<'_>,
    bill: &SummaryBill,
    plan: &NativePlan<'_>,
) -> Option<NativeCompactionOutput> {
    let replaced: Vec<AgentMessage> = attempt
        .previous_compaction
        .iter()
        .chain(&attempt.history)
        .chain(&attempt.turn_prefix_messages)
        .cloned()
        .collect();
    let context = pa_types::ai::Context {
        system_prompt: plan.inputs.system_prompt.clone(),
        messages: super::super::messages::convert_to_llm(&replaced)
            .into_iter()
            .filter_map(|message| match message {
                AgentMessage::User(user) => Some(pa_types::ai::Message::User(user)),
                AgentMessage::Assistant(assistant) => {
                    Some(pa_types::ai::Message::Assistant(assistant))
                }
                AgentMessage::ToolResult(result) => Some(pa_types::ai::Message::ToolResult(result)),
                // `convert_to_llm` leaves only the provider roles.
                AgentMessage::BashExecution(_)
                | AgentMessage::Custom(_)
                | AgentMessage::BranchSummary(_)
                | AgentMessage::CompactionSummary(_) => None,
            })
            .collect(),
        tools: (!plan.inputs.tools.is_empty()).then(|| plan.inputs.tools.clone()),
    };
    // Dropping the run must also retire the provider request.
    let cancel = tokio_util::sync::CancellationToken::new();
    let _cancel_on_drop = cancel.clone().drop_guard();
    let mut stream_options =
        pa_ai::types::SimpleStreamOptions::from_base(pa_ai::types::StreamOptions {
            priority: Some(pa_ai::admission::Priority::Helper),
            signal: Some(cancel),
            max_tokens: Some(history_summary_completion_budget(
                options.settings.reserve_tokens,
            )),
            session_id: Some(attempt.session_id.clone()),
            api_key: options.api_key.clone(),
            ..Default::default()
        });
    stream_options.reasoning = pa_types::ai::minimum_reasoning(&options.model);
    // The update template reads a `<previous-summary>` the native request does not have: the
    // previous compaction is the request's first message, which the provider folds in.
    let instructions =
        super::super::compaction::build_summarization_prompt(options.custom_instructions, None);
    let outcome = pa_ai::native_compaction::compact(
        &options.model,
        &context,
        NativeCompactionRequest {
            instructions: Some(instructions),
            options: stream_options,
        },
    )
    .await;
    match outcome {
        Ok(output) => {
            bill.add(&options.model, Some(&output.usage));
            super::super::compaction_trace::trace(
                "compact.native_resolved",
                &serde_json::json!({ "format": plan.support.format.as_str() }),
            );
            Some(output)
        }
        Err(failure) => {
            bill.add(&options.model, failure.usage.as_ref());
            super::super::compaction_trace::trace(
                "compact.native_failed",
                &serde_json::json!({
                    "format": plan.support.format.as_str(),
                    "reason": failure.message,
                }),
            );
            None
        }
    }
}
