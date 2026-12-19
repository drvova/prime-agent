//! Records the request bodies pa-ai sends for the port's compat fixtures
//! (odin-port/tests/fixtures/parity/compat.json): Responses effort "none" and hashed
//! message ids, Chat DeepSeek/Z.ai thinking formats and replay, and tool-call id
//! normalization of foreign ids, cross-provider replay (foreign thinking as text, hashed
//! foreign Responses item ids, item ids omitted for another model), the OpenRouter/Qwen
//! thinking formats and xAI's missing reasoning effort, and the replay of interrupted turns
//! (errored and aborted turns dropped, unanswered calls given an error result, orphan results
//! and unnamed calls dropped) for each protocol, and thinking levels (clamping and per-model
//! thinkingLevelMap values; Gemini levels, budgets and thinking off), for Rust's own catalog
//! entries (`catalog: true`, checked against the port's catalog) and for given maps.
//! Usage: compat-harness <out.json>
//! Built as the main.rs of a binary crate depending on pa-ai and pa-types (path deps on
//! this repository's crates), serde_json (preserve_order) and tokio (full).

use std::net::SocketAddr;
use std::sync::{Arc, Mutex};

use pa_ai::types::{SimpleStreamOptions, StreamOptions};
use pa_types::ai::{Context, Model};
use serde_json::{json, Value};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

#[derive(Debug, Clone)]
struct Captured {
    method: String,
    target: String,
    headers: Vec<(String, String)>,
    body: Vec<u8>,
}

type Log = Arc<Mutex<Vec<Captured>>>;

fn find(hay: &[u8], needle: &[u8]) -> Option<usize> {
    hay.windows(needle.len()).position(|w| w == needle)
}

async fn handle(mut socket: tokio::net::TcpStream, sse: Arc<Vec<u8>>, log: Log) {
    let mut buf = Vec::new();
    let mut chunk = [0u8; 16384];
    let head_end = loop {
        if let Some(pos) = find(&buf, b"\r\n\r\n") {
            break pos;
        }
        let n = socket.read(&mut chunk).await.unwrap_or(0);
        if n == 0 {
            return;
        }
        buf.extend_from_slice(&chunk[..n]);
    };
    let head = String::from_utf8_lossy(&buf[..head_end]).to_string();
    let mut lines = head.split("\r\n");
    let request_line = lines.next().unwrap_or_default().to_string();
    let mut parts = request_line.split(' ');
    let method = parts.next().unwrap_or_default().to_string();
    let target = parts.next().unwrap_or_default().to_string();
    let headers: Vec<(String, String)> = lines
        .filter_map(|l| l.split_once(':'))
        .map(|(k, v)| (k.trim().to_string(), v.trim().to_string()))
        .collect();
    let header = |name: &str| {
        headers
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case(name))
            .map(|(_, v)| v.clone())
    };
    let mut rest = buf[head_end + 4..].to_vec();
    let body = if let Some(len) = header("content-length").and_then(|v| v.parse::<usize>().ok()) {
        while rest.len() < len {
            let n = socket.read(&mut chunk).await.unwrap_or(0);
            if n == 0 {
                break;
            }
            rest.extend_from_slice(&chunk[..n]);
        }
        rest.truncate(len);
        rest
    } else if header("transfer-encoding").is_some_and(|v| v.eq_ignore_ascii_case("chunked")) {
        // Read until the terminating zero-size chunk, then de-chunk.
        while find(&rest, b"0\r\n\r\n").is_none() {
            let n = socket.read(&mut chunk).await.unwrap_or(0);
            if n == 0 {
                break;
            }
            rest.extend_from_slice(&chunk[..n]);
        }
        let mut out = Vec::new();
        let mut i = 0;
        while let Some(p) = find(&rest[i..], b"\r\n") {
            let size =
                usize::from_str_radix(String::from_utf8_lossy(&rest[i..i + p]).trim(), 16)
                    .unwrap_or(0);
            i += p + 2;
            if size == 0 {
                break;
            }
            out.extend_from_slice(&rest[i..i + size]);
            i += size + 2;
        }
        out
    } else {
        Vec::new()
    };
    log.lock().unwrap().push(Captured {
        method,
        target,
        headers,
        body,
    });
    let mut response = format!(
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        sse.len()
    )
    .into_bytes();
    response.extend_from_slice(&sse);
    let _ = socket.write_all(&response).await;
    let _ = socket.shutdown().await;
}

async fn serve(sse: Vec<u8>) -> (SocketAddr, Log) {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let log: Log = Arc::new(Mutex::new(Vec::new()));
    let sse = Arc::new(sse);
    let log2 = log.clone();
    tokio::spawn(async move {
        loop {
            let Ok((socket, _)) = listener.accept().await else {
                return;
            };
            tokio::spawn(handle(socket, sse.clone(), log2.clone()));
        }
    });
    (addr, log)
}


const DONE_CHAT: &str = "data: {\"id\":\"c\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n";
const DONE_RESPONSES: &str = "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"completed\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n";
const DONE_GEMINI: &str = "data: {\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"text\":\"ok\"}]},\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"promptTokenCount\":1,\"candidatesTokenCount\":1}}\n\n";
const DONE_ANTHROPIC: &str = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"model\":\"m\",\"usage\":{\"input_tokens\":1,\"output_tokens\":0}}}\n\nevent: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\nevent: message_stop\ndata: {\"type\":\"message_stop\"}\n\n";

fn usage() -> Value {
    json!({"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"totalTokens":0,
           "cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}})
}

fn assistant(api: &str, provider: &str, model: &str, content: Value, stop: &str) -> Value {
    json!({"role": "assistant", "content": content, "api": api, "provider": provider, "model": model,
           "usage": usage(), "stopReason": stop, "timestamp": 2})
}

fn result_text(id: &str, name: &str, text: &str) -> Value {
    json!({"role": "toolResult", "toolCallId": id, "toolName": name,
           "content": [{"type": "text", "text": text}], "isError": true, "timestamp": 3})
}

/// A session interrupted in every way the live loop records (transform_messages): a turn
/// cancelled while streaming (partial text and a call), a call left unanswered by a cancel,
/// a provider error mid-turn, an unnamed call with its error result, and an unanswered call
/// just before the next prompt. All from the target's own provider, protocol and model.
fn interrupted(api: &str, provider: &str, id: fn(&str) -> String) -> Value {
    json!([
        user("add 2 and 3"),
        assistant(api, provider, "m", json!([
            {"type": "text", "text": "partial"},
            {"type": "toolCall", "id": id("a"), "name": "add", "arguments": {"a": 2}}]), "aborted"),
        user("try again"),
        assistant(api, provider, "m", json!([
            {"type": "text", "text": "calling"},
            {"type": "toolCall", "id": id("1"), "name": "add", "arguments": {"a": 2, "b": 3}},
            {"type": "toolCall", "id": id("2"), "name": "add", "arguments": {"a": 4, "b": 5}}]), "toolUse"),
        result(&id("1")),
        user("go on"),
        assistant(api, provider, "m", json!([{"type": "text", "text": "half an answer"}]), "error"),
        user("once more"),
        assistant(api, provider, "m", json!([
            {"type": "toolCall", "id": id("3"), "name": "", "arguments": {}}]), "toolUse"),
        result_text(&id("3"), "", "Tool  not found"),
        assistant(api, provider, "m", json!([
            {"type": "toolCall", "id": id("4"), "name": "add", "arguments": {"a": 1}}]), "toolUse"),
        user("thanks")])
}

fn plain_id(n: &str) -> String { format!("call_{n}") }
fn item_id(n: &str) -> String { format!("call_{n}|fc_{n}") }

fn user(text: &str) -> Value { json!({"role": "user", "content": text, "timestamp": 1}) }

fn result(id: &str) -> Value {
    json!({"role": "toolResult", "toolCallId": id, "toolName": "add",
           "content": [{"type": "text", "text": "5"}], "isError": false, "timestamp": 3})
}

struct Case {
    name: &'static str,
    api: &'static str,
    provider: &'static str,
    base_path: &'static str,
    reasoning: bool,
    effort: Option<&'static str>,
    messages: Value,
    sse: &'static str,
}

/// A Chat thinking format the model's compat declares, for the cases that set one.
fn thinking_format(name: &str) -> Option<&'static str> {
    match name {
        "qwen-high" | "qwen-off" => Some("qwen"),
        "qwen-template-high" => Some("qwen-chat-template"),
        _ => None,
    }
}

/// Thinking cases: a model of Rust's catalog (its id under the case's provider) or model `id`
/// with an optional thinkingLevelMap.
struct Thinking {
    case: Case,
    id: &'static str,
    catalog: bool,
    levels: Option<Value>,
}

async fn capture(case: &Case) -> Value {
    capture_model(case, "m", false, None).await
}

async fn capture_model(case: &Case, id: &str, catalog: bool, levels: Option<Value>) -> Value {
    let (addr, log) = serve(case.sse.as_bytes().to_vec()).await;
    let base = format!("http://{addr}{}", case.base_path);
    let mut model_json = json!({
        "id": id, "name": id, "api": case.api, "provider": case.provider,
        "baseUrl": base, "reasoning": case.reasoning, "input": ["text"],
        "cost": {"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0},
        "contextWindow": 128000, "maxTokens": 8192
    });
    let format = thinking_format(case.name);
    if let Some(format) = format {
        model_json["compat"] = json!({"thinkingFormat": format});
    }
    if let Some(levels) = &levels {
        model_json["thinkingLevelMap"] = levels.clone();
    }
    let model: Model = if catalog {
        let mut model = pa_ai::models_generated::get_model(case.provider, id).expect("a catalog model").clone();
        model.base_url = base;
        model
    } else {
        serde_json::from_value(model_json).unwrap()
    };
    // The model's thinkingLevelMap as the port's catalog writes it: false for null.
    let levels = model.thinking_level_map.as_ref().map(|map| {
        map.iter()
            .map(|(level, value)| (level.wire_name().to_string(), value.as_ref().map_or(json!(false), |v| json!(v))))
            .collect::<serde_json::Map<String, Value>>()
    });
    let context: Context = serde_json::from_value(json!({"systemPrompt": "be exact", "messages": case.messages})).unwrap();
    let mut options = SimpleStreamOptions::from_base(StreamOptions {
        api_key: Some("test-key".into()), max_tokens: Some(1000), timeout_ms: Some(10_000), ..Default::default()
    });
    if let Some(effort) = case.effort {
        options.reasoning = Some(serde_json::from_value(json!(effort)).unwrap());
    }
    let _ = pa_ai::stream_simple(&model, &context, Some(options)).unwrap().collect().await;
    let caps = log.lock().unwrap().clone();
    let body: Value = serde_json::from_slice(&caps.last().expect("a request").body).unwrap();
    json!({"name": case.name, "api": case.api, "provider": case.provider, "reasoning": model.reasoning,
           "effort": case.effort, "thinkingFormat": format, "model": id, "catalog": catalog,
           "thinkingLevelMap": levels, "messages": case.messages, "body": body})
}

#[tokio::main]
async fn main() {
    let out = std::env::args().nth(1).expect("usage: compat-harness <out.json>");
    let long_id = "msg_".to_string() + &"0123456789abcdef".repeat(5);
    let chat_turn = |provider: &'static str| json!([
        user("add 2 and 3"),
        assistant("openai-completions", provider, "m", json!([
            {"type": "thinking", "thinking": "add them", "thinkingSignature": "reasoning_content"},
            {"type": "text", "text": "calling"},
            {"type": "toolCall", "id": "call_1", "name": "add", "arguments": {"a": 2, "b": 3}}]), "toolUse"),
        result("call_1"),
        assistant("openai-completions", provider, "m", json!([{"type": "text", "text": "5"}]), "stop"),
        user("thanks")]);
    let cases = vec![
        Case { name: "responses-off", api: "openai-responses", provider: "openai", base_path: "/v1",
               reasoning: true, effort: None, sse: DONE_RESPONSES,
               messages: json!([
                   user("add 2 and 3"),
                   assistant("openai-responses", "openai", "m", json!([
                       {"type": "text", "text": "calling", "textSignature": json!({"v": 1, "id": long_id, "phase": "commentary"}).to_string()},
                       {"type": "toolCall", "id": "call_1|fc_1", "name": "add", "arguments": {"a": 2, "b": 3}}]), "toolUse"),
                   result("call_1|fc_1"),
                   assistant("openai-responses", "openai", "m", json!([
                       {"type": "text", "text": "5", "textSignature": "msg_short"},
                       {"type": "text", "text": "more", "textSignature": long_id}]), "stop"),
                   user("thanks")]) },
        Case { name: "responses-effort", api: "openai-responses", provider: "openai", base_path: "/v1",
               reasoning: true, effort: Some("high"), sse: DONE_RESPONSES, messages: json!([user("hi")]) },
        Case { name: "responses-non-reasoning", api: "openai-responses", provider: "openai", base_path: "/v1",
               reasoning: false, effort: None, sse: DONE_RESPONSES, messages: json!([user("hi")]) },
        Case { name: "deepseek-off", api: "openai-completions", provider: "deepseek", base_path: "",
               reasoning: true, effort: None, sse: DONE_CHAT, messages: chat_turn("deepseek") },
        Case { name: "deepseek-high", api: "openai-completions", provider: "deepseek", base_path: "",
               reasoning: true, effort: Some("high"), sse: DONE_CHAT, messages: chat_turn("deepseek") },
        Case { name: "zai-off", api: "openai-completions", provider: "zai", base_path: "/v4",
               reasoning: true, effort: None, sse: DONE_CHAT, messages: chat_turn("zai") },
        Case { name: "zai-high", api: "openai-completions", provider: "zai", base_path: "/v4",
               reasoning: true, effort: Some("high"), sse: DONE_CHAT, messages: chat_turn("zai") },
        Case { name: "openrouter-replay", api: "openai-completions", provider: "openrouter", base_path: "/v1",
               reasoning: false, effort: None, sse: DONE_CHAT, messages: chat_turn("openrouter") },
        // Ids from another provider are normalized for the target's rules.
        Case { name: "chat-foreign-ids", api: "openai-completions", provider: "openai", base_path: "/v1",
               reasoning: false, effort: None, sse: DONE_CHAT,
               messages: json!([user("add"),
                   assistant("openai-responses", "azure-openai-responses", "other", json!([
                       {"type": "toolCall", "id": "call.ä 1|fc_item", "name": "add", "arguments": {"a": 2, "b": 3}},
                       {"type": "toolCall", "id": "a_very_long_identifier_that_keeps_going_past_forty_characters", "name": "add", "arguments": {}}]), "toolUse"),
                   result("call.ä 1|fc_item"), result("a_very_long_identifier_that_keeps_going_past_forty_characters"), user("thanks")]) },
        Case { name: "anthropic-foreign-ids", api: "anthropic-messages", provider: "anthropic", base_path: "",
               reasoning: false, effort: None, sse: DONE_ANTHROPIC,
               messages: json!([user("add"),
                   assistant("openai-responses", "openai", "other", json!([
                       {"type": "toolCall", "id": "call.ä 1|fc_item", "name": "add", "arguments": {"a": 2, "b": 3}}]), "toolUse"),
                   result("call.ä 1|fc_item"), user("thanks")]) },
        // Cross-provider replay (transform_messages): foreign thinking becomes text, redacted
        // thinking is dropped, foreign Responses item ids are hashed, another model of the
        // same provider replays its calls without fc_ item ids; the same model is untouched.
        Case { name: "responses-replay", api: "openai-responses", provider: "openai", base_path: "/v1",
               reasoning: false, effort: None, sse: DONE_RESPONSES,
               messages: json!([user("add"),
                   assistant("anthropic-messages", "anthropic", "claude", json!([
                       {"type": "thinking", "thinking": "plan it", "thinkingSignature": "sigA"},
                       {"type": "thinking", "thinking": "", "thinkingSignature": "opaque", "redacted": true},
                       {"type": "text", "text": "calling"},
                       {"type": "toolCall", "id": "toolu_01.x", "name": "add", "arguments": {"a": 1}}]), "toolUse"),
                   result("toolu_01.x"),
                   assistant("openai-responses", "azure-openai-responses", "m", json!([
                       {"type": "toolCall", "id": "call_2|item+2", "name": "add", "arguments": {"a": 2}}]), "toolUse"),
                   result("call_2|item+2"),
                   assistant("openai-responses", "openai", "other", json!([
                       {"type": "thinking", "thinking": "think other", "thinkingSignature": "{\"type\":\"reasoning\",\"id\":\"rs_3\",\"summary\":[]}"},
                       {"type": "text", "text": "three", "textSignature": "msg_3"},
                       {"type": "toolCall", "id": "call_3|fc_3", "name": "add", "arguments": {"a": 3}}]), "toolUse"),
                   result("call_3|fc_3"),
                   assistant("openai-responses", "openai", "m", json!([
                       {"type": "thinking", "thinking": "think same", "thinkingSignature": "{\"type\":\"reasoning\",\"id\":\"rs_4\",\"summary\":[]}"},
                       {"type": "toolCall", "id": "call_4|fc_4", "name": "add", "arguments": {"a": 4}}]), "toolUse"),
                   result("call_4|fc_4"), user("thanks")]) },
        Case { name: "anthropic-replay", api: "anthropic-messages", provider: "anthropic", base_path: "",
               reasoning: false, effort: None, sse: DONE_ANTHROPIC,
               messages: json!([user("add"),
                   assistant("openai-responses", "openai", "gpt", json!([
                       {"type": "thinking", "thinking": "gpt plan", "thinkingSignature": "{\"type\":\"reasoning\",\"id\":\"rs_1\"}"},
                       {"type": "thinking", "thinking": "", "thinkingSignature": "{}", "redacted": true},
                       {"type": "text", "text": "one"}]), "stop"),
                   user("again"),
                   assistant("anthropic-messages", "anthropic", "other", json!([
                       {"type": "thinking", "thinking": "other plan", "thinkingSignature": "sigO"},
                       {"type": "text", "text": "two"}]), "stop"),
                   user("more"),
                   assistant("anthropic-messages", "anthropic", "m", json!([
                       {"type": "thinking", "thinking": "same plan", "thinkingSignature": "sigS"},
                       {"type": "text", "text": "three"}]), "stop"),
                   user("thanks")]) },
        Case { name: "gemini-replay", api: "google-generative-ai", provider: "google", base_path: "/v1beta",
               reasoning: false, effort: None, sse: DONE_GEMINI,
               messages: json!([user("add"),
                   assistant("anthropic-messages", "anthropic", "claude", json!([
                       {"type": "thinking", "thinking": "claude plan", "thinkingSignature": "c2lnQQ=="},
                       {"type": "toolCall", "id": "toolu_1", "name": "add", "arguments": {"a": 1}, "thoughtSignature": "c2lnQg=="}]), "toolUse"),
                   result("toolu_1"),
                   assistant("google-generative-ai", "google", "m", json!([
                       {"type": "thinking", "thinking": "gemini plan", "thinkingSignature": "c2lnQw=="},
                       {"type": "toolCall", "id": "call_g", "name": "add", "arguments": {"a": 2}, "thoughtSignature": "c2lnRA=="}]), "toolUse"),
                   result("call_g"), user("thanks")]) },
        // Chat: another provider's thinking replays as text in the content; OpenRouter asks for
        // an effort through its reasoning object.
        Case { name: "openrouter-replay-high", api: "openai-completions", provider: "openrouter", base_path: "/v1",
               reasoning: true, effort: Some("high"), sse: DONE_CHAT,
               messages: json!([user("add"),
                   assistant("anthropic-messages", "anthropic", "claude", json!([
                       {"type": "thinking", "thinking": "claude plan", "thinkingSignature": "sigA"},
                       {"type": "text", "text": "calling"},
                       {"type": "toolCall", "id": "toolu_01.x", "name": "add", "arguments": {"a": 1}}]), "toolUse"),
                   result("toolu_01.x"),
                   assistant("openai-completions", "openrouter", "m", json!([
                       {"type": "thinking", "thinking": "own plan", "thinkingSignature": "reasoning"},
                       {"type": "text", "text": "done"}]), "stop"),
                   user("thanks")]) },
        Case { name: "openrouter-default", api: "openai-completions", provider: "openrouter", base_path: "/v1",
               reasoning: true, effort: None, sse: DONE_CHAT, messages: json!([user("hi")]) },
        Case { name: "qwen-high", api: "openai-completions", provider: "together", base_path: "/v1",
               reasoning: true, effort: Some("high"), sse: DONE_CHAT, messages: json!([user("hi")]) },
        Case { name: "qwen-off", api: "openai-completions", provider: "together", base_path: "/v1",
               reasoning: true, effort: None, sse: DONE_CHAT, messages: json!([user("hi")]) },
        Case { name: "qwen-template-high", api: "openai-completions", provider: "together", base_path: "/v1",
               reasoning: true, effort: Some("medium"), sse: DONE_CHAT, messages: json!([user("hi")]) },
        // xAI takes no reasoning effort (and is a non-standard endpoint).
        Case { name: "xai-high", api: "openai-completions", provider: "xai", base_path: "/v1",
               reasoning: true, effort: Some("high"), sse: DONE_CHAT, messages: json!([user("hi")]) },
        // Interrupted turns, as each protocol replays them.
        Case { name: "chat-interrupted", api: "openai-completions", provider: "openai", base_path: "/v1",
               reasoning: false, effort: None, sse: DONE_CHAT,
               messages: interrupted("openai-completions", "openai", plain_id) },
        Case { name: "responses-interrupted", api: "openai-responses", provider: "openai", base_path: "/v1",
               reasoning: false, effort: None, sse: DONE_RESPONSES,
               messages: interrupted("openai-responses", "openai", item_id) },
        Case { name: "anthropic-interrupted", api: "anthropic-messages", provider: "anthropic", base_path: "",
               reasoning: false, effort: None, sse: DONE_ANTHROPIC,
               messages: interrupted("anthropic-messages", "anthropic", plain_id) },
        Case { name: "gemini-interrupted", api: "google-generative-ai", provider: "google", base_path: "/v1beta",
               reasoning: false, effort: None, sse: DONE_GEMINI,
               messages: interrupted("google-generative-ai", "google", plain_id) },
    ];
    let think = |name: &'static str, api: &'static str, provider: &'static str, base_path: &'static str,
                 id: &'static str, catalog: bool, reasoning: bool, effort: Option<&'static str>,
                 levels: Option<Value>| {
        let sse = match api {
            "openai-responses" => DONE_RESPONSES,
            "anthropic-messages" => DONE_ANTHROPIC,
            "google-generative-ai" => DONE_GEMINI,
            _ => DONE_CHAT,
        };
        Thinking { case: Case { name, api, provider, base_path, reasoning, effort, sse, messages: json!([user("hi")]) },
                   id, catalog, levels }
    };
    let gemini_flash_map = json!({"off": null, "minimal": "minimal", "low": "low", "medium": "medium",
                                  "high": "high", "xhigh": null, "max": null});
    let thinking = vec![
        // Rust's catalog maps: clamped to a supported level, sent as the map's value.
        think("fable-xhigh", "anthropic-messages", "anthropic", "", "claude-fable-5", true, true, Some("xhigh"), None),
        think("fable-max", "anthropic-messages", "anthropic", "", "claude-fable-5", true, true, Some("max"), None),
        think("fable-minimal", "anthropic-messages", "anthropic", "", "claude-fable-5", true, true, Some("minimal"), None),
        think("deepseek-v4-low", "openai-completions", "deepseek", "", "deepseek-v4-flash", true, true, Some("low"), None),
        think("deepseek-v4-xhigh", "openai-completions", "deepseek", "", "deepseek-v4-flash", true, true, Some("xhigh"), None),
        think("deepseek-v4-max", "openai-completions", "deepseek", "", "deepseek-v4-flash", true, true, Some("max"), None),
        think("openrouter-fable-minimal", "openai-completions", "openrouter", "/v1", "~anthropic/claude-fable-latest", true, true, Some("minimal"), None),
        think("prime-gpt-5.5-max", "openai-completions", "prime-inference", "/v1", "openai/gpt-5.5", true, true, Some("max"), None),
        think("prime-kimi-low", "openai-completions", "prime-inference", "/v1", "moonshotai/kimi-k2.6", true, true, Some("low"), None),
        think("prime-deepseek-v4-pro-xhigh", "openai-completions", "prime-inference", "/v1", "deepseek/deepseek-v4-pro", true, true, Some("xhigh"), None),
        think("prime-glm-5.3-medium", "openai-completions", "prime-inference", "/v1", "z-ai/glm-5.3", true, true, Some("medium"), None),
        think("gemini-2.5-flash-minimal", "google-generative-ai", "google", "/v1beta", "gemini-2.5-flash", true, true, Some("minimal"), None),
        think("gemini-2.5-flash-xhigh", "google-generative-ai", "google", "/v1beta", "gemini-2.5-flash", true, true, Some("xhigh"), None),
        think("gemini-2.5-flash-off", "google-generative-ai", "google", "/v1beta", "gemini-2.5-flash", true, true, None, None),
        // Gemini levels by family, and a map's levels (Prime Inference's Gemini Flash shape).
        think("gemini-3-pro-medium", "google-generative-ai", "google", "/v1beta", "gemini-3.1-pro-preview", false, true, Some("medium"), None),
        think("gemini-3-pro-off", "google-generative-ai", "google", "/v1beta", "gemini-3.1-pro-preview", false, true, None, None),
        think("gemma-4-off", "google-generative-ai", "google", "/v1beta", "gemma-4-31b-it", false, true, None, None),
        think("gemma-4-low", "google-generative-ai", "google", "/v1beta", "gemma-4-31b-it", false, true, Some("low"), None),
        think("gemini-map-minimal", "google-generative-ai", "google", "/v1beta", "gemini-3-flash-preview", false, true, Some("minimal"), Some(gemini_flash_map.clone())),
        think("gemini-map-off", "google-generative-ai", "google", "/v1beta", "gemini-3-flash-preview", false, true, None, Some(gemini_flash_map.clone())),
        think("gemini-map-max", "google-generative-ai", "google", "/v1beta", "gemini-3-flash-preview", false, true, Some("max"), Some(gemini_flash_map)),
        // Responses: the off value, an off that cannot be sent, an unmapped xhigh.
        think("responses-map-off", "openai-responses", "openai", "/v1", "m", false, true, None, Some(json!({"off": "minimal"}))),
        think("responses-off-null", "openai-responses", "openai", "/v1", "m", false, true, None, Some(json!({"off": null}))),
        think("responses-xhigh-unmapped", "openai-responses", "openai", "/v1", "m", false, true, Some("xhigh"), None),
        think("responses-xhigh-mapped", "openai-responses", "openai", "/v1", "m", false, true, Some("xhigh"), Some(json!({"xhigh": "xhigh"}))),
    ];
    let mut out_cases = Vec::new();
    for case in &cases {
        out_cases.push(capture(case).await);
        eprintln!("{} ok", case.name);
    }
    for t in thinking {
        out_cases.push(capture_model(&t.case, t.id, t.catalog, t.levels).await);
        eprintln!("{} ok", t.case.name);
    }
    std::fs::write(out, serde_json::to_string_pretty(&Value::Array(out_cases)).unwrap() + "\n").unwrap();
}
