//! The host requests a session's kernel has in flight, each under a ticket.
//!
//! Every host request a cell sends goes through two of the kernel's
//! primitives, reserved `%` names no cell reaches (`%publish!` in
//! `chez/prelude/core.ss` never copies one into the cells' environment):
//!
//! - `(%host-submit type payload-json)` starts the request and returns its
//!   ticket, an exact integer. On the cell's thread it asks the session's
//!   handler for the request's future, which is where the call policy is
//!   asked (`HostRequestHandlers::gated`), exactly once, with the cell
//!   waiting, and then hands the future to the session's runtime as a task of
//!   its own, in the session's scope.
//! - `(%host-await-any tickets)` waits until one of the given tickets has its
//!   reply and returns it as JSON: `{"ticket": n, "value": ...}` or
//!   `{"ticket": n, "error": "..."}`. The other tickets stay in flight.
//!
//! - `(%host-withdraw tickets)` takes back tickets the cell will not await
//!   (the tasks of a fan-out after the first that failed): each request is
//!   stopped as a stopped cell stops it, and its reply is never read.
//!
//! A cell in the background (its call returned) does not wait on the engine:
//! `%host-await-any` answers it `P<cell id>` instead, with its tickets left in
//! flight, and the cell parks off the engine (`super::cell` `parking`); its
//! thread waits for the reply ([`HostRequests::await_for`] off the engine)
//! and the cell goes on with it.
//!
//! `%host-request` (`super::scheduler`) is a submit and an await of that one
//! ticket, so a cell sees what it saw when the request ran on its own
//! thread; inside a fan-out (`par-map`, `par`) the scheduler parks the task
//! that sent it and awaits the tickets of every parked task at once.
//!
//! A cell stopped while its tickets are in flight: each ticket's task watches
//! the signal of the cell that submitted it and drops the handler's future
//! when it is cancelled (an open question is then withdrawn from the user,
//! within [`WITHDRAW_WAIT`]), so the task ends and the await returns. A cell
//! awaits only its own tickets, so every wait ends with the cell that waits.
//! A ticket dropped from the table (its kernel's end) aborts its task.

use std::collections::HashMap;
use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::task::{Context, Poll};

use anyhow::anyhow;
use pa_types::session_scope::{self, SessionScope};
use serde_json::{json, Value};
use tokio_util::sync::CancellationToken;

use super::cell::{self, CellHandle};
use super::engine::{self, Arity, Reply};
use crate::kernel::call_policy::{Admission, CallKind};
use crate::kernel::shared::{HostRequestHandlers, HostRequestPayload, END_TURN_REQUEST_TYPE};

/// The primitive that starts a host request.
pub(super) const SUBMIT: &str = "%host-submit";

/// The primitive that waits for one of a cell's host requests.
pub(super) const AWAIT_ANY: &str = "%host-await-any";

/// The primitive that takes back host requests a cell will not await.
pub(super) const WITHDRAW: &str = "%host-withdraw";

/// How long a stopped cell waits for the host to take back the question it
/// had open.
const WITHDRAW_WAIT: std::time::Duration = std::time::Duration::from_secs(2);

/// Define [`SUBMIT`] and [`AWAIT_ANY`] in `engine`: requests answered by the
/// session's `handlers` (`rlm.end_turn` by the kernel itself, asking
/// `admission`), run on `runtime`. Returns the table, which a parked
/// cell's thread waits on off the engine.
pub(super) fn define(
    engine: &mut dyn engine::KernelEngine,
    handlers: HostRequestHandlers,
    admission: Admission,
    runtime: tokio::runtime::Handle,
) -> Arc<HostRequests> {
    let requests = Arc::new(HostRequests {
        handlers,
        admission,
        runtime,
        next: AtomicU64::new(1),
        in_flight: Mutex::new(HashMap::new()),
    });
    let submitting = Arc::clone(&requests);
    engine.define_primitive(
        SUBMIT,
        Arity::Exactly(2),
        Arc::new(move |arguments| {
            let ticket = submitting.submit(arguments.text(0)?, arguments.text(1)?);
            Ok(Reply::Data(json!(ticket), engine::Shape::Tool))
        }),
    );
    let awaiting = Arc::clone(&requests);
    engine.define_primitive(
        AWAIT_ANY,
        Arity::Exactly(1),
        Arc::new(move |arguments| {
            let tickets = tickets(AWAIT_ANY, arguments.data(0)?)?;
            awaiting
                .await_for(cell::current().as_ref(), &tickets, Waiting::OnEngine)
                .map(Reply::Text)
        }),
    );
    let withdrawing = Arc::clone(&requests);
    engine.define_primitive(
        WITHDRAW,
        Arity::Exactly(1),
        Arc::new(move |arguments| {
            let tickets = tickets(WITHDRAW, arguments.data(0)?)?;
            withdrawing.withdraw(&tickets).map(|()| Reply::Void)
        }),
    );
    requests
}

/// The tickets a primitive was given, a list of exact integers (a whole
/// number the JSON bridge carried as a float is one too).
fn tickets(primitive: &str, given: &Value) -> Result<Vec<u64>, String> {
    given
        .as_array()
        .and_then(|tickets| {
            tickets
                .iter()
                .map(|ticket| {
                    ticket.as_u64().or_else(|| {
                        ticket
                            .as_f64()
                            .filter(|whole| whole.fract() == 0.0 && *whole >= 0.0)
                            .map(|whole| whole as u64)
                    })
                })
                .collect::<Option<Vec<_>>>()
        })
        .ok_or_else(|| format!("{primitive}: the tickets must be a list of tickets"))
}

/// Where a wait for a reply runs.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Waiting {
    /// On the engine, in a cell's Scheme: a cell in the background parks.
    OnEngine,
    /// On a parked cell's thread, off the engine: it waits.
    OffEngine,
}

/// One session kernel's host requests, by ticket.
pub(super) struct HostRequests {
    handlers: HostRequestHandlers,
    admission: Admission,
    runtime: tokio::runtime::Handle,
    /// The next ticket: tickets are never reused in a kernel.
    next: AtomicU64,
    /// Every ticket submitted and not yet answered by an await.
    in_flight: Mutex<HashMap<u64, Ticket>>,
}

/// One host request in flight.
struct Ticket {
    /// The request's type, for the reply of a task that ended without one.
    request_type: String,
    /// The cell that submitted it, `None` outside a cell (a source's load).
    cell: Option<String>,
    reply: Pending,
}

/// A ticket's reply: known when it was submitted, or its task's.
enum Pending {
    /// `{"value": ...}` or `{"error": "..."}`.
    Answered(Value),
    Running(Task),
}

/// A request's task on the session's runtime, aborted when dropped.
struct Task {
    handle: tokio::task::JoinHandle<Value>,
    /// Stops the request as its cell's stop does (`HostRequests::withdraw`).
    withdrawn: CancellationToken,
    /// Left to end on its own when dropped.
    detached: bool,
}

impl Task {
    /// Drop the task without aborting it.
    fn detach(mut self) {
        self.detached = true;
    }
}

impl Drop for Task {
    fn drop(&mut self) {
        if !self.detached {
            self.handle.abort();
        }
    }
}

impl HostRequests {
    /// Start the request `request_type` with `payload` (JSON text) for the
    /// running cell, and return its ticket.
    fn submit(&self, request_type: &str, payload: &str) -> u64 {
        let running = cell::current();
        let reply = match (
            request_type == END_TURN_REQUEST_TYPE,
            self.handlers.get(request_type),
            serde_json::from_str::<Value>(payload),
        ) {
            // The kernel's own answer, as the Python kernel's manager gave
            // it: the running cell is marked, and its result ends the turn.
            // The one request answered here rather than by a handler asks
            // the policy here.
            (true, _, payload) => Pending::Answered(
                match self
                    .admission
                    .admit(CallKind::HostRequest {
                        kind: END_TURN_REQUEST_TYPE,
                        payload: payload.as_ref().unwrap_or(&Value::Null),
                    })
                    .and_then(|()| {
                        running.as_ref().ok_or_else(|| {
                            anyhow!("rlm.end_turn has no running cell to end the turn for")
                        })
                    })
                    .and_then(CellHandle::end_turn)
                {
                    Ok(value) => json!({ "value": value }),
                    Err(error) => json!({ "error": format!("{error:#}") }),
                },
            ),
            (false, None, _) => Pending::Answered(
                json!({ "error": format!("unknown host request: {request_type}") }),
            ),
            (false, Some(_), Err(error)) => Pending::Answered(
                json!({ "error": format!("{request_type}: payload is not JSON: {error}") }),
            ),
            (false, Some(handler), Ok(data)) => {
                let question = (request_type == "question.ask")
                    .then(|| data.get("id").cloned())
                    .flatten();
                // A question waits for the user inside the turn: the cell's
                // yield window stops until it is answered or withdrawn.
                let held = match (&question, &running) {
                    (Some(_), Some(cell)) => {
                        cell.hold(None);
                        Some(cell.clone())
                    }
                    (None, _) | (_, None) => None,
                };
                // Here, on the cell's thread with the cell waiting: the call
                // policy is asked as the handler is called.
                let request = handler(HostRequestPayload { data });
                // Stopped with its cell, or alone when it is withdrawn.
                let withdrawn = running
                    .as_ref()
                    .map_or_else(CancellationToken::new, |cell| cell.signal().child_token());
                let answer = answer(
                    request,
                    Withdrawal {
                        question,
                        held,
                        cancel: self.handlers.get("question.cancel").cloned(),
                    },
                    withdrawn.clone(),
                    request_type.to_string(),
                );
                Pending::Running(Task {
                    handle: self.runtime.spawn(InScope {
                        scope: session_scope::current(),
                        future: Some(Box::pin(answer)),
                    }),
                    withdrawn,
                    detached: false,
                })
            }
        };
        let ticket = self.next.fetch_add(1, Ordering::Relaxed);
        let mut in_flight = self
            .in_flight
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        // A cell that left without awaiting its tickets (stopped in a
        // fan-out) left them here, each ended with that cell's signal.
        let cell = running.as_ref().map(CellHandle::id);
        in_flight.retain(|_, entry| {
            entry.cell.as_deref() == cell
                || matches!(&entry.reply, Pending::Running(task) if !task.handle.is_finished())
        });
        in_flight.insert(
            ticket,
            Ticket {
                request_type: request_type.to_string(),
                cell: running.as_ref().map(|cell| cell.id().to_string()),
                reply,
            },
        );
        ticket
    }

    /// Wait until one of `tickets`, `cell`'s own, has its reply, and return
    /// it with its ticket; the others stay in flight. A cell `waiting` on the
    /// engine that is (or moves) in the background parks instead
    /// (`super::cell` `parking`): the tickets stay in flight, the cell is told
    /// which it waits on, and the reply is the park, `P<cell id>`.
    pub(super) fn await_for(
        &self,
        cell: Option<&CellHandle>,
        tickets: &[u64],
        waiting: Waiting,
    ) -> Result<String, String> {
        if tickets.is_empty() {
            return Err(format!("{AWAIT_ANY}: no ticket to wait for"));
        }
        let owner = cell.map(|cell| cell.id().to_string());
        let mut taken: Vec<(u64, Ticket)> = {
            let mut in_flight = self
                .in_flight
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            for ticket in tickets {
                match in_flight.get(ticket) {
                    None => return Err(format!("{AWAIT_ANY}: no request has ticket {ticket}")),
                    // Its task watches another cell's signal, which would not
                    // end this cell's wait.
                    Some(other) if other.cell != owner => {
                        return Err(format!(
                            "{AWAIT_ANY}: ticket {ticket} belongs to another cell"
                        ));
                    }
                    Some(_) => {}
                }
            }
            tickets
                .iter()
                .filter_map(|ticket| in_flight.remove_entry(ticket))
                .collect()
        };
        let ready = taken
            .iter_mut()
            .find_map(|(ticket, entry)| match &mut entry.reply {
                Pending::Answered(reply) => Some((*ticket, std::mem::take(reply))),
                Pending::Running(_) => None,
            });
        if let Some((ticket, reply)) = ready {
            taken.retain(|(other, _)| *other != ticket);
            self.put_back(taken);
            return Ok(with_ticket(ticket, reply));
        }
        let parking = match (waiting, cell) {
            (Waiting::OnEngine, Some(cell)) => Some(cell),
            (Waiting::OnEngine | Waiting::OffEngine, None) | (Waiting::OffEngine, Some(_)) => None,
        };
        let running = taken
            .iter_mut()
            .filter_map(|(_, entry)| match &mut entry.reply {
                Pending::Running(task) => Some(&mut task.handle),
                Pending::Answered(_) => None,
            });
        // Every task ends with its cell's signal: see the module docs. A reply
        // that is ready wins over a park.
        let answered = self.runtime.block_on(async {
            tokio::select! {
                biased;
                (reply, at, _) = futures::future::select_all(running) => Some((reply, at)),
                () = async {
                    match parking {
                        Some(cell) => cell.moved_to_background().await,
                        None => std::future::pending().await,
                    }
                } => None,
            }
        });
        let Some((reply, at)) = answered else {
            self.put_back(taken);
            let cell = parking.expect("only a cell on the engine parks");
            cell.park(tickets.to_vec());
            return Ok(format!("P{}", cell.id()));
        };
        let (ticket, finished) = taken.swap_remove(at);
        self.put_back(taken);
        let reply = match reply {
            Ok(reply) => reply,
            // The handler panicked on the runtime: the panic was reported
            // there, and is raised again here, where the cell called, as
            // when the handler ran on the cell's thread.
            Err(error) if error.is_panic() => std::panic::resume_unwind(error.into_panic()),
            Err(_) => json!({
                "error": format!(
                    "{}: the session's runtime ended before the host answered",
                    finished.request_type
                )
            }),
        };
        Ok(with_ticket(ticket, reply))
    }

    /// Take back `tickets`, the running cell's own: each request is stopped
    /// as its cell's stop would stop it (an open question is withdrawn from
    /// the user) and ends on its own; no reply of it is read.
    fn withdraw(&self, tickets: &[u64]) -> Result<(), String> {
        let cell = cell::current().map(|cell| cell.id().to_string());
        let mut in_flight = self
            .in_flight
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        if let Some(ticket) = tickets.iter().find(|ticket| {
            in_flight
                .get(ticket)
                .is_some_and(|entry| entry.cell != cell)
        }) {
            return Err(format!(
                "{WITHDRAW}: ticket {ticket} belongs to another cell"
            ));
        }
        for ticket in tickets {
            if let Some(Ticket {
                reply: Pending::Running(task),
                ..
            }) = in_flight.remove(ticket)
            {
                // Stopped, then left to end on its own rather than aborted:
                // the task takes the request back from the host (an open
                // question from the user) before it ends.
                task.withdrawn.cancel();
                task.detach();
            }
        }
        Ok(())
    }

    /// Return `tickets` to the table, still in flight.
    fn put_back(&self, tickets: Vec<(u64, Ticket)>) {
        if !tickets.is_empty() {
            self.in_flight
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .extend(tickets);
        }
    }
}

/// `reply` (`{"value"}` or `{"error"}`) with its ticket.
fn with_ticket(ticket: u64, mut reply: Value) -> String {
    if let Value::Object(fields) = &mut reply {
        fields.insert("ticket".to_string(), json!(ticket));
    }
    reply.to_string()
}

/// What a stopped request takes back from the host.
struct Withdrawal {
    /// The id of the question the request asks the user, if it asks one.
    question: Option<Value>,
    /// The cell whose yield window the question holds.
    held: Option<CellHandle>,
    /// The session's `question.cancel` handler.
    cancel: Option<crate::kernel::shared::HostHandlerFn>,
}

/// A request's task: the handler's answer as `{"value"}` or `{"error"}`, or,
/// once it is `stopped` (its cell stopped, or the ticket withdrawn), the
/// handler's future dropped (which withdraws the request) and an error saying
/// so.
async fn answer(
    request: crate::kernel::shared::HostHandlerFuture,
    withdrawal: Withdrawal,
    stopped: CancellationToken,
    request_type: String,
) -> Value {
    let answered = tokio::select! {
        answer = request => Some(answer),
        () = stopped.cancelled() => None,
    };
    if let Some(cell) = &withdrawal.held {
        cell.release();
    }
    match answered {
        Some(Ok(value)) => json!({ "value": value }),
        Some(Err(error)) => json!({ "error": format!("{error:#}") }),
        None => {
            // An open question must leave the user's terminal with its cell.
            if let (Some(id), Some(cancel)) = (withdrawal.question, withdrawal.cancel) {
                // Bounded: the cell is being stopped and must leave the
                // engine whatever the host does.
                let withdrawn = tokio::time::timeout(
                    WITHDRAW_WAIT,
                    cancel(HostRequestPayload {
                        data: json!({ "type": "question.cancel", "id": id }),
                    }),
                )
                .await;
                match withdrawn {
                    Ok(Ok(_)) => {}
                    Ok(Err(error)) => {
                        tracing::warn!("the host refused question.cancel: {error:#}");
                    }
                    Err(_) => {
                        tracing::warn!("the host did not answer question.cancel in time");
                    }
                }
            }
            json!({ "error": format!("{request_type}: the cell was stopped while it waited") })
        }
    }
}

/// A future polled, and dropped, in a session's scope: the scope follows
/// threads, and a runtime's worker may run another session's tasks or none.
struct InScope<F> {
    scope: Option<Arc<SessionScope>>,
    future: Option<Pin<Box<F>>>,
}

impl<F: Future> Future for InScope<F> {
    type Output = F::Output;

    fn poll(mut self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<F::Output> {
        let _scope = session_scope::enter(self.scope.clone());
        match self.future.as_mut() {
            Some(future) => future.as_mut().poll(context),
            None => Poll::Pending,
        }
    }
}

impl<F> Drop for InScope<F> {
    fn drop(&mut self) {
        let _scope = session_scope::enter(self.scope.take());
        drop(self.future.take());
    }
}

#[cfg(test)]
mod tests;
