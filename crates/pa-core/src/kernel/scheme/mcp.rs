//! MCP for a session's Scheme kernel: a generic MCP client in this process,
//! reached from a cell through the `mcp-*` functions.
//!
//! The session's [`Registry`] opens each configured server on first use and
//! keeps it open: a stdio server is a child process speaking newline-delimited
//! JSON-RPC, an HTTP server is reached over streamable HTTP. What a server is
//! and which credentials it gets is the host's answer to the `mcp.config`,
//! `mcp.refresh` and `mcp.begin_login` requests, the same handlers the Python
//! kernel's `mcp` module asked.
//!
//! - `(mcp-list [server] kind: ...)`: what a server or the host offers.
//!   `kind: "tools"` (the default) is the server's tools, each an alist of
//!   `'name`, `'description`, `'inputSchema`; complete or an error, never
//!   partial. `tool: name` is one such alist; `search: query` (in `server`,
//!   or the connected ones without it) returns `'tools` (each
//!   `'connectionId`, `'name`, `'description`), `'searched`, `'unavailable`,
//!   `'truncated`. `"resources"` (`uri:`, `subscribe:`, `remove:`),
//!   `"templates"` and `"prompts"`
//!   (`name:`, `arguments:`) are the server's replies; `"connections"` and
//!   `"catalog"` (`search:`, `connection-status:`, `limit:`, `cursor:`)
//!   the host's inventory, with secret-looking keys dropped, and
//!   `"connections"` with servers named (`timeout-ms:`) per server
//!   `'server`, `'tools` (each `'name`, `'description`) or `'error`.
//! - `(mcp-call server tool [arguments])`: the tool's structured content
//!   when it has any, else its text, else its content blocks, reshaped by
//!   the server's `resultTransforms` unless `raw: #t` asks for it as
//!   returned. A result the server flags as an error raises, and so does a
//!   transform that fails.
//! - `(mcp-reload [server])`: close one server's connection, or all of them;
//!   the next call opens it again. With `login: #t` (a server named), the
//!   user's interactive login instead: `'server`, `'status` (`"logged_in"`,
//!   `"unavailable"`, `"failed"`), `'message`.
//!
//! A server's own notifications are heard too ([`updates`]): an update to a
//! resource the model subscribed to (`mcp-list kind: "resources" uri:
//! subscribe: #t`) and a changed resource list become `[mcp]` lines the
//! next cell prints, and a changed tool list is listed again, so the
//! server's namespace follows it.
//!
//! Keys of a reply are the server's own (`'inputSchema`, not
//! `'input-schema`), a JSON null is void, and whole numbers are exact
//! integers. Every failure raises an error that starts with the function's
//! name.
//!
//! A call blocks its cell. It ends when the server answers, when the server's
//! call timeout passes, or when the cell is aborted or times out; the
//! connection stays open for the next call either way. A session's calls to
//! one server run one at a time. Sessions in one process share a stdio
//! server they resolve to the same configuration, environment and working
//! directory ([`pool`]); `"shared": false` in its entry gives each session
//! its own. `kill` on the session's kernel closes its servers and reaps the
//! stdio ones, a shared one once no other session holds it.

use std::sync::{Arc, PoisonError};

use anyhow::anyhow;
use serde_json::{json, Value};

use super::engine::{Arity, KernelEngine, Reply};
use super::native::CellSignal;
use super::sources::{self, Source};
use crate::kernel::call_refusals::CallRefusal;

mod catalog;
mod connection;
mod credentials;
mod http;
mod namespaces;
mod pool;
mod registry;
mod stdio;
#[cfg(test)]
mod tests;
mod transforms;
mod updates;

pub(crate) use namespaces::prompt_docs;
pub(super) use namespaces::Namespaces;
pub(super) use registry::Registry;

/// The Scheme side of the client, defined in every session engine after its
/// `%mcp-call` primitive is registered and the host API is loaded.
pub(super) const API: &Source = sources::named("mcp/api");

/// The MCP revision this client asks for; a server may answer with an older
/// one, which is then used.
const PROTOCOL_VERSION: &str = "2025-06-18";

/// Hears each notification a server sends this client (a message with a
/// method and no id), from the task that read it: it must not block.
type OnNotice = Arc<dyn Fn(&Value) + Send + Sync>;

/// What went wrong, for the fixed summaries a search across connections
/// reports instead of a server's own words.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum FailureKind {
    /// The connection has no usable credentials: the user must connect it.
    CredentialsUnavailable,
    /// The server did not complete its startup handshake.
    Startup,
    /// The server or tool is not declared.
    NotDeclared,
    /// Settings or policy exclude the server or tool.
    Excluded,
    /// The server did not answer in time.
    TimedOut,
    /// The tool ran and reported an error.
    Tool,
    /// The server broke the protocol, answered with an error, or went away.
    Protocol,
    /// The call's own arguments or the server's configuration are malformed.
    Invalid,
    /// The call names an argument the tool's schema does not declare.
    UndeclaredArgument,
    /// A host request failed.
    Host,
    /// The session's connections were shut down while the call ran.
    Stopped,
    /// One of the server's result transforms failed on a tool's result.
    Transform,
}

impl FailureKind {
    /// The name a per-server status or search summary leads with.
    fn name(self) -> &'static str {
        match self {
            FailureKind::CredentialsUnavailable => "CredentialsUnavailable",
            FailureKind::Startup => "StartupError",
            FailureKind::NotDeclared => "NotDeclared",
            FailureKind::Excluded => "Excluded",
            FailureKind::TimedOut => "Timeout",
            FailureKind::Tool => "ToolError",
            FailureKind::Protocol => "ProtocolError",
            FailureKind::Invalid | FailureKind::UndeclaredArgument => "InvalidRequest",
            FailureKind::Host => "HostError",
            FailureKind::Stopped => "Stopped",
            FailureKind::Transform => "TransformError",
        }
    }
}

/// A failed MCP operation: what kind, and the reason shown to the cell.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Failure {
    kind: FailureKind,
    message: String,
}

impl Failure {
    fn new(kind: FailureKind, message: impl Into<String>) -> Self {
        Failure {
            kind,
            message: message.into(),
        }
    }
}

/// What a JSON-RPC reply settles its request with: the result, or the
/// server's error.
fn reply_outcome(mut reply: Value) -> Result<Value, Failure> {
    match reply.get("error").filter(|error| !error.is_null()) {
        Some(error) => Err(Failure::new(
            FailureKind::Protocol,
            format!(
                "the MCP server answered with error {}: {}",
                error.get("code").unwrap_or(&Value::Null),
                error
                    .get("message")
                    .and_then(Value::as_str)
                    .unwrap_or("no message"),
            ),
        )),
        None => Ok(reply.get_mut("result").map_or_default(Value::take)),
    }
}

/// The frame that answers a request the server sent to this client: a ping
/// is answered, anything else is refused as unsupported (this client offers
/// no sampling, roots, or elicitation). `None` for a message that is not a
/// request.
fn server_request_answer(message: &Value) -> Option<Value> {
    let method = message.get("method")?.as_str()?;
    let id = message.get("id").filter(|id| !id.is_null())?;
    Some(if method == "ping" {
        json!({"jsonrpc": "2.0", "id": id, "result": {}})
    } else {
        json!({
            "jsonrpc": "2.0",
            "id": id,
            "error": {"code": -32601, "message": format!("{method} is not supported by this client")},
        })
    })
}

/// The most characters of one MCP text result a cell's card keeps.
const MCP_TEXT_SHOWN_CHARS: usize = 16_000;

/// The card record of a `call_tool` (its `payload` as sent) that answered with `text`:
/// `{server, tool, text}`, the text cut to [`MCP_TEXT_SHOWN_CHARS`] (`truncated` set when it
/// was). `None` for text that is JSON (an object or array the server sent as text renders as it
/// does today, not as Markdown) and for empty text.
fn markdown_record(payload: &str, text: &str) -> Option<Value> {
    let trimmed = text.trim();
    if trimmed.is_empty()
        || ((trimmed.starts_with('{') || trimmed.starts_with('['))
            && serde_json::from_str::<Value>(trimmed).is_ok())
    {
        return None;
    }
    let payload: Value = serde_json::from_str(payload).ok()?;
    let (shown, truncated) = match text.char_indices().nth(MCP_TEXT_SHOWN_CHARS) {
        Some((end, _)) => (&text[..end], true),
        None => (text, false),
    };
    let mut record = json!({
        "server": payload.get("server")?.as_str()?,
        "tool": payload.get("tool")?.as_str()?,
        "text": shown,
    });
    if truncated {
        record["truncated"] = json!(true);
    }
    Some(record)
}

/// Define the `mcp-*` functions in a session's engine. Their calls reach
/// `registry` and watch `cell` to end with the cell that made them. Must be
/// called from within a tokio runtime: calls are awaited on it.
///
/// # Errors
///
/// The Scheme definitions failed to load.
pub(super) fn register(
    engine: &mut dyn KernelEngine,
    registry: Arc<Registry>,
    cell: CellSignal,
    refusals: super::contracts::Refusals,
    admission: &crate::kernel::call_policy::Admission,
) -> anyhow::Result<()> {
    let runtime = tokio::runtime::Handle::current();
    let admission = admission.clone();
    let namespaces = registry.namespaces();
    registry.define_kept_namespaces();
    engine.define_primitive(
        "%mcp-call",
        Arity::Exactly(2),
        Arc::new(move |arguments| {
            let operation = arguments.text(0)?;
            let payload = arguments.text(1)?;
            let signal = cell.lock().unwrap_or_else(PoisonError::into_inner).clone();
            let admitted = admission.admit(crate::kernel::call_policy::CallKind::Native {
                family: crate::kernel::call_policy::NativeFamily::Mcp,
                name: operation,
            });
            let outcome = match (admitted, serde_json::from_str::<Value>(payload)) {
                (Err(refused), _) => Err(format!("{refused:#}")),
                (Ok(()), Err(error)) => Err(format!("the arguments are not plain data: {error}")),
                // The engine cannot interrupt this thread: the call itself
                // ends when its cell is stopped.
                (Ok(()), Ok(payload)) => runtime.block_on(async {
                    tokio::select! {
                        biased;
                        () = signal.cancelled() => {
                            Err("the call was abandoned: its cell was stopped".to_string())
                        }
                        outcome = registry.dispatch(operation, &payload) => {
                            outcome.map_err(|failure| {
                                if failure.kind == FailureKind::UndeclaredArgument {
                                    refusals.count(CallRefusal::ToolArgument);
                                }
                                failure.message
                            })
                        }
                    }
                }),
            };
            // A tool's plain-text answer also rides the cell's card, which renders it as
            // Markdown; the model reads the value below either way.
            if let (true, Ok(Value::String(text))) = (operation == "call_tool", &outcome) {
                if let Some(record) = markdown_record(payload, text) {
                    if let Some(kernel) = super::cell::current() {
                        kernel.record(super::cell::CellRecord::McpText(record));
                    }
                }
            }
            Ok(Reply::Text(
                match outcome {
                    Ok(value) => json!({ "value": value }),
                    Err(reason) => json!({ "error": reason }),
                }
                .to_string(),
            ))
        }),
    );
    // Scheme's own `error` prints its message as written data, escaping the
    // line breaks of a server's stderr tail; this raises it as it is.
    super::native::define_raise(engine, "%mcp-raise");
    engine
        .load(API.text)
        .map_err(|error| anyhow!("the Scheme MCP API failed to load: {error}"))?;
    namespaces.apply(engine);
    Ok(())
}
