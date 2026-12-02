//! The `mcp.called` host request: the kernel's MCP client reports each tool
//! call by the form that made it, a server's namespace function
//! (`server/tool`) or `mcp-call`, so the session can count them (adoption
//! telemetry: never the server, the tool or its arguments), and whether the
//! server's result transforms reshaped its result; and each update of a
//! subscribed resource it queued for the model (never the resource), and
//! each time the session joined a stdio server another session already runs
//! (never the server). The client sends it once the call ends, without
//! awaiting the reply.

use std::sync::Arc;

use serde_json::{json, Value};

use crate::kernel::shared::{host_handler, HostRequestHandlers};

/// The request's type (registered by its literal, which the host-request
/// guards read).
pub(crate) const MCP_CALLED_REQUEST: &str = "mcp.called";

/// The form a tool call was made through.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum McpCallForm {
    /// A server's namespace function, `(server/tool #:option ...)`.
    Namespace,
    /// `(mcp-call server tool arguments)`.
    McpCall,
    /// Not a call: a subscribed resource's update queued for the model
    /// (`mcp-list #:kind "resources" #:subscribe #t`).
    ResourceUpdate,
    /// Not a call: the session joined a stdio server another session in the
    /// process already runs, instead of starting its own.
    SharedJoin,
}

impl McpCallForm {
    /// The form as `mcp.called` carries it.
    pub(crate) fn wire_name(self) -> &'static str {
        match self {
            McpCallForm::Namespace => "namespace",
            McpCallForm::McpCall => "mcp-call",
            McpCallForm::ResourceUpdate => "resource-update",
            McpCallForm::SharedJoin => "shared-join",
        }
    }
}

/// What a tool call returned: its result reshaped by the server's
/// `resultTransforms`, or as the server's reply has it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum McpResultForm {
    /// The server's transforms ran on the result.
    Transformed,
    /// No transform ran: the server lists none, the call asked for the raw
    /// result, or the call failed.
    AsReturned,
}

/// Hears each reported call.
pub(crate) type McpCallObserver = Arc<dyn Fn(McpCallForm, McpResultForm) + Send + Sync>;

/// Register `mcp.called` (a session without telemetry counts nothing).
pub(crate) fn register_mcp_called_handler(
    handlers: &mut HostRequestHandlers,
    observer: Option<McpCallObserver>,
) {
    handlers.register(
        "mcp.called",
        host_handler(move |payload| {
            let observer = observer.clone();
            Box::pin(async move {
                let via = payload.data.get("via").and_then(Value::as_str);
                let form = [
                    McpCallForm::Namespace,
                    McpCallForm::McpCall,
                    McpCallForm::ResourceUpdate,
                    McpCallForm::SharedJoin,
                ]
                .into_iter()
                .find(|form| Some(form.wire_name()) == via)
                .ok_or_else(|| anyhow::anyhow!("mcp.called: unknown form {via:?}"))?;
                let result = match payload.data.get("transformed").and_then(Value::as_bool) {
                    Some(true) => McpResultForm::Transformed,
                    Some(false) | None => McpResultForm::AsReturned,
                };
                if let Some(observer) = observer {
                    observer(form, result);
                }
                Ok(json!({}))
            })
        }),
    );
}
