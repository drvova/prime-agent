//! The kernel's cooperative scheduler: the host bridge every host function
//! sends its request through, and the fan-outs (`par-map`, `par`) whose
//! tasks have their host requests in flight together.
//!
//! The scheduler is Scheme (`scheduler/fan_out.scm`), kernel plumbing under
//! reserved `%` names no cell reaches. A fan-out's tasks run on the cell's
//! thread, one at a time; a task that sends a host request
//! (`%host-request`) submits it ([`super::host_requests`]), parks its
//! continuation under the request's ticket and lets the next task run. Once
//! no task can run, the scheduler waits for whichever parked ticket answers
//! first (`%host-await-any`) and resumes that task with its reply. So tasks
//! interleave only at their host requests, as JavaScript's `async`
//! functions do at an `await`: a task's Scheme state never changes under it
//! between two requests.
//!
//! - At most the session's `kernelHostConcurrency` requests of one fan-out
//!   are in flight; a task over that waits, before it sends, for a slot.
//! - What a task prints is kept on ports of its own and written out in task
//!   order as the tasks end, so the cell's output reads as if they ran one
//!   after another.
//! - The first task in order that fails stops every task after it: their
//!   requests are withdrawn (`%host-withdraw`) and they never run again;
//!   its error is raised once the tasks before it end (each of which a
//!   sequential run would have run first). `settle: #t` keeps every task
//!   running and returns each one's outcome.
//! - A task's dynamic extent is left and entered again at each park: a
//!   `dynamic-wind` around a host call runs its `after` thunk as the task
//!   parks and its `before` thunk as it resumes, and `guard`,
//!   `parameterize` and the exception handlers are the task's own again
//!   when it resumes.
//! - A cell stopped inside a fan-out stops every parked request with it
//!   (each ticket's task watches the cell's signal), and the next cell
//!   starts outside any fan-out (`chez/kernel.ss` `%kernel-cell-run`).
//! - Steps: time parked takes none, as time in any host function.
//!
//! A `map` or `for-each` of one of the kernel's read-only host functions
//! (`web-search`, `web-read`, `web-crawl`, `output-read`, `rlm-query`, as the kernel
//! binds them) over two or more items runs as a fan-out on its own
//! (`chez/prelude/lists.ss` `%overlapped?`, registered by `scheduler/read_only.scm`): the calls only read, so running
//! them together changes nothing a plain loop would show but its time, and
//! its first failure in order is the one raised. Any other function, a
//! `lambda` that calls one of them included, runs item by item as before:
//! a write or a command is never reordered.

use std::sync::Arc;

use serde_json::{json, Value};

use super::cell::{self, CellRecord};
use super::engine::{self, Arity, Reply};
use super::sources::{self, Source};
use super::SessionEnvironment;
use crate::kernel::shared::ConcurrencyFact;

/// The Scheme side: the host bridge, the scheduler, `par-map` and `par`.
pub(super) const SCHEME: &Source = sources::named("scheduler/fan_out");

/// The kernel's read-only host functions, registered once their sources
/// are loaded: a `map` of one of them overlaps its calls.
pub(super) const READ_ONLY: &Source = sources::named("scheduler/read_only");

/// The primitive that reports each fan-out a cell ran (adoption counts).
pub(super) const NOTE: &str = "%fan-out-note";

/// The session value holding `kernelHostConcurrency`, as text.
pub(super) const CONCURRENCY: &str = "%host-concurrency";

/// The most host requests one fan-out has in flight when the setting names
/// none.
pub(crate) const DEFAULT_HOST_CONCURRENCY: u32 = 8;

/// Bind the scheduler's session value and its report in `engine`: each
/// fan-out a cell ran is counted (adoption counts) and shown on the cell's
/// result card, with each task's status and time.
pub(super) fn define(engine: &mut dyn engine::KernelEngine, session: &SessionEnvironment) {
    let observer = session.on_concurrency.clone();
    engine.define_primitive(
        NOTE,
        Arity::Exactly(5),
        Arc::new(move |arguments| {
            let count = |at: usize| {
                arguments
                    .data(at)
                    .ok()
                    .and_then(Value::as_f64)
                    .map_or(0, |count| count as u64)
            };
            let kind = arguments.text(3).unwrap_or_default();
            let tasks: Vec<(&str, u64)> = arguments
                .data(4)
                .ok()
                .and_then(Value::as_array)
                .map_or_default(|tasks| {
                    tasks
                        .iter()
                        .filter_map(|task| {
                            Some((task.get(0)?.as_str()?, task.get(1)?.as_f64()? as u64))
                        })
                        .collect()
                });
            if let Some(observer) = &observer {
                observer(ConcurrencyFact::FanOut {
                    tasks: count(0),
                    overlapped: count(1),
                    failed: count(2) > 0,
                    automatic: kind == "map",
                    stopped: tasks
                        .iter()
                        .filter(|(status, _)| *status == "stopped")
                        .count() as u64,
                });
            }
            if let Some(cell) = cell::current() {
                cell.record(CellRecord::FanOut(card(kind, &tasks)));
            }
            Ok(Reply::Void)
        }),
    );
    engine.define_text(CONCURRENCY, Some(&session.host_concurrency.to_string()));
}

/// The most tasks of one fan-out its card row lists; `count` says how many
/// it had.
const CARD_TASKS: usize = 64;

/// One fan-out as the cell's result card shows it (`fanOuts` on the
/// tool-result details): `{kind, count, tasks: [{status, durationMs}]}`,
/// the tasks in order, the first [`CARD_TASKS`] of them.
fn card(kind: &str, tasks: &[(&str, u64)]) -> Value {
    json!({
        "kind": kind,
        "count": tasks.len(),
        "tasks": tasks
            .iter()
            .take(CARD_TASKS)
            .map(|(status, duration_ms)| json!({ "status": status, "durationMs": duration_ms }))
            .collect::<Vec<_>>(),
    })
}

#[cfg(test)]
mod tests;
