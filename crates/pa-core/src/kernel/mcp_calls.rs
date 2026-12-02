//! The `mcp.called` host request: the kernel's MCP client reports each tool
//! call by the form that made it, a server's namespace function
//! (`server/tool`) or `mcp-call`, and each update of a subscribed resource
//! it queued for the model, so the session can count them (adoption
//! telemetry: never the server, the tool, the resource or its arguments). The
//! client sends it without awaiting the reply.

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
}

impl McpCallForm {
    /// The form as `mcp.called` carries it.
    pub(crate) fn wire_name(self) -> &'static str {
        match self {
            McpCallForm::Namespace => "namespace",
            McpCallForm::McpCall => "mcp-call",
            McpCallForm::ResourceUpdate => "resource-update",
        }
    }
}

/// Hears each reported call.
pub(crate) type McpCallObserver = Arc<dyn Fn(McpCallForm) + Send + Sync>;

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
                ]
                .into_iter()
                .find(|form| Some(form.wire_name()) == via)
                .ok_or_else(|| anyhow::anyhow!("mcp.called: unknown form {via:?}"))?;
                if let Some(observer) = observer {
                    observer(form);
                }
                Ok(json!({}))
            })
        }),
    );
}
