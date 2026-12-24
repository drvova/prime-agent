//! Gemini explicit caching against an in-process stand-in for the Gemini API: the request shapes
//! are the documented ones (`POST /v1beta/cachedContents`, `cachedContent` on the generate body,
//! `DELETE /v1beta/{name}`); no test touches the network.

use std::collections::{BTreeMap, BTreeSet};
use std::net::SocketAddr;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use serde_json::{json, Value};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::mpsc;

use pa_types::session_scope::{self, SessionScope};

use crate::providers::google::{stream_google, GoogleOptions};
use crate::types::{Context, Model, StopReason, StreamOptions};

/// One request the stand-in received.
#[derive(Debug, Clone)]
struct Seen {
    method: String,
    path: String,
    body: Value,
}

type Responder = dyn Fn(&Seen) -> (u16, String) + Send + Sync;

/// Serve the Gemini API's cache and generate endpoints on loopback: each request is recorded,
/// sent on the returned channel, and answered by `respond` (status, body).
async fn serve(
    respond: Arc<Responder>,
) -> (
    SocketAddr,
    Arc<Mutex<Vec<Seen>>>,
    mpsc::UnboundedReceiver<Seen>,
) {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let seen = Arc::new(Mutex::new(Vec::new()));
    let (sender, receiver) = mpsc::unbounded_channel();
    let log = Arc::clone(&seen);
    tokio::spawn(async move {
        loop {
            let Ok((mut socket, _)) = listener.accept().await else {
                return;
            };
            let respond = Arc::clone(&respond);
            let log = Arc::clone(&log);
            let sender = sender.clone();
            tokio::spawn(async move {
                let mut request = Vec::new();
                let mut chunk = [0u8; 8192];
                let (head_end, content_length) = loop {
                    let read = socket.read(&mut chunk).await.unwrap();
                    assert!(read > 0, "request ended before its head");
                    request.extend_from_slice(&chunk[..read]);
                    if let Some(pos) = request.windows(4).position(|w| w == b"\r\n\r\n") {
                        let head = String::from_utf8_lossy(&request[..pos]).to_lowercase();
                        let length = head
                            .lines()
                            .find_map(|line| {
                                line.strip_prefix("content-length:")
                                    .and_then(|value| value.trim().parse().ok())
                            })
                            .unwrap_or(0usize);
                        break (pos + 4, length);
                    }
                };
                while request.len() < head_end + content_length {
                    let read = socket.read(&mut chunk).await.unwrap();
                    assert!(read > 0, "request ended before its body");
                    request.extend_from_slice(&chunk[..read]);
                }
                let head = String::from_utf8_lossy(&request[..head_end]).to_string();
                let mut line = head.lines().next().unwrap().split(' ');
                let body = &request[head_end..head_end + content_length];
                let seen = Seen {
                    method: line.next().unwrap().to_string(),
                    path: line.next().unwrap().to_string(),
                    body: serde_json::from_slice(body).unwrap_or(Value::Null),
                };
                let (status, reply) = respond(&seen);
                log.lock().unwrap().push(seen.clone());
                let _ = sender.send(seen);
                let content_type = if reply.starts_with("data:") {
                    "text/event-stream"
                } else {
                    "application/json"
                };
                let response = format!(
                    "HTTP/1.1 {status} X\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{reply}",
                    reply.len()
                );
                socket.write_all(response.as_bytes()).await.unwrap();
            });
        }
    });
    (addr, seen, receiver)
}

const CACHE_NAME: &str = "cachedContents/prefix-1";
const GENERATE_PATH: &str = "/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse";

fn stop_sse() -> String {
    let chunk = json!({
        "candidates": [{ "content": { "role": "model", "parts": [{ "text": "ok" }] }, "finishReason": "STOP" }],
        "usageMetadata": { "promptTokenCount": 9000, "cachedContentTokenCount": 8990, "candidatesTokenCount": 1 }
    });
    format!("data: {chunk}\n\n")
}

/// A stand-in whose create answers `create` and whose generate answers `generate` for a request
/// naming the entry (an uncached generate always succeeds).
fn api(create: (u16, String), cached_generate: u16) -> Arc<Responder> {
    Arc::new(
        move |seen: &Seen| match (seen.method.as_str(), seen.path.as_str()) {
            ("POST", "/v1beta/cachedContents") => create.clone(),
            ("POST", GENERATE_PATH)
                if seen.body.get("cachedContent").is_some() && cached_generate != 200 =>
            {
                (
                    cached_generate,
                    json!({ "error": { "code": cached_generate } }).to_string(),
                )
            }
            ("POST", GENERATE_PATH) => (200, stop_sse()),
            _ => (200, "{}".to_string()),
        },
    )
}

fn created() -> (u16, String) {
    (200, json!({ "name": CACHE_NAME, "model": "models/gemini-2.5-flash", "expireTime": "2026-12-08T00:05:00Z" }).to_string())
}

/// A Gemini 2.5 model served by the stand-in at `addr`, whose root counts as documented.
fn model(addr: SocketAddr) -> Model {
    let root = format!("http://{addr}/v1beta");
    super::test_roots::allow(&root);
    serde_json::from_value(json!({
        "id": "gemini-2.5-flash", "name": "Gemini 2.5 Flash",
        "api": "google-generative-ai", "provider": "google",
        "baseUrl": root, "reasoning": false, "input": ["text"],
        "cost": { "input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0 },
        "contextWindow": 1_048_576, "maxTokens": 8192
    }))
    .unwrap()
}

/// A context whose static prefix clears Gemini 2.5's 2,048-token floor.
fn context() -> Context {
    serde_json::from_value(json!({
        "systemPrompt": "You are terse. ".repeat(800),
        "messages": [{ "role": "user", "content": "hi", "timestamp": 1 }],
        "tools": [{ "name": "eval", "description": "Run a cell.", "parameters": { "type": "object", "properties": {} } }]
    }))
    .unwrap()
}

fn options() -> GoogleOptions {
    GoogleOptions::from_base(StreamOptions {
        api_key: Some("test-key".into()),
        ..StreamOptions::default()
    })
}

fn hosted_scope() -> Arc<SessionScope> {
    SessionScope::new(
        "gemini-cache-test".into(),
        std::env::temp_dir(),
        BTreeMap::new(),
        BTreeSet::new(),
    )
}

/// What each request carried: its method and path, the entry it named, and whether it sent the
/// static prefix itself.
fn shapes(seen: &[Seen]) -> Vec<(String, String, Option<String>, bool)> {
    seen.iter()
        .map(|seen| {
            (
                seen.method.clone(),
                seen.path.clone(),
                seen.body["cachedContent"].as_str().map(str::to_string),
                seen.body.get("systemInstruction").is_some() || seen.body.get("tools").is_some(),
            )
        })
        .collect()
}

fn generate(cached: Option<&str>, with_prefix: bool) -> (String, String, Option<String>, bool) {
    (
        "POST".into(),
        GENERATE_PATH.into(),
        cached.map(str::to_string),
        with_prefix,
    )
}

fn create() -> (String, String, Option<String>, bool) {
    ("POST".into(), "/v1beta/cachedContents".into(), None, true)
}

async fn turn(model: &Model) -> crate::types::AssistantMessage {
    stream_google(model, &context(), Some(&options()))
        .result()
        .await
}

/// The first turn creates the entry with the static prefix; the second names the same entry
/// and sends neither `systemInstruction` nor `tools`.
#[tokio::test]
async fn a_second_turn_reuses_the_entry_without_the_prefix() {
    let (addr, seen, _arrivals) = serve(api(created(), 200)).await;
    let model = model(addr);
    let _scope = session_scope::enter(Some(hosted_scope()));
    assert_eq!(turn(&model).await.stop_reason, StopReason::Stop);
    assert_eq!(turn(&model).await.stop_reason, StopReason::Stop);

    let seen = seen.lock().unwrap().clone();
    assert_eq!(
        shapes(&seen),
        vec![
            create(),
            generate(Some(CACHE_NAME), false),
            generate(Some(CACHE_NAME), false),
        ]
    );
    let create_body = &seen[0].body;
    assert_eq!(
        (
            &create_body["model"],
            &create_body["ttl"],
            &create_body["systemInstruction"]
        ),
        (
            &json!("models/gemini-2.5-flash"),
            &json!("300s"),
            &json!({ "parts": [{ "text": "You are terse. ".repeat(800) }] })
        )
    );
}

/// A create the API refuses sends the turn uncached, and the next turn does not try again.
#[tokio::test]
async fn a_failed_create_falls_back_to_an_uncached_request() {
    let (addr, seen, _arrivals) = serve(api((500, "{}".into()), 200)).await;
    let model = model(addr);
    let _scope = session_scope::enter(Some(hosted_scope()));
    assert_eq!(turn(&model).await.stop_reason, StopReason::Stop);
    assert_eq!(turn(&model).await.stop_reason, StopReason::Stop);

    assert_eq!(
        shapes(&seen.lock().unwrap()),
        vec![create(), generate(None, true), generate(None, true)]
    );
}

/// A request naming an entry that the API refuses with a 404 is sent once more uncached and
/// the turn succeeds; the refused entry is deleted.
#[tokio::test]
async fn a_refused_entry_retries_the_request_uncached_once() {
    let (addr, seen, mut arrivals) = serve(api(created(), 404)).await;
    let model = model(addr);
    let _scope = session_scope::enter(Some(hosted_scope()));
    let message = turn(&model).await;
    assert_eq!(
        (message.stop_reason, message.error_message),
        (StopReason::Stop, None)
    );
    wait_for_delete(&mut arrivals).await;

    let generates: Vec<_> = shapes(&seen.lock().unwrap())
        .into_iter()
        .filter(|shape| shape.0 == "POST")
        .collect();
    assert_eq!(
        generates,
        vec![
            create(),
            generate(Some(CACHE_NAME), false),
            generate(None, true)
        ]
    );
}

/// The end of the session's lifetime deletes its entry.
#[tokio::test]
async fn the_session_end_deletes_the_entry() {
    let (addr, _seen, mut arrivals) = serve(api(created(), 200)).await;
    let model = model(addr);
    let scope = hosted_scope();
    let _scope = session_scope::enter(Some(Arc::clone(&scope)));
    assert_eq!(turn(&model).await.stop_reason, StopReason::Stop);

    scope.end();
    wait_for_delete(&mut arrivals).await;
}

/// A request on a thread with no session scope caches under the lifetime its embedding set (the
/// RPC mode's session); that lifetime's end deletes the entry, and the exit's wait returns only
/// once the stand-in has answered the delete.
#[tokio::test]
async fn an_unhosted_lifetime_caches_and_the_exit_waits_for_its_delete() {
    let (addr, seen, _arrivals) = serve(api(created(), 200)).await;
    let model = model(addr);
    let lifetime = hosted_scope();
    super::set_unhosted_lifetime(Arc::clone(&lifetime));
    assert_eq!(turn(&model).await.stop_reason, StopReason::Stop);

    lifetime.end();
    tokio::task::spawn_blocking(super::wait_for_pending_deletes)
        .await
        .unwrap();
    assert_eq!(
        shapes(&seen.lock().unwrap()),
        vec![
            create(),
            generate(Some(CACHE_NAME), false),
            (
                "DELETE".into(),
                format!("/v1beta/{CACHE_NAME}"),
                None,
                false
            ),
        ]
    );
}

/// Wait until the stand-in receives `DELETE /v1beta/{CACHE_NAME}`.
async fn wait_for_delete(arrivals: &mut mpsc::UnboundedReceiver<Seen>) {
    let expected = format!("/v1beta/{CACHE_NAME}");
    tokio::time::timeout(Duration::from_secs(20), async {
        while let Some(seen) = arrivals.recv().await {
            if seen.method == "DELETE" && seen.path == expected {
                return;
            }
        }
        panic!("the stand-in stopped before the delete");
    })
    .await
    .expect("the entry was not deleted");
}
