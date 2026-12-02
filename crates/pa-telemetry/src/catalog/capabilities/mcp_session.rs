//! One event shared by two capabilities: `mcp` owns its `kernel_mcp_login_*` counts, `session`
//! (past-session recall) its `session_search_*` counts.

use super::super::{count, required, uuid, EventRule};

/// Kernel `mcp.login` and past-session recall (`rlm.session.search`, `rlm.session.messages(
/// session=...)`) adoption for one session (v2), emitted at session end beside `agent session
/// ended` (which sits at the backend's 128-key cap) only when the session used them: logins by
/// outcome (logged in, failed, no interactive login in the run), searches, the hits they
/// returned, saved-transcript reads, and failed recall calls. Counts only: never a server, a
/// query, a session, or a snippet.
pub(in crate::catalog) const AGENT_KERNEL_LOGIN_AND_RECALL: EventRule = EventRule {
    name: "agent kernel login and recall",
    since: 2,
    properties: &[
        ("session_id", required(uuid())),
        ("kernel_mcp_login_count", required(count())),
        ("kernel_mcp_login_failed_count", required(count())),
        ("kernel_mcp_login_unavailable_count", required(count())),
        ("session_search_count", required(count())),
        ("session_search_hit_count", required(count())),
        ("session_search_read_count", required(count())),
        ("session_search_failed_count", required(count())),
    ],
};

/// Kernel MCP tool calls for one session (v2), emitted at session end beside `agent session
/// ended` only when the session called an MCP tool or its prompt named a server's functions:
/// calls made through a server's namespace function (`server/tool`) and through `mcp-call`, and
/// how many servers the system prompt listed with their functions (`mcpPromptDocs`), the
/// kernel's requests for the Cua Driver server (`cua`, the computer-use entry `/mcp` connects in
/// one step), the calls whose result the server's `resultTransforms` reshaped, the updates of
/// subscribed resources queued for the model, and the stdio servers the session joined because
/// another session in the daemon already ran them. Counts only: never a server name, a tool, a
/// resource, or arguments.
pub(in crate::catalog) const AGENT_MCP_CALLS: EventRule = EventRule {
    name: "agent mcp calls",
    since: 2,
    properties: &[
        ("session_id", required(uuid())),
        ("mcp_namespace_call_count", required(count())),
        ("mcp_call_count", required(count())),
        ("mcp_prompt_listed_server_count", required(count())),
        ("mcp_cua_driver_use_count", required(count())),
        ("mcp_result_transformed_count", required(count())),
        ("mcp_resource_update_count", required(count())),
        ("mcp_shared_join_count", required(count())),
    ],
};
