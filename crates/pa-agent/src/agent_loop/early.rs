//! Starting tool calls before their message ends ([`ToolStart::AtBlockEnd`]): a call whose
//! tool-call block has streamed in whole starts while the model still streams the rest of its
//! message.
//!
//! A block is known whole once the next block of the message starts: a reply cut off at the output
//! limit cuts only its last block, whose call therefore never starts early (the batch refuses it
//! as before). Only a prefix of the message's calls starts this way, and only calls to tools that
//! run one at a time (the kernel's `eval`): each runs once the one before it ran, so the batch runs
//! in the order it would have run in after the message.
//!
//! What runs early is the call's preparation (its `beforeToolCall` hook and the call policy behind
//! it) and its execution. Its `afterToolCall` hook runs once the message has ended, with the whole
//! message and the context it ended in, as for a call started after it. Its events (start,
//! updates, end, the result message) are held until the message ends and then sent in that order,
//! so listeners see the same sequence as for a call started after the message. A message that ends
//! in an error or an abort stops the calls it started (each observes the stop as an aborted turn's
//! cell does) and drops their results: the turn records none of them.

use std::sync::Arc;

use crate::abort::{AbortController, AbortSignal};
use crate::types::{
    AgentContext, AgentEvent, AssistantMessage, ToolCall, ToolExecutionMode, ToolResultMessage,
};

use super::run::clone_context;
use super::tool_call::{
    create_tool_result_message, emit_tool_execution_end, emit_tool_result_message,
    execute_prepared_tool_call, finalize_executed_tool_call, prepare_tool_call,
};
use super::tools::{find_tool, FinalizedToolCallOutcome, Preparation};
use super::{AgentEventSink, AgentLoopConfig};

/// When a tool call from an assistant message may start.
#[derive(Clone, Default)]
pub enum ToolStart {
    /// Once the whole message has streamed (every call of the batch together).
    #[default]
    AtMessageEnd,
    /// A call to a tool that runs one at a time starts once its own block has streamed whole
    /// (the next block started), while the rest of the message still streams; `started` is told
    /// of each call started that way.
    AtBlockEnd {
        started: Option<Arc<dyn Fn() + Send + Sync>>,
    },
}

/// A call started before its message ended, with the result it settled with (`None`: it was
/// stopped before it ran).
type EarlyTask =
    tokio::task::JoinHandle<anyhow::Result<Option<(FinalizedToolCallOutcome, ToolResultMessage)>>>;

/// The events the early calls sent, held until their message ends (`None` once released: they
/// go straight to the loop's sink).
type HeldEvents = Arc<tokio::sync::Mutex<Option<Vec<AgentEvent>>>>;

/// The whole message and the context it ended in, once it has ended: the early calls' finish.
type Ended = tokio::sync::watch::Receiver<Option<Arc<(AgentContext, AssistantMessage)>>>;

/// The calls of one assistant message started before it ended.
pub(crate) struct EarlyStarts {
    /// Whether the next call may still start early: only a prefix of the message's calls does.
    open: bool,
    /// The last call whose block ended, until the next block starts.
    pending: Option<(ToolCall, AssistantMessage)>,
    started: Vec<(String, EarlyTask)>,
    /// Settles once the last started call ran: the next one runs after it.
    previous_ran: Option<tokio::sync::oneshot::Receiver<()>>,
    /// Settles once the last started call finished: the next one finishes after it.
    previous_finished: Option<tokio::sync::oneshot::Receiver<()>>,
    held: HeldEvents,
    ended: tokio::sync::watch::Sender<Option<Arc<(AgentContext, AssistantMessage)>>>,
    /// Stops the started calls: aborted with the run's own signal, or when the message fails.
    stop: AbortController,
    /// Forwards the run's abort to `stop` while the calls run.
    forward: Option<tokio::task::JoinHandle<()>>,
}

impl EarlyStarts {
    pub(crate) fn new(config: &AgentLoopConfig, signal: Option<&AbortSignal>) -> Self {
        let stop = AbortController::new();
        let forward = signal.cloned().map(|signal| {
            let stop = stop.clone();
            tokio::spawn(async move {
                signal.aborted().await;
                stop.abort();
            })
        });
        Self {
            open: matches!(config.tool_start, ToolStart::AtBlockEnd { .. }),
            pending: None,
            started: Vec::new(),
            previous_ran: None,
            previous_finished: None,
            held: Arc::new(tokio::sync::Mutex::new(Some(Vec::new()))),
            ended: tokio::sync::watch::channel(None).0,
            stop,
            forward,
        }
    }

    /// A call's block ended: it starts once the next block starts (the block is then whole).
    pub(crate) fn block_ended(
        &mut self,
        context: &AgentContext,
        tool_call: &ToolCall,
        partial: &AssistantMessage,
        config: &AgentLoopConfig,
        emit: &AgentEventSink,
    ) {
        if let Some((pending, partial)) = self.pending.take() {
            self.offer(context, &partial, &pending, config, emit);
        }
        if self.open {
            self.pending = Some((tool_call.clone(), partial.clone()));
        }
    }

    /// The message's next block started: the call whose block ended before it is whole.
    pub(crate) fn block_started(
        &mut self,
        context: &AgentContext,
        config: &AgentLoopConfig,
        emit: &AgentEventSink,
    ) {
        if let Some((pending, partial)) = self.pending.take() {
            self.offer(context, &partial, &pending, config, emit);
        }
    }

    /// Start `tool_call` now when it may start early: a tool that runs one at a time, and every
    /// call before it in the message started early too.
    #[expect(
        clippy::too_many_lines,
        reason = "one call's run, in the order the sequential batch runs it"
    )]
    fn offer(
        &mut self,
        context: &AgentContext,
        partial: &AssistantMessage,
        tool_call: &ToolCall,
        config: &AgentLoopConfig,
        emit: &AgentEventSink,
    ) {
        if !self.open {
            return;
        }
        let one_at_a_time = config.tool_execution == ToolExecutionMode::Sequential
            || find_tool(&context.tools, &tool_call.name).and_then(|tool| tool.execution_mode())
                == Some(ToolExecutionMode::Sequential);
        if !one_at_a_time || tool_call.id.is_empty() {
            self.open = false;
            return;
        }
        if let ToolStart::AtBlockEnd {
            started: Some(started),
        } = &config.tool_start
        {
            started();
        }
        let (ran_tx, ran_rx) = tokio::sync::oneshot::channel::<()>();
        let (finished_tx, finished_rx) = tokio::sync::oneshot::channel::<()>();
        let previous_ran = self.previous_ran.replace(ran_rx);
        let previous_finished = self.previous_finished.replace(finished_rx);
        let sink = holding_sink(Arc::clone(&self.held), Arc::clone(emit));
        let context = clone_context(context);
        let assistant_message = partial.clone();
        let tool_call = tool_call.clone();
        let config = config.clone();
        let signal = self.stop.signal();
        let mut ended: Ended = self.ended.subscribe();
        let id = tool_call.id.clone();
        let task = tokio::spawn(async move {
            if let Some(previous) = previous_ran {
                let _ = previous.await;
            }
            if signal.is_aborted() {
                return Ok(None);
            }
            sink(AgentEvent::ToolExecutionStart {
                tool_call_id: tool_call.id.clone(),
                tool_name: tool_call.name.clone(),
                args: tool_call.arguments.clone(),
            })
            .await?;
            let preparation = prepare_tool_call(
                &context,
                &assistant_message,
                &tool_call,
                &config,
                Some(&signal),
            )
            .await;
            let executed = match preparation {
                Preparation::Immediate { result, is_error } => Err(FinalizedToolCallOutcome {
                    tool_call: tool_call.clone(),
                    result,
                    is_error,
                }),
                Preparation::Prepared(prepared) => {
                    let executed = execute_prepared_tool_call(
                        &prepared,
                        config.tool_progress,
                        Some(&signal),
                        &sink,
                    )
                    .await;
                    Ok((prepared, executed))
                }
            };
            let _ = ran_tx.send(());
            // The rest waits for the message's end: the hook reads the whole message.
            let Ok(ended) = ended
                .wait_for(Option::is_some)
                .await
                .map(|ended| ended.clone())
            else {
                return Ok(None);
            };
            let Some(ended) = ended else {
                return Ok(None);
            };
            if let Some(previous) = previous_finished {
                let _ = previous.await;
            }
            let (final_context, final_message) = ended.as_ref();
            let finalized = match executed {
                Err(immediate) => immediate,
                Ok((prepared, executed)) => {
                    finalize_executed_tool_call(
                        final_context,
                        final_message,
                        &prepared,
                        executed,
                        &config,
                        Some(&signal),
                    )
                    .await?
                }
            };
            emit_tool_execution_end(&finalized, &sink).await?;
            let message = create_tool_result_message(&finalized);
            emit_tool_result_message(&message, &sink).await?;
            let _ = finished_tx.send(());
            Ok(Some((finalized, message)))
        });
        self.started.push((id, task));
    }

    /// The message ended: send the held events, let the started calls finish with the whole
    /// `message` and the `context` it ended in, and wait for those that lead its calls, in order.
    /// Answers their outcomes; a started call the message does not lead with is stopped and
    /// dropped.
    pub(crate) async fn finish(
        mut self,
        context: &AgentContext,
        message: &AssistantMessage,
        emit: &AgentEventSink,
    ) -> anyhow::Result<Vec<(FinalizedToolCallOutcome, ToolResultMessage)>> {
        release(&self.held, emit).await?;
        let started = std::mem::take(&mut self.started);
        if started.is_empty() {
            return Ok(Vec::new());
        }
        let tool_calls: Vec<&ToolCall> = message.tool_calls();
        let _ = self
            .ended
            .send(Some(Arc::new((clone_context(context), message.clone()))));
        let mut settled = Vec::new();
        let mut leading = true;
        for (index, (id, task)) in started.into_iter().enumerate() {
            leading = leading && tool_calls.get(index).is_some_and(|call| call.id == id);
            if !leading {
                self.stop.abort();
            }
            let outcome = task
                .await
                .map_err(|error| anyhow::anyhow!("Early tool execution task failed: {error}"))??;
            match outcome {
                Some(outcome) if leading => settled.push(outcome),
                Some(_) | None => leading = false,
            }
        }
        Ok(settled)
    }
}

impl Drop for EarlyStarts {
    /// A message that does not reach [`EarlyStarts::finish`] (an error, an abort) stops the calls
    /// it started; their held events are never sent.
    fn drop(&mut self) {
        self.stop.abort();
        if let Some(forward) = self.forward.take() {
            forward.abort();
        }
    }
}

/// The early calls' sink: holds their events while the message streams, then passes them on in
/// the order they were sent.
fn holding_sink(held: HeldEvents, emit: AgentEventSink) -> AgentEventSink {
    Arc::new(move |event| {
        let held = Arc::clone(&held);
        let emit = Arc::clone(&emit);
        Box::pin(async move {
            let mut held = held.lock().await;
            match held.as_mut() {
                Some(events) => {
                    events.push(event);
                    Ok(())
                }
                None => emit(event).await,
            }
        })
    })
}

/// Send the held events and pass later ones straight on.
async fn release(held: &HeldEvents, emit: &AgentEventSink) -> anyhow::Result<()> {
    let mut held = held.lock().await;
    for event in held.take().unwrap_or_default() {
        emit(event).await?;
    }
    Ok(())
}
