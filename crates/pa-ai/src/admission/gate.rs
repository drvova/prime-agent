//! The admission gate on the provider request path: the provider is invoked only once the
//! request holds a permit, and the permit goes back with what the request observed (outcome,
//! time to the first event, the provider's rate-limit headers).

use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex};

use pa_types::control::{LimitReport, Observation, Outcome, Priority};
use tokio::sync::{OwnedSemaphorePermit, Semaphore};
use tokio_util::sync::CancellationToken;

use super::keys::{self, Pick, Rotation};
use super::{
    current_source, note_outcome, note_wait, now_ms, parse_limit_report, process_priority,
    AdmissionKey, AdmissionRequest, AdmissionSource, Grant,
};
use crate::event_stream::{
    initial_assistant_message, AssistantMessageEventStream, AssistantMessageEventWriter,
};
use crate::registry::Provider;
use crate::types::{
    AssistantMessage, AssistantMessageEvent, Context, ErrorStopReason, Model, ProviderResponse,
    SimpleStreamOptions, StopReason, StreamOptions,
};
use crate::utils_inner::prewarm::OriginActivity;

/// A server-requested wait longer than this is a quota reset, not pacing: the turn fails with
/// the provider's error, so the admission controller does not block the key for it.
const PACING_RETRY_AFTER_CAP_MS: u64 = 60_000;

/// The options of one provider call, in either facade's shape.
pub(crate) enum CallOptions {
    Native(Option<StreamOptions>),
    Simple(SimpleStreamOptions),
}

impl CallOptions {
    fn base(&self) -> Option<&StreamOptions> {
        match self {
            Self::Native(options) => options.as_ref(),
            Self::Simple(options) => Some(&options.base),
        }
    }

    fn base_mut(&mut self) -> Option<&mut StreamOptions> {
        match self {
            Self::Native(options) => options.as_mut(),
            Self::Simple(options) => Some(&mut options.base),
        }
    }

    fn start(
        &self,
        provider: &dyn Provider,
        model: &Model,
        context: &Context,
    ) -> AssistantMessageEventStream {
        match self {
            Self::Native(options) => provider.stream(model, context, options.as_ref()),
            Self::Simple(options) => provider.stream_simple(model, context, Some(options)),
        }
    }
}

/// Start `provider` on `model` once the request holds a provider permit (and a slot under the
/// provider's configured cap, [`super::caps`]). Unpaced providers (scripted fixtures) start at
/// once. The returned stream carries the provider's events verbatim; an abort while waiting ends
/// it as an aborted message without a request. A request with a key pool (`rotation`) is sent
/// with the pool's next usable key, and one whose key was throttled or rejected before any
/// output is sent again at once with another usable key ([`super::keys`]).
pub(crate) fn admitted_stream(
    provider: Arc<dyn Provider>,
    model: &Model,
    context: &Context,
    mut options: CallOptions,
    rotation: Option<Rotation>,
) -> AssistantMessageEventStream {
    if !provider.paced() {
        return options.start(provider.as_ref(), model, context);
    }
    let priority = options
        .base()
        .and_then(|base| base.priority)
        .unwrap_or_else(process_priority);
    // The response hook records the status and headers for the observation; the caller's own
    // hook still runs.
    let response: Arc<Mutex<Option<ProviderResponse>>> = Arc::new(Mutex::new(None));
    let signal = options.base().and_then(|base| base.signal.clone());
    if let Some(base) = options.base_mut() {
        let caller_hook = base.on_response.take();
        let captured = Arc::clone(&response);
        base.on_response = Some(Arc::new(move |seen: ProviderResponse, model: &Model| {
            *captured
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(seen.clone());
            if let Some(hook) = &caller_hook {
                hook(seen, model);
            }
        }));
    }
    let (writer, outer) = AssistantMessageEventStream::new();
    let mut call = Call {
        provider,
        rotations_left: rotation
            .as_ref()
            .map_or(0, |rotation| rotation.keys.len().saturating_sub(1)),
        rotation,
        next_key: None,
        cap: super::caps::cap(&model.provider),
        source: current_source(),
        priority,
        enqueued_at_ms: now_ms(),
        options,
        response,
        signal,
    };
    // The origin's pooled connection is in use until the request settles; its idle clock (the
    // turn-start re-warm's input) restarts then.
    let activity = OriginActivity::start(&model.api, &model.base_url);
    // The common case waits for nothing: the provider starts here, as it would unpaced, and
    // only the forwarding (which reads the outcome back) runs on a task.
    let first = call.try_admit(model, context);
    if call.rotation.is_none() {
        if let Some(attempt) = first {
            tokio::spawn(async move {
                call.pump(attempt, &writer).await;
                drop(activity);
            });
            return outer;
        }
    }
    let model = model.clone();
    let context = context.clone();
    tokio::spawn(async move {
        let mut next = first;
        loop {
            let attempt = if let Some(attempt) = next.take() {
                attempt
            } else if let Some(attempt) = call.admit(&model, &context).await {
                attempt
            } else {
                let mut aborted = initial_assistant_message(&model.api, &model.provider, &model.id);
                aborted.stop_reason = StopReason::Aborted;
                writer.push(AssistantMessageEvent::Error {
                    reason: ErrorStopReason::Aborted,
                    error: aborted,
                });
                return;
            };
            match call.pump(attempt, &writer).await {
                Pumped::Forwarded => break,
                Pumped::Rotate => {
                    super::ROTATIONS.fetch_add(1, Ordering::Relaxed);
                }
            }
        }
        drop(activity);
    });
    outer
}

/// One request through the gate, across the attempts its key pool allows.
struct Call {
    provider: Arc<dyn Provider>,
    options: CallOptions,
    rotation: Option<Rotation>,
    /// Sends left with another key after a throttled or rejected one.
    rotations_left: usize,
    /// The key the next attempt sends with, chosen when the last one was given up.
    next_key: Option<usize>,
    cap: Option<Arc<Semaphore>>,
    source: Arc<dyn AdmissionSource>,
    priority: Priority,
    enqueued_at_ms: u64,
    response: Arc<Mutex<Option<ProviderResponse>>>,
    signal: Option<CancellationToken>,
}

/// One started provider request and what it holds.
struct Attempt {
    inner: AssistantMessageEventStream,
    grant: Grant,
    /// The slot under the provider's configured cap, returned when the attempt settles.
    slot: Option<OwnedSemaphorePermit>,
    /// The pool key the attempt was sent with.
    key: Option<usize>,
    started: std::time::Instant,
}

/// How an attempt's events left the gate.
enum Pumped {
    /// Forwarded to the caller, who has the request's result.
    Forwarded,
    /// Withheld: the attempt's key was throttled or rejected before any output, and the request
    /// goes again with [`Call::next_key`].
    Rotate,
}

impl Call {
    fn request(&self, model: &Model) -> AdmissionRequest {
        AdmissionRequest {
            key: AdmissionKey::for_request(model, self.options.base()),
            priority: self.priority,
            enqueued_at_ms: self.enqueued_at_ms,
        }
    }

    /// Send pool key `key` (the request's own key when `None`) on the provider.
    fn start(
        &mut self,
        model: &Model,
        context: &Context,
        grant: Grant,
        slot: Option<OwnedSemaphorePermit>,
        key: Option<usize>,
    ) -> Attempt {
        *self
            .response
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = None;
        Attempt {
            inner: self.options.start(self.provider.as_ref(), model, context),
            grant,
            slot,
            key,
            started: std::time::Instant::now(),
        }
    }

    /// The request's options carry pool key `key` from here on.
    fn use_key(&mut self, key: Option<usize>) {
        if let (Some(index), Some(rotation)) = (key, &self.rotation) {
            if let Some(base) = self.options.base_mut() {
                base.api_key = Some(rotation.keys[index].clone());
            }
        }
    }

    /// The attempt that needs no wait: a free slot, a usable key, and a permit at once.
    fn try_admit(&mut self, model: &Model, context: &Context) -> Option<Attempt> {
        let slot = match &self.cap {
            Some(cap) => Some(Arc::clone(cap).try_acquire_owned().ok()?),
            None => None,
        };
        let key = match &self.rotation {
            Some(rotation) => match keys::ring().pick(rotation, now_ms()) {
                Pick::Key(index) => Some(index),
                Pick::Wait { .. } | Pick::Exhausted => return None,
            },
            None => None,
        };
        self.use_key(key);
        let grant = self.source.try_acquire(&self.request(model))?;
        Some(self.start(model, context, grant, slot, key))
    }

    /// `work`'s output, or `None` when the request is aborted first.
    async fn until_aborted<T>(&self, work: impl std::future::Future<Output = T>) -> Option<T> {
        match &self.signal {
            Some(signal) => tokio::select! {
                output = work => Some(output),
                () = signal.cancelled() => None,
            },
            None => Some(work.await),
        }
    }

    /// Wait for a slot under the provider's cap, a usable key, and a permit, then start the
    /// provider. `None` when the request is aborted while it waits: it holds nothing then.
    async fn admit(&mut self, model: &Model, context: &Context) -> Option<Attempt> {
        let slot = match self.cap.clone() {
            Some(cap) => {
                if let Ok(slot) = Arc::clone(&cap).try_acquire_owned() {
                    Some(slot)
                } else {
                    super::SLOT_QUEUED.fetch_add(1, Ordering::Relaxed);
                    // The cap's semaphore is never closed: an error is no cap.
                    self.until_aborted(cap.acquire_owned()).await?.ok()
                }
            }
            None => None,
        };
        let key = match (&self.rotation, self.next_key.take()) {
            (None, _) => None,
            (Some(_), Some(index)) => Some(index),
            (Some(rotation), None) => loop {
                let now = now_ms();
                match keys::ring().pick(rotation, now) {
                    Pick::Key(index) => break Some(index),
                    // Every key was rejected: the request's own key sends, and its error is the
                    // turn's.
                    Pick::Exhausted => break Some(rotation.original),
                    // A quota reset is not waited out: the soonest key sends, and the provider's
                    // error is the turn's.
                    Pick::Wait { index, until_ms }
                        if until_ms - now > PACING_RETRY_AFTER_CAP_MS =>
                    {
                        break Some(index)
                    }
                    Pick::Wait { until_ms, .. } => {
                        super::COOLDOWN_WAITS.fetch_add(1, Ordering::Relaxed);
                        let pause = std::time::Duration::from_millis(until_ms - now);
                        self.until_aborted(tokio::time::sleep(pause)).await?;
                    }
                }
            },
        };
        self.use_key(key);
        let mut acquire = self.source.acquire(self.request(model));
        let grant = match &self.signal {
            Some(signal) => tokio::select! {
                grant = &mut acquire => grant,
                () = signal.cancelled() => {
                    // Let the acquire settle and hand its permit straight back: a remote
                    // source may already be granting a lease that only a release returns.
                    tokio::spawn(async move { drop(acquire.await) });
                    return None;
                }
            },
            None => acquire.await,
        };
        note_wait(grant.waited_ms);
        Some(self.start(model, context, grant, slot, key))
    }

    /// Forward the attempt's events verbatim, then return the permit with what the request
    /// observed. An attempt on a pool key withholds its `Start` until the first output: when
    /// its key turns out throttled or rejected and another key is usable, nothing reaches the
    /// caller and the request goes again ([`Pumped::Rotate`]).
    async fn pump(&mut self, attempt: Attempt, writer: &AssistantMessageEventWriter) -> Pumped {
        let Attempt {
            mut inner,
            grant,
            slot,
            key,
            started,
        } = attempt;
        let mut withheld = key.map(|_| Vec::new());
        let mut first_output_ms = None;
        while let Some(event) = inner.next_event().await {
            // The latency sample is the time to the first model output: providers push `Start`
            // before the response arrives.
            if !matches!(event, AssistantMessageEvent::Start { .. }) {
                first_output_ms.get_or_insert_with(|| {
                    u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX)
                });
            }
            match (&mut withheld, &event) {
                (
                    Some(held),
                    AssistantMessageEvent::Start { .. } | AssistantMessageEvent::Error { .. },
                ) => held.push(event),
                (Some(held), _) => {
                    for held in held.drain(..) {
                        writer.push(held);
                    }
                    withheld = None;
                    writer.push(event);
                }
                (None, _) => writer.push(event),
            }
        }
        let result = inner.result().await;
        let response = self
            .response
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        let reported = response
            .as_ref()
            .map_or_else(LimitReport::default, |response| {
                parse_limit_report(&response.headers)
            });
        let (outcome, status) = classify(&result, response.as_ref());
        note_outcome(outcome);
        let observation = Observation {
            outcome,
            latency_ms: first_output_ms.filter(|_| outcome == Outcome::Success),
            limits: LimitReport {
                retry_after_ms: reported
                    .retry_after_ms
                    .filter(|wait| *wait <= PACING_RETRY_AFTER_CAP_MS),
                ..reported
            },
        };
        if grant.finish(observation) {
            super::note_decrease();
        }
        drop(slot);
        if let (Some(held), Some(rotation), Some(index)) = (withheld, &self.rotation, key) {
            let now = now_ms();
            let ring = keys::ring();
            let given_up = match (outcome, status) {
                (Outcome::Throttled | Outcome::Overloaded, _) => {
                    ring.cool(
                        rotation,
                        index,
                        now.saturating_add(keys::cooldown_ms(&reported)),
                    );
                    true
                }
                (_, Some(status @ (401 | 403))) => {
                    if ring.mark_bad(rotation, index) {
                        super::BAD_KEYS.fetch_add(1, Ordering::Relaxed);
                        let (provider, position, count) =
                            (&rotation.provider, index + 1, rotation.keys.len());
                        tracing::warn!(
                            "{provider} rejected API key {position} of {count} (HTTP {status}); \
                             the key is skipped until the process restarts"
                        );
                    }
                    true
                }
                (Outcome::Success | Outcome::Failed, _) => false,
            };
            if given_up && self.rotations_left > 0 {
                if let Pick::Key(next) = ring.pick(rotation, now) {
                    self.rotations_left -= 1;
                    self.next_key = Some(next);
                    return Pumped::Rotate;
                }
            }
            for held in held {
                writer.push(held);
            }
        }
        writer.end(Some(result));
        Pumped::Forwarded
    }
}

/// How one finished request ended, and the HTTP status of a failed one.
fn classify(
    result: &AssistantMessage,
    response: Option<&ProviderResponse>,
) -> (Outcome, Option<u64>) {
    match result.stop_reason {
        StopReason::Error => {
            let failure = result
                .diagnostics
                .iter()
                .flatten()
                .find(|diagnostic| diagnostic.type_ == "provider_stream_failure")
                .and_then(|diagnostic| diagnostic.details.as_ref());
            let kind = failure
                .and_then(|details| details.get("kind"))
                .and_then(serde_json::Value::as_str);
            let status = failure
                .and_then(|details| details.get("status"))
                .and_then(serde_json::Value::as_u64)
                .or_else(|| response.map(|response| u64::from(response.status)));
            let outcome = match (kind, status) {
                (Some("rate_limit"), _) | (_, Some(429)) => Outcome::Throttled,
                (Some("overloaded"), _) | (_, Some(503 | 529)) => Outcome::Overloaded,
                _ => Outcome::Failed,
            };
            (outcome, status)
        }
        StopReason::Aborted => (Outcome::Failed, None),
        StopReason::Stop | StopReason::Length | StopReason::ToolUse => (Outcome::Success, None),
    }
}
