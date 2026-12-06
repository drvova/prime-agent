//! The kernel notice seam (the TS async-bash-completion wake): the
//! background-job notices (`bash.completed`/`bash.consumed` for a detached
//! command, `bash.quiet` for detached commands that have written nothing for
//! a while, `cell.completed`/`cell.consumed` for a backgrounded cell). Here
//! live
//! the shared notice types, the TS payload validation, and the
//! host-handler registration, plus the in-process sinks a daemonless
//! embedding uses — the notice row steers onto the session's own agent
//! and the embedding's wake fires.

use std::sync::{Arc, Mutex, Weak};

use serde_json::Value;

use crate::kernel::shared::{
    host_handler, HostRequestHandlers, BASH_COMPLETED_REQUEST_TYPE, BASH_QUIET_REQUEST_TYPE,
};
use pa_agent::types::AgentMessage;
use pa_types::session::CustomMessage;

use super::messages::{
    self, CellEnd, QuietJob, ASYNC_BASH_COMPLETION_CUSTOM_TYPE,
    ASYNC_BASH_COMPLETION_PREVIEW_LABEL, ASYNC_BASH_QUIET_PREVIEW_LABEL,
    ASYNC_CELL_COMPLETION_CUSTOM_TYPE, ASYNC_CELL_COMPLETION_PREVIEW_LABEL,
};
use super::{session_message_to_loop, SessionAgentMessage};

/// One kernel notice the host admits as a steering row (TS
/// `_promptInjectedMessage` with `streamingBehavior: "steer"`,
/// `queueIfBusy`, and `resumeIfIdle`): a detached bash completion
/// (`bash.completed`).
#[derive(Debug, Clone)]
pub struct KernelNotice {
    /// The durable custom row the woken or steered turn carries.
    pub row: CustomMessage,
    /// The queue strip's label for the row's preview.
    pub preview_label: &'static str,
    pub delivery: NoticeDelivery,
}

/// What admitting a notice does.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NoticeDelivery {
    /// The row steers onto the session: a busy turn takes it next, an idle session wakes into it.
    Steer,
    /// The row wakes an idle session as [`NoticeDelivery::Steer`] does; a session in a turn
    /// does not take it, since its model is at work and reaches what the row reports itself.
    /// The in-process sink, which has no turn state, steers it.
    WakeIdle,
    /// The row is only recorded: persisted and shown in the transcript, with no turn behind it.
    /// A daemonless embedding has no transcript to show it in and drops it.
    Record,
}

impl KernelNotice {
    /// The `[bash-done]` notice for one finished detached command.
    #[must_use]
    pub fn bash_completion(
        pid: u32,
        command: &str,
        exit_code: i64,
        output: messages::BackgroundOutputTail<'_>,
    ) -> Self {
        Self {
            row: messages::create_async_bash_completion_message(
                pid,
                command,
                exit_code,
                output,
                crate::autonomous::now_millis(),
            ),
            preview_label: ASYNC_BASH_COMPLETION_PREVIEW_LABEL,
            delivery: NoticeDelivery::Steer,
        }
    }

    /// The `[jobs-done]` notice for the background commands one cell
    /// started, once all of them ended.
    #[must_use]
    pub fn jobs_completion(jobs: &[messages::FinishedJob<'_>]) -> Self {
        Self {
            row: messages::create_async_jobs_completion_message(
                jobs,
                crate::autonomous::now_millis(),
            ),
            preview_label: ASYNC_BASH_COMPLETION_PREVIEW_LABEL,
            delivery: NoticeDelivery::Steer,
        }
    }

    /// The `[bash-lost]` notice for one command that was still running when
    /// its kernel ended: it was killed, and no result will come. `call` is
    /// the model's tool call that was waiting for it, if one was.
    #[must_use]
    pub fn bash_lost(pid: u32, command: &str, call: Option<&str>) -> Self {
        Self {
            row: messages::create_async_bash_lost_message(
                pid,
                command,
                call,
                crate::autonomous::now_millis(),
            ),
            preview_label: ASYNC_BASH_COMPLETION_PREVIEW_LABEL,
            delivery: NoticeDelivery::Steer,
        }
    }

    /// The `[cell-done]` notice for one backgrounded cell that ended.
    #[must_use]
    pub fn cell_completion(
        cell: &str,
        end: CellEnd,
        text: &str,
        output: messages::BackgroundOutputTail<'_>,
    ) -> Self {
        Self {
            row: messages::create_async_cell_completion_message(
                cell,
                end,
                text,
                output,
                crate::autonomous::now_millis(),
            ),
            preview_label: ASYNC_CELL_COMPLETION_PREVIEW_LABEL,
            delivery: NoticeDelivery::Steer,
        }
    }
}

/// What admitting one kernel notice did.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NoticeAdmission {
    /// The session took the row: it steers, wakes the session, or is recorded.
    Taken,
    /// A [`NoticeDelivery::WakeIdle`] row a session in a turn did not take.
    DroppedBusy,
    /// Nothing took the row: the session is closed, or has no agent yet.
    NotTaken,
}

/// The queue-admission seam for one kernel notice (the daemon worker's
/// steering lane + runner wake + recovery busy-evidence; the in-process
/// sinks below steer onto the session's own agent). It says what it did
/// with the notice.
pub type KernelNoticeSink = Arc<dyn Fn(KernelNotice) -> NoticeAdmission + Send + Sync>;

/// One `[bash-quiet]` notice the kernel sent (counts only: never a command
/// or output).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct BashQuietFact {
    pub(crate) admission: NoticeAdmission,
    /// The background commands it named.
    pub(crate) jobs: u64,
    /// Which quiet period of the silence it came after.
    pub(crate) step: Option<QuietStep>,
}

/// The back-off steps of one silence: the first quiet period, four times
/// it, sixteen times it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum QuietStep {
    First,
    Second,
    Third,
}

/// Hears each `[bash-quiet]` notice the session's handler answered.
pub(crate) type BashQuietObserver = Arc<dyn Fn(BashQuietFact) + Send + Sync>;

/// Wrap the registered `bash.quiet` handler (the embedding's or the
/// in-process one) so `observer` hears each notice it answered: the jobs
/// and step from the kernel's payload, the admission from the reply. A
/// session without the handler observes nothing.
pub(crate) fn observe_bash_quiet(handlers: &mut HostRequestHandlers, observer: BashQuietObserver) {
    let Some(quiet) = handlers.get(BASH_QUIET_REQUEST_TYPE).cloned() else {
        return;
    };
    handlers.register(
        BASH_QUIET_REQUEST_TYPE,
        host_handler(move |payload| {
            let quiet = Arc::clone(&quiet);
            let observer = Arc::clone(&observer);
            async move {
                let jobs = payload
                    .data
                    .get("jobs")
                    .and_then(Value::as_array)
                    .map_or(0, Vec::len) as u64;
                let step = match payload.data.get("step").and_then(Value::as_u64) {
                    Some(1) => Some(QuietStep::First),
                    Some(2) => Some(QuietStep::Second),
                    Some(3) => Some(QuietStep::Third),
                    Some(_) | None => None,
                };
                let reply = quiet(payload).await;
                let admission = reply.as_ref().ok().and_then(|reply| {
                    match reply.get("admission").and_then(Value::as_str) {
                        Some("delivered") => Some(NoticeAdmission::Taken),
                        Some("dropped_busy") => Some(NoticeAdmission::DroppedBusy),
                        Some("not_taken") => Some(NoticeAdmission::NotTaken),
                        Some(_) | None => None,
                    }
                });
                if let Some(admission) = admission {
                    observer(BashQuietFact {
                        admission,
                        jobs,
                        step,
                    });
                }
                reply
            }
        }),
    );
}

/// The kernel read a finished background job's result before its notice
/// delivered (`bash.consumed`, `cell.consumed`): the queued notice is stale.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BackgroundJobConsumed {
    /// A detached `bash()` command, by pid and command (pids alone are reused).
    Bash { pid: u32, command: String },
    /// A backgrounded Python cell, by its cell id.
    Cell { cell: String },
    /// The background commands of one `[jobs-done]` notice, by pid and
    /// command, every one of them read.
    Jobs { jobs: Vec<(u32, String)> },
}

impl BackgroundJobConsumed {
    /// Whether one queued row (its `customType` and `details`) is this
    /// job's completion notice.
    #[must_use]
    pub fn matches_row(&self, custom_type: Option<&str>, details: &Value) -> bool {
        match self {
            Self::Bash { pid, command } => {
                custom_type == Some(ASYNC_BASH_COMPLETION_CUSTOM_TYPE)
                    && details.get("pid").and_then(Value::as_u64) == Some(u64::from(*pid))
                    && details.get("command").and_then(Value::as_str) == Some(command.as_str())
            }
            Self::Cell { cell } => {
                custom_type == Some(ASYNC_CELL_COMPLETION_CUSTOM_TYPE)
                    && details.get("cell").and_then(Value::as_str) == Some(cell.as_str())
            }
            Self::Jobs { jobs } => {
                custom_type == Some(ASYNC_BASH_COMPLETION_CUSTOM_TYPE)
                    && details
                        .get("jobs")
                        .and_then(Value::as_array)
                        .is_some_and(|listed| {
                            listed.len() == jobs.len()
                                && listed.iter().zip(jobs).all(|(row, (pid, command))| {
                                    row.get("pid").and_then(Value::as_u64) == Some(u64::from(*pid))
                                        && row.get("command").and_then(Value::as_str)
                                            == Some(command.as_str())
                                })
                        })
            }
        }
    }
}

/// Whether a queued row's `customType` is a background job's completion
/// notice (`[bash-done]` or `[cell-done]`): finished work whose wake is
/// still pending delivery.
#[must_use]
pub fn is_background_completion_type(custom_type: Option<&str>) -> bool {
    matches!(
        custom_type,
        Some(ASYNC_BASH_COMPLETION_CUSTOM_TYPE | ASYNC_CELL_COMPLETION_CUSTOM_TYPE)
    )
}

/// The queue-withdrawal seam for one consumed notice.
pub type BackgroundJobConsumedSink = Arc<dyn Fn(BackgroundJobConsumed) + Send + Sync>;

/// The daemonless embedding's wake (TS `resumeIfIdle`): fires after a
/// notice admits its row, so the embedding resumes the idle run.
pub type BashNoticeWake = Arc<dyn Fn() + Send + Sync>;

/// The `bash.completed`/`bash.consumed`/`cell.completed`/`cell.consumed`
/// kernel host handlers (TS `createAsyncBashCompletionHostHandler`,
/// `createAsyncBashConsumedHostHandler`; the cell pair is the same seam for a
/// backgrounded cell).
pub fn register_kernel_notice_host_handlers(
    notice: KernelNoticeSink,
    consumed: BackgroundJobConsumedSink,
    handlers: &mut HostRequestHandlers,
) {
    let completion = Arc::clone(&notice);
    handlers.register(
        BASH_COMPLETED_REQUEST_TYPE,
        host_handler(move |payload| {
            let completion = completion.clone();
            Box::pin(async move {
                let notice = validate_completion(&payload.data)?;
                // Any closed-session gate is the sink's (the daemon
                // worker refuses injections after kill/shutdown like TS
                // `_disposed`; the in-process sinks bind a weak agent).
                completion(notice);
                Ok(serde_json::json!({}))
            })
        }),
    );
    let bash_consumed = Arc::clone(&consumed);
    handlers.register(
        "bash.consumed",
        host_handler(move |payload| {
            let consumed = bash_consumed.clone();
            Box::pin(async move {
                consumed(validate_consumed(&payload.data)?);
                Ok(serde_json::json!({}))
            })
        }),
    );
    let quiet = Arc::clone(&notice);
    handlers.register(
        BASH_QUIET_REQUEST_TYPE,
        host_handler(move |payload| {
            let quiet = quiet.clone();
            Box::pin(async move {
                // What became of it, for the session's counts
                // (`observe_bash_quiet`); the kernel reads nothing here.
                let admission = match quiet(validate_quiet(&payload.data)?) {
                    NoticeAdmission::Taken => "delivered",
                    NoticeAdmission::DroppedBusy => "dropped_busy",
                    NoticeAdmission::NotTaken => "not_taken",
                };
                Ok(serde_json::json!({ "admission": admission }))
            })
        }),
    );
    let cell_completion = notice;
    handlers.register(
        "cell.completed",
        host_handler(move |payload| {
            let completion = cell_completion.clone();
            Box::pin(async move {
                completion(validate_cell_completion(&payload.data)?);
                Ok(serde_json::json!({}))
            })
        }),
    );
    handlers.register(
        "cell.consumed",
        host_handler(move |payload| {
            let consumed = consumed.clone();
            Box::pin(async move {
                consumed(BackgroundJobConsumed::Cell {
                    cell: cell_id(&payload.data)?,
                });
                Ok(serde_json::json!({}))
            })
        }),
    );
}

/// TS `createAsyncBashCompletionHostHandler` validation: a positive
/// integer pid, a non-empty string command, an integer exit code, plus the
/// kernel's bounded output tail (a string and its `outputTruncated` flag).
/// A command lost with its kernel (`lost` true) has neither of the last two.
fn validate_completion(data: &Value) -> anyhow::Result<KernelNotice> {
    // One cell's background commands, all ended: one `[jobs-done]` notice.
    if let Some(jobs) = data.get("jobs") {
        let jobs = jobs
            .as_array()
            .filter(|jobs| jobs.len() >= 2)
            .ok_or_else(|| anyhow::anyhow!("bash.completed jobs must list two or more jobs"))?;
        let finished = jobs
            .iter()
            .map(|entry| {
                let (pid, command) = bash_job(entry)?;
                let exit_code = entry
                    .get("exitCode")
                    .and_then(Value::as_i64)
                    .ok_or_else(|| anyhow::anyhow!("bash.completed exitCode must be an integer"))?;
                Ok((
                    pid,
                    command,
                    exit_code,
                    output_tail("bash.completed", entry)?,
                ))
            })
            .collect::<anyhow::Result<Vec<_>>>()?;
        let finished: Vec<messages::FinishedJob<'_>> = finished
            .iter()
            .map(|(pid, command, exit_code, output)| messages::FinishedJob {
                pid: *pid,
                command,
                exit_code: *exit_code,
                output: *output,
            })
            .collect();
        return Ok(KernelNotice::jobs_completion(&finished));
    }
    let (pid, command) = bash_job(data)?;
    if data.get("lost") == Some(&Value::Bool(true)) {
        let call = match data.get("toolCallId") {
            None => None,
            Some(Value::String(call)) if !call.is_empty() => Some(call.as_str()),
            Some(_) => anyhow::bail!("bash.completed toolCallId must be a non-empty string"),
        };
        return Ok(KernelNotice::bash_lost(pid, &command, call));
    }
    let exit_code = data
        .get("exitCode")
        .and_then(Value::as_i64)
        .ok_or_else(|| anyhow::anyhow!("bash.completed exitCode must be an integer"))?;
    let output = output_tail("bash.completed", data)?;
    Ok(KernelNotice::bash_completion(
        pid, &command, exit_code, output,
    ))
}

/// The `bash.quiet` payload: a non-empty `jobs` array, each entry a
/// non-empty job id, a positive pid, a non-empty command, its run and quiet
/// times in milliseconds, and its bounded output tail.
fn validate_quiet(data: &Value) -> anyhow::Result<KernelNotice> {
    let jobs = data
        .get("jobs")
        .and_then(Value::as_array)
        .filter(|jobs| !jobs.is_empty())
        .ok_or_else(|| anyhow::anyhow!("bash.quiet jobs must be a non-empty array"))?
        .iter()
        .map(|entry| {
            let (pid, command) = bash_job(entry)?;
            let millis = |key: &str| {
                entry
                    .get(key)
                    .and_then(Value::as_u64)
                    .ok_or_else(|| anyhow::anyhow!("bash.quiet {key} must be a whole number"))
            };
            let (output, output_truncated) = match output_tail("bash.quiet", entry)? {
                messages::BackgroundOutputTail::Complete(tail) => (tail.to_string(), false),
                messages::BackgroundOutputTail::Truncated(tail) => (tail.to_string(), true),
            };
            Ok(QuietJob {
                job: entry
                    .get("job")
                    .and_then(Value::as_str)
                    .filter(|job| !job.is_empty())
                    .ok_or_else(|| anyhow::anyhow!("bash.quiet job must be a non-empty string"))?
                    .to_string(),
                pid,
                command,
                elapsed_ms: millis("elapsedMs")?,
                quiet_ms: millis("quietMs")?,
                output,
                output_truncated,
            })
        })
        .collect::<anyhow::Result<Vec<_>>>()?;
    Ok(KernelNotice {
        row: messages::create_async_bash_quiet_message(&jobs, crate::autonomous::now_millis()),
        preview_label: ASYNC_BASH_QUIET_PREVIEW_LABEL,
        delivery: NoticeDelivery::WakeIdle,
    })
}

/// The kernel's bounded output tail: a string and its `outputTruncated` flag.
fn output_tail<'a>(
    request: &str,
    data: &'a Value,
) -> anyhow::Result<messages::BackgroundOutputTail<'a>> {
    let tail = data
        .get("output")
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow::anyhow!("{request} output must be a string"))?;
    match data.get("outputTruncated").and_then(Value::as_bool) {
        Some(true) => Ok(messages::BackgroundOutputTail::Truncated(tail)),
        Some(false) => Ok(messages::BackgroundOutputTail::Complete(tail)),
        None => anyhow::bail!("{request} outputTruncated must be a boolean"),
    }
}

/// The `cell.completed` payload (`rlm/cells.py` `_notify_completion`): a
/// non-empty cell id, the end status, the value or traceback text, and the
/// bounded output tail.
fn validate_cell_completion(data: &Value) -> anyhow::Result<KernelNotice> {
    let cell = cell_id(data)?;
    let end = match data.get("status").and_then(Value::as_str) {
        Some("ok") => CellEnd::Ok,
        Some("error") => CellEnd::Error,
        Some("interrupted") => CellEnd::Interrupted,
        _ => anyhow::bail!("cell.completed status must be ok, error or interrupted"),
    };
    let text = data
        .get("text")
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow::anyhow!("cell.completed text must be a string"))?;
    let output = output_tail("cell.completed", data)?;
    Ok(KernelNotice::cell_completion(&cell, end, text, output))
}

/// A `cell.*` request's non-empty cell id.
fn cell_id(data: &Value) -> anyhow::Result<String> {
    data.get("cell")
        .and_then(Value::as_str)
        .filter(|cell| !cell.is_empty())
        .map(str::to_string)
        .ok_or_else(|| anyhow::anyhow!("cell request cell must be a non-empty string"))
}

/// TS `createAsyncBashConsumedHostHandler` validation: a positive integer pid and a
/// non-empty command (pids are reused across handles, so the command disambiguates).
fn validate_consumed(data: &Value) -> anyhow::Result<BackgroundJobConsumed> {
    if let Some(jobs) = data.get("jobs") {
        let jobs = jobs
            .as_array()
            .ok_or_else(|| anyhow::anyhow!("bash.consumed jobs must be a list of jobs"))?
            .iter()
            .map(bash_job)
            .collect::<anyhow::Result<Vec<_>>>()?;
        return Ok(BackgroundJobConsumed::Jobs { jobs });
    }
    let (pid, command) = bash_job(data)?;
    Ok(BackgroundJobConsumed::Bash { pid, command })
}

/// A `bash.*` request's job: its positive pid and non-empty command.
fn bash_job(data: &Value) -> anyhow::Result<(u32, String)> {
    let pid = data
        .get("pid")
        .and_then(Value::as_u64)
        .filter(|pid| *pid > 0 && u32::try_from(*pid).is_ok())
        .ok_or_else(|| anyhow::anyhow!("bash.completed pid must be a positive integer"))?
        as u32;
    let command = data
        .get("command")
        .and_then(Value::as_str)
        .filter(|command| !command.is_empty())
        .ok_or_else(|| anyhow::anyhow!("bash.completed command must be a non-empty string"))?
        .to_string();
    Ok((pid, command))
}

/// The session's agent through which the in-process sinks steer and
/// withdraw: late-bound because the handlers register before the agent
/// exists, and weak so the handler -> agent -> kernel -> handler graph
/// stays acyclic (a dropped session's handlers bind nothing).
pub type BashNoticeAgentSlot = Arc<Mutex<Option<Weak<pa_agent::agent::Agent>>>>;

/// The in-process notice sink over one session's own agent: a [`NoticeDelivery::Steer`] notice
/// steers its row onto the agent's steering queue and fires the embedding's wake; a
/// [`NoticeDelivery::Record`] notice has no transcript to land in and drops.
#[must_use]
pub fn in_process_notice_sink(
    wake: &BashNoticeWake,
    agent_slot: &BashNoticeAgentSlot,
) -> KernelNoticeSink {
    let notice_wake = Arc::clone(wake);
    let notice_slot = Arc::clone(agent_slot);
    Arc::new(move |notice| {
        match notice.delivery {
            NoticeDelivery::Steer | NoticeDelivery::WakeIdle => {}
            NoticeDelivery::Record => return NoticeAdmission::NotTaken,
        }
        let Some(agent) = bound_agent(&notice_slot) else {
            return NoticeAdmission::NotTaken;
        };
        let Some(row) = session_message_to_loop(&SessionAgentMessage::Custom(notice.row)) else {
            return NoticeAdmission::NotTaken;
        };
        agent.steer(row);
        notice_wake();
        NoticeAdmission::Taken
    })
}

/// The notice handlers of a daemonless embedding over one session's own
/// agent: each notice goes to `notice` (the in-process sink steers its row,
/// `[bash-done]`, onto the agent's steering queue
/// and fires the embedding's wake: TS `queueIfBusy: true` +
/// `resumeIfIdle: true`; an embedding's own sink admits it its way); a
/// consumed notice withdraws the queued completion row from the agent.
pub fn register_in_process_kernel_notice_handlers(
    notice: &KernelNoticeSink,
    agent_slot: &BashNoticeAgentSlot,
    handlers: &mut HostRequestHandlers,
) {
    let notice = Arc::clone(notice);
    let consumed_slot = Arc::clone(agent_slot);
    let consumed: BackgroundJobConsumedSink = Arc::new(move |notice| {
        let Some(agent) = bound_agent(&consumed_slot) else {
            return;
        };
        // One read withdraws one notice (TS 5865-5869; the daemon's
        // front-most rule): pid reuse can queue an identical key twice
        // and the read belongs to the older handle.
        let withdrawn = std::cell::Cell::new(false);
        agent.remove_queued_messages(|row| {
            !withdrawn.get() && is_queued_completion_row(row, &notice) && {
                withdrawn.set(true);
                true
            }
        });
    });
    register_kernel_notice_host_handlers(notice, consumed, handlers);
}

/// The bound agent behind the late slot, when the session still lives.
fn bound_agent(slot: &BashNoticeAgentSlot) -> Option<Arc<pa_agent::agent::Agent>> {
    slot.lock()
        .expect("bash notice agent slot lock")
        .as_ref()
        .and_then(Weak::upgrade)
}

/// Whether one queued loop row is the completion notice of this job.
fn is_queued_completion_row(row: &AgentMessage, notice: &BackgroundJobConsumed) -> bool {
    let AgentMessage::Custom(custom) = row else {
        return false;
    };
    notice.matches_row(
        custom.payload.get("customType").and_then(Value::as_str),
        custom.payload.get("details").unwrap_or(&Value::Null),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::kernel::shared::{HostHandlerFn, HostRequestPayload};
    use std::sync::atomic::{AtomicUsize, Ordering};

    fn completed_payload(pid: u64, command: &str, exit_code: i64) -> Value {
        serde_json::json!({
            "type": "bash.completed",
            "pid": pid,
            "command": command,
            "exitCode": exit_code,
            "output": "",
            "outputTruncated": false,
        })
    }

    async fn dispatch(handler: &HostHandlerFn, data: Value) -> anyhow::Result<Value> {
        handler(HostRequestPayload { data }).await
    }

    fn wired_agent() -> (
        Arc<pa_agent::agent::Agent>,
        BashNoticeAgentSlot,
        Arc<AtomicUsize>,
        HostRequestHandlers,
    ) {
        let agent = Arc::new(pa_agent::agent::Agent::new(
            pa_agent::agent::AgentOptions::default(),
        ));
        let slot: BashNoticeAgentSlot = Arc::new(Mutex::new(Some(Arc::downgrade(&agent))));
        let wakes = Arc::new(AtomicUsize::new(0));
        let wake = {
            let wakes = Arc::clone(&wakes);
            Arc::new(move || {
                wakes.fetch_add(1, Ordering::SeqCst);
            }) as BashNoticeWake
        };
        let mut handlers = HostRequestHandlers::default();
        register_in_process_kernel_notice_handlers(
            &in_process_notice_sink(&wake, &slot),
            &slot,
            &mut handlers,
        );
        (agent, slot, wakes, handlers)
    }

    #[tokio::test]
    async fn completed_queues_the_bash_done_row_and_fires_the_wake() {
        let (agent, _slot, wakes, handlers) = wired_agent();
        let handler = handlers
            .get("bash.completed")
            .expect("the completion handler registered")
            .clone();
        let reply = dispatch(&handler, completed_payload(4321, "sleep 1", 7))
            .await
            .expect("the notice is accepted");
        assert_eq!(reply, serde_json::json!({}));
        assert_eq!(
            wakes.load(Ordering::SeqCst),
            1,
            "the admission fired the wake"
        );
        let queued = agent.remove_queued_messages(|_| true);
        assert_eq!(queued.len(), 1, "one row queued on the agent");
        let AgentMessage::Custom(custom) = &queued[0] else {
            panic!("the queued row is the custom notice: {queued:?}");
        };
        assert_eq!(
            custom.payload.get("customType").and_then(Value::as_str),
            Some(ASYNC_BASH_COMPLETION_CUSTOM_TYPE)
        );
        assert_eq!(
            custom
                .payload
                .pointer("/details/pid")
                .and_then(Value::as_u64),
            Some(4321)
        );
        assert_eq!(
            custom
                .payload
                .pointer("/details/exitCode")
                .and_then(Value::as_i64),
            Some(7)
        );
        assert_eq!(
            custom
                .payload
                .pointer("/details/command")
                .and_then(Value::as_str),
            Some("sleep 1")
        );
        assert!(
            custom
                .payload
                .get("content")
                .and_then(Value::as_str)
                .is_some_and(|text| text.contains("[bash-done pid:4321 exit:7]")),
            "the row carries the notice header: {}",
            custom.payload
        );
    }

    #[tokio::test]
    async fn consumed_withdraws_the_front_most_queued_row() {
        let (agent, _slot, _wakes, handlers) = wired_agent();
        let completed = handlers
            .get("bash.completed")
            .expect("the completion handler registered")
            .clone();
        // Pid reuse queues an identical key twice (the read belongs to
        // the older handle).
        dispatch(&completed, completed_payload(4321, "sleep 1", 0))
            .await
            .expect("the first notice is accepted");
        dispatch(&completed, completed_payload(4321, "sleep 1", 0))
            .await
            .expect("the second notice is accepted");
        assert!(agent.has_queued_messages());

        let consumed = handlers
            .get("bash.consumed")
            .expect("the consumed handler registered")
            .clone();
        dispatch(
            &consumed,
            serde_json::json!({ "type": "bash.consumed", "pid": 4321, "command": "sleep 1" }),
        )
        .await
        .expect("the withdrawal is accepted");
        let remaining = agent.remove_queued_messages(|_| true);
        assert_eq!(
            remaining.len(),
            1,
            "one read withdrew the front-most row; the second identical row stayed"
        );
    }

    #[tokio::test]
    async fn cell_completed_queues_the_cell_done_row_and_cell_consumed_withdraws_it() {
        let (agent, _slot, wakes, handlers) = wired_agent();
        let completed = handlers
            .get("cell.completed")
            .expect("the cell completion handler registered")
            .clone();
        let payload = |cell: &str| {
            serde_json::json!({
                "type": "cell.completed",
                "cell": cell,
                "status": "ok",
                "output": "after",
                "outputTruncated": false,
                "text": "'finished'",
            })
        };
        assert!(
            dispatch(
                &completed,
                serde_json::json!({ "cell": "c1", "status": "done" })
            )
            .await
            .is_err(),
            "an unknown status is refused"
        );
        dispatch(&completed, payload("c1"))
            .await
            .expect("the first notice is accepted");
        dispatch(&completed, payload("c2"))
            .await
            .expect("the second notice is accepted");
        assert_eq!(wakes.load(Ordering::SeqCst), 2);

        let consumed = handlers
            .get("cell.consumed")
            .expect("the cell consumed handler registered")
            .clone();
        dispatch(
            &consumed,
            serde_json::json!({ "type": "cell.consumed", "cell": "c1" }),
        )
        .await
        .expect("the withdrawal is accepted");
        let remaining = agent.remove_queued_messages(|_| true);
        let [AgentMessage::Custom(custom)] = remaining.as_slice() else {
            panic!("only the other cell's notice stays queued: {remaining:?}");
        };
        assert_eq!(
            (
                custom.payload.get("customType"),
                custom.payload.get("content"),
                custom.payload.get("details"),
            ),
            (
                Some(&serde_json::json!("async_cell_completion")),
                Some(&serde_json::json!(
                    "[cell-done cell:c2 status:ok]\n\nValue:\n```\n'finished'\n```\n\nOutput:\n```\nafter\n```"
                )),
                Some(&serde_json::json!({ "cell": "c2", "status": "ok" })),
            )
        );
    }

    #[test]
    fn a_lost_command_is_announced_as_lost_with_no_exit_code() {
        let notice = validate_completion(&serde_json::json!({
            "pid": 4321,
            "command": "sleep 600",
            "lost": true,
        }))
        .expect("a lost command needs no exit code or output");
        assert_eq!(
            (
                notice.row.custom_type.as_str(),
                notice.row.content.text(),
                notice.row.details,
                notice.delivery,
            ),
            (
                ASYNC_BASH_COMPLETION_CUSTOM_TYPE,
                "[bash-lost pid:4321]\n\nCommand: \"sleep 600\"\n\n\
                 This command was still running when the session's kernel ended \
                 (the session was stopped or restarted, or its host exited), so it \
                 was killed and has no result. Start it again if you still need it."
                    .to_string(),
                Some(serde_json::json!({
                    "pid": 4321,
                    "command": "sleep 600",
                    "lost": true,
                })),
                NoticeDelivery::Steer,
            )
        );
    }

    /// One cell's background commands are one `[jobs-done]` row, and its
    /// withdrawal names exactly the commands the row lists.
    #[test]
    fn a_cells_commands_are_one_jobs_done_row_its_withdrawal_matches() {
        let entry = |pid: u64, command: &str, exit_code: i64, output: &str| {
            serde_json::json!({
                "pid": pid, "command": command, "exitCode": exit_code,
                "output": output, "outputTruncated": false,
            })
        };
        let notice = validate_completion(&serde_json::json!({
            "jobs": [entry(11, "make a", 0, "built a"), entry(12, "make b", 2, "")],
        }))
        .expect("two finished jobs");
        let details = notice.row.details.clone().unwrap_or_default();
        let withdrawal = |jobs: Value| {
            validate_consumed(&serde_json::json!({ "jobs": jobs }))
                .expect("a jobs withdrawal")
                .matches_row(Some(notice.row.custom_type.as_str()), &details)
        };
        assert_eq!(
            (
                notice.row.content.text(),
                notice.delivery,
                withdrawal(serde_json::json!([
                    {"pid": 11, "command": "make a"}, {"pid": 12, "command": "make b"}
                ])),
                withdrawal(serde_json::json!([{"pid": 11, "command": "make a"}])),
            ),
            (
                "[jobs-done count:2 failed:1]\n\n\
                 pid:11 exit:0 \"make a\"\n\
                 pid:12 exit:2 \"make b\"\n\n\
                 ## pid:11\n\nOutput:\n```\nbuilt a\n```\n\n\
                 ## pid:12\n\nOutput: (none)"
                    .to_string(),
                NoticeDelivery::Steer,
                true,
                false,
            )
        );
    }

    #[test]
    fn completion_validation_matches_the_ts_contract() {
        assert!(validate_completion(&completed_payload(4321, "sleep 1", 0)).is_ok());
        assert!(validate_completion(&completed_payload(0, "sleep 1", 0)).is_err());
        assert!(validate_completion(&completed_payload(4321, "", 0)).is_err());
        assert!(validate_completion(&serde_json::json!({
            "type": "bash.completed",
            "pid": 4321,
            "command": "sleep 1",
            "exitCode": "0",
        }))
        .is_err());
    }
}
