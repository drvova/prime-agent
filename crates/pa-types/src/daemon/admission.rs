//! The update-flow admission tables (TS `READ_ONLY_DAEMON_COMMANDS`,
//! `UPDATE_RESTART_DRAIN_COMMANDS`): which daemon commands an update restart's prepare
//! transaction fences off, and which still pass while it drains.

/// TS `READ_ONLY_DAEMON_COMMANDS`, verbatim: the commands that never mutate daemon state;
/// everything
/// else counts as a mutation for the update-flow admission gate (`attach`/`reattach` are
/// intentionally read-only, so a reconnecting client is never fenced out).
const READ_ONLY_DAEMON_COMMANDS: &[&str] = &[
    "ack_result",
    "list",
    "list_saved_sessions",
    "list_agent_peers",
    // Provider permits never mutate daemon state: an update must not fence
    // a worker's model requests out.
    "provider_admission_acquire",
    "provider_admission_release",
    "get_direct_worker_transport",
    "attach",
    "reattach",
    "roster_subscribe",
    "roster_unsubscribe",
    // The traffic feed is display-only: no subscription or report mutates daemon state.
    "agent_traffic_subscribe",
    "agent_traffic_unsubscribe",
    "worker_agent_traffic",
    "agent_messages_status",
    "wait_for_idle",
    "list_kernel_bash",
    "tail_kernel_bash",
    "list_persistent_shells",
    "tail_persistent_shell",
    "get_session_header",
    "get_state",
    "get_connection_state",
    "get_messages",
    "get_session_messages",
    "get_rlm_children",
    "get_session_stats",
    "get_context_tree",
    "get_context_breakdown",
    "get_commands",
    "get_resource_snapshot",
    "get_mcp_connections",
    "get_model_catalog",
    "get_available_models",
    "get_queue",
    "get_usage",
    "cron_list",
    "heartbeats_list",
    "update_restore_status",
    "heartbeat_get",
    "get_session_context",
    "get_session_tree",
    "get_user_messages_for_forking",
    "get_last_assistant_text",
    "get_system_prompt",
    "get_rlm_max_depth_status",
    "get_tool_definition",
];

/// TS `isDaemonMutatingCommand`: mutates unless in the read-only table.
#[must_use]
pub fn is_daemon_mutating_command(command_type: &str) -> bool {
    !READ_ONLY_DAEMON_COMMANDS.contains(&command_type)
}

/// TS `UPDATE_RESTART_DRAIN_COMMANDS`: mutations that still pass the admission gate while
/// `Draining`;
/// they cancel or drain in-flight session work, shortening the drain.
#[must_use]
pub fn is_update_drain_command(command_type: &str) -> bool {
    matches!(
        command_type,
        "abort"
            | "abort_bash"
            | "kill_kernel_bash"
            | "abort_branch_summary"
            | "abort_compaction"
            | "abort_retry"
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Reads and attach pass the admission gate; session work and lifecycle mutate.
    #[test]
    fn mutating_classification_matches_ts() {
        for read_only in [
            "ack_result",
            "list",
            "attach",
            "reattach",
            "get_state",
            "get_messages",
            "get_queue",
            "wait_for_idle",
            "heartbeats_list",
            "get_last_assistant_text",
        ] {
            assert!(!is_daemon_mutating_command(read_only), "{read_only}");
        }
        for mutating in [
            "prompt",
            "create",
            "kill",
            "shutdown",
            "restart",
            "send_message",
            "compact",
            "set_model",
            "clear_queue",
            "rename",
            "prepare_update_restart",
            "commit_update_restart",
        ] {
            assert!(is_daemon_mutating_command(mutating), "{mutating}");
        }
    }

    #[test]
    fn update_drain_commands_match_ts() {
        for drain in [
            "abort",
            "abort_bash",
            "abort_branch_summary",
            "abort_compaction",
            "abort_retry",
        ] {
            assert!(is_update_drain_command(drain), "{drain}");
        }
        // Everything else still fences off during `Draining`.
        assert!(!is_update_drain_command("prompt"));
        assert!(!is_update_drain_command("create"));
    }
}
