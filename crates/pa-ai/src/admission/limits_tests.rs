//! Configured provider caps and key-pool rotation through the admission gate, against a scripted
//! paced provider.

use std::sync::{Arc, Mutex};

use tokio::sync::Notify;
use tokio_util::sync::CancellationToken;

use super::keys::{KeyRing, Pick, Rotation};
use super::{admitted_stream, set_provider_limits, CallOptions};
use crate::event_stream::{initial_assistant_message, AssistantMessageEventStream};
use crate::registry::Provider;
use crate::types::{
    AssistantMessageEvent, Context, DoneStopReason, ErrorStopReason, Model, ProviderResponse,
    SimpleStreamOptions, StopReason, StreamOptions,
};

/// How the scripted provider answers one request.
#[derive(Clone)]
enum Answer {
    Ok,
    /// Answer once `Notify` is notified.
    Hold(Arc<Notify>),
    /// Fail with this HTTP status and headers.
    Status(u16, &'static [(&'static str, &'static str)]),
}

type Answers = Box<dyn Fn(&str) -> Answer + Send + Sync>;

/// A paced provider answering per api key; it records each request it starts as
/// `(label, api key)`, the label being the request's session id.
struct Scripted {
    sent: Arc<Mutex<Vec<(String, String)>>>,
    answers: Answers,
}

impl Scripted {
    fn new(answers: impl Fn(&str) -> Answer + Send + Sync + 'static) -> Arc<Self> {
        Arc::new(Self {
            sent: Arc::default(),
            answers: Box::new(answers),
        })
    }

    fn sent(&self) -> Vec<(String, String)> {
        self.sent.lock().unwrap().clone()
    }
}

impl Provider for Scripted {
    fn api(&self) -> &'static str {
        "scripted-limits"
    }

    fn stream(
        &self,
        model: &Model,
        context: &Context,
        options: Option<&StreamOptions>,
    ) -> AssistantMessageEventStream {
        self.stream_simple(
            model,
            context,
            Some(&SimpleStreamOptions::from_base(
                options.cloned().unwrap_or_default(),
            )),
        )
    }

    fn stream_simple(
        &self,
        model: &Model,
        _context: &Context,
        options: Option<&SimpleStreamOptions>,
    ) -> AssistantMessageEventStream {
        let base = options.map_or_else(StreamOptions::default, |options| options.base.clone());
        let key = base.api_key.clone().unwrap_or_default();
        self.sent
            .lock()
            .unwrap()
            .push((base.session_id.clone().unwrap_or_default(), key.clone()));
        let answer = (self.answers)(&key);
        let (writer, stream) = AssistantMessageEventStream::new();
        let model = model.clone();
        tokio::spawn(async move {
            let message = initial_assistant_message(&model.api, &model.provider, &model.id);
            writer.push(AssistantMessageEvent::Start {
                partial: message.clone(),
            });
            match answer {
                Answer::Ok => {}
                Answer::Hold(release) => release.notified().await,
                Answer::Status(status, headers) => {
                    if let Some(hook) = &base.on_response {
                        let headers = headers
                            .iter()
                            .map(|(name, value)| ((*name).to_string(), (*value).to_string()))
                            .collect();
                        hook(ProviderResponse { status, headers }, &model);
                    }
                    let mut error = message;
                    error.stop_reason = StopReason::Error;
                    error.error_message = Some(format!("HTTP {status}"));
                    writer.push(AssistantMessageEvent::Error {
                        reason: ErrorStopReason::Error,
                        error,
                    });
                    return;
                }
            }
            let mut done = message;
            done.stop_reason = StopReason::Stop;
            writer.push(AssistantMessageEvent::Done {
                reason: DoneStopReason::Stop,
                message: done,
            });
        });
        stream
    }
}

fn model(provider: &str) -> Model {
    serde_json::from_value(serde_json::json!({
        "id": "m", "name": "m", "api": "scripted-limits", "provider": provider,
        "baseUrl": "http://127.0.0.1:9", "reasoning": false, "input": ["text"],
        "cost": { "input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0 },
        "contextWindow": 128_000, "maxTokens": 256
    }))
    .unwrap()
}

fn options(label: &str, key: &str, signal: Option<CancellationToken>) -> StreamOptions {
    StreamOptions {
        api_key: Some(key.to_string()),
        session_id: Some(label.to_string()),
        signal,
        ..StreamOptions::default()
    }
}

fn send(
    provider: &Arc<Scripted>,
    model: &Model,
    options: StreamOptions,
    rotation: Option<Rotation>,
) -> AssistantMessageEventStream {
    admitted_stream(
        Arc::clone(provider) as Arc<dyn Provider>,
        model,
        &Context::default(),
        CallOptions::Simple(SimpleStreamOptions::from_base(options)),
        rotation,
    )
}

fn pool(provider: &str) -> Rotation {
    Rotation {
        provider: provider.to_string(),
        keys: vec!["key-a".to_string(), "key-b".to_string()],
        original: 0,
    }
}

/// A cap of one holds the second request until the first settles, and a waiter aborted in the
/// queue leaves it without ever being sent: the request behind it gets the slot.
#[tokio::test]
async fn a_cap_of_one_serializes_requests_and_an_aborted_waiter_frees_its_place() {
    let release = Arc::new(Notify::new());
    let held = Arc::clone(&release);
    let provider = Scripted::new(move |_| Answer::Hold(Arc::clone(&held)));
    let model = model("capped-provider");
    set_provider_limits([("capped-provider".to_string(), 1)]);

    let first = send(&provider, &model, options("first", "k", None), None);
    let abort = CancellationToken::new();
    let aborted = send(
        &provider,
        &model,
        options("aborted", "k", Some(abort.clone())),
        None,
    );
    let third = send(&provider, &model, options("third", "k", None), None);
    // The current-thread scheduler runs the two waiters' tasks, which queue for the slot.
    tokio::task::yield_now().await;
    abort.cancel();
    let aborted = aborted.result().await.stop_reason;
    let sent_while_held = provider.sent();
    release.notify_one();
    let first = first.result().await.stop_reason;
    release.notify_one();
    let third = third.result().await.stop_reason;

    assert_eq!(
        (sent_while_held, provider.sent(), [first, aborted, third]),
        (
            vec![("first".to_string(), "k".to_string())],
            vec![
                ("first".to_string(), "k".to_string()),
                ("third".to_string(), "k".to_string()),
            ],
            [StopReason::Stop, StopReason::Aborted, StopReason::Stop],
        )
    );
}

/// A 429 on key A is not the caller's: the request goes again at once on key B, the caller sees
/// one clean answer, and later requests skip A until its `retry-after` passes.
#[tokio::test]
async fn a_throttled_key_rotates_the_retry_and_cools_until_its_reset() {
    let provider = Scripted::new(|key| match key {
        "key-a" => Answer::Status(429, &[("retry-after", "30")]),
        _ => Answer::Ok,
    });
    let model = model("rotating-provider");
    let rotation = pool("rotating-provider");

    let mut first = send(
        &provider,
        &model,
        options("first", "key-a", None),
        Some(rotation.clone()),
    );
    // The caller sees one start and no error: the throttled attempt's events were withheld.
    let mut events = (0, 0);
    while let Some(event) = first.next_event().await {
        events.0 += usize::from(matches!(event, AssistantMessageEvent::Start { .. }));
        events.1 += usize::from(matches!(event, AssistantMessageEvent::Error { .. }));
    }
    let second = send(
        &provider,
        &model,
        options("second", "key-a", None),
        Some(rotation.clone()),
    )
    .result()
    .await
    .stop_reason;

    // The cooldown is shared and ends at the provider's reset.
    let ring = KeyRing::default();
    ring.cool(&rotation, 0, 1_000);
    let picks = [ring.pick(&rotation, 999), ring.pick(&rotation, 1_000)];

    assert_eq!(
        (events, second, provider.sent(), picks),
        (
            (1, 0),
            StopReason::Stop,
            vec![
                ("first".to_string(), "key-a".to_string()),
                ("first".to_string(), "key-b".to_string()),
                ("second".to_string(), "key-b".to_string()),
            ],
            [Pick::Key(1), Pick::Key(0)],
        )
    );
}

/// A 401 marks the key bad for the process: the request rotates, and no later request is sent
/// with it, however long after.
#[tokio::test]
async fn a_rejected_key_is_skipped_from_then_on() {
    let provider = Scripted::new(|key| match key {
        "key-a" => Answer::Status(401, &[]),
        _ => Answer::Ok,
    });
    let model = model("rejecting-provider");
    let rotation = pool("rejecting-provider");
    let mut stops = Vec::new();
    for label in ["first", "second", "third"] {
        stops.push(
            send(
                &provider,
                &model,
                options(label, "key-a", None),
                Some(rotation.clone()),
            )
            .result()
            .await
            .stop_reason,
        );
    }
    assert_eq!(
        (stops, provider.sent()),
        (
            vec![StopReason::Stop; 3],
            vec![
                ("first".to_string(), "key-a".to_string()),
                ("first".to_string(), "key-b".to_string()),
                ("second".to_string(), "key-b".to_string()),
                ("third".to_string(), "key-b".to_string()),
            ],
        )
    );
}

/// Only a request whose own key is one of the pool's rotates: a session's own key (outside the
/// pool) and a pinned named credential are sent alone.
#[test]
fn a_pinned_key_never_rotates() {
    let keys = || vec!["key-a".to_string(), "key-b".to_string()];
    let pinned_credential = StreamOptions {
        admission_credential: Some("named".to_string()),
        ..options("pinned", "key-a", None)
    };
    assert_eq!(
        [
            Rotation::for_request("p", keys(), Some(&options("own", "session-key", None))),
            Rotation::for_request("p", keys(), Some(&pinned_credential)),
            Rotation::for_request(
                "p",
                vec!["key-b".to_string()],
                Some(&options("one", "key-b", None))
            ),
            Rotation::for_request("p", keys(), Some(&options("pooled", "key-b", None))),
        ],
        [
            None,
            None,
            None,
            Some(Rotation {
                provider: "p".to_string(),
                keys: keys(),
                original: 1,
            }),
        ]
    );
}
