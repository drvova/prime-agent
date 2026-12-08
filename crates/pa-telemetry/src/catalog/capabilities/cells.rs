//! The `cells` capability.

use super::super::{count, required, uuid, EventRule};

/// Python cells that continued in the background (v2), emitted at session end beside `agent
/// session ended` (which sits near the backend's 128-key cap) only when a cell was armed with a
/// yield window or outlived one: cells backgrounded, how they ended (value, exception,
/// interrupted), and where each armed window came from (learned from the project's recent cells,
/// the model's `timeout`, the user's `pythonCellTimeoutMs`, or the cold 60 s default). Counts only:
/// never code, output, a value, a cell id, or a duration.
pub(in crate::catalog) const AGENT_REPL_BACKGROUND_CELLS: EventRule = EventRule {
    name: "agent repl background cells",
    since: 2,
    properties: &[
        ("session_id", required(uuid())),
        ("cell_backgrounded_count", required(count())),
        ("cell_background_ok_count", required(count())),
        ("cell_background_error_count", required(count())),
        ("cell_background_interrupted_count", required(count())),
        ("cell_window_learned_count", required(count())),
        ("cell_window_timeout_count", required(count())),
        ("cell_window_setting_count", required(count())),
        ("cell_window_default_count", required(count())),
    ],
};

/// Kernel calls refused before the function ran (v2), emitted at session end beside `agent
/// session ended` (which sits near the backend's 128-key cap) only when a call was refused: calls
/// that named an option the function does not declare, gave an option twice, gave an option no
/// value, passed too few or too many arguments, or passed an MCP tool an argument its schema does
/// not declare. Counts only: never a function, an option's or argument's name, or a value.
pub(in crate::catalog) const AGENT_KERNEL_CALL_REFUSALS: EventRule = EventRule {
    name: "agent kernel call refusals",
    since: 2,
    properties: &[
        ("session_id", required(uuid())),
        ("call_refused_unknown_option_count", required(count())),
        ("call_refused_repeated_option_count", required(count())),
        ("call_refused_option_without_value_count", required(count())),
        ("call_refused_arity_count", required(count())),
        ("call_refused_tool_argument_count", required(count())),
    ],
};

/// `job-wait until:` (formerly `wait-until`) waits inside the turn (v2), emitted at session end beside `agent session ended`
/// (which sits near the backend's 128-key cap) only when a cell waited: waits started, and how
/// many ended with their condition met or at their timeout (the rest were stopped with their
/// cell). Counts only: never a condition, a command, a label, a value, or a duration.
pub(in crate::catalog) const AGENT_KERNEL_WAITS: EventRule = EventRule {
    name: "agent kernel waits",
    since: 2,
    properties: &[
        ("session_id", required(uuid())),
        ("wait_until_count", required(count())),
        ("wait_until_met_count", required(count())),
        ("wait_until_timed_out_count", required(count())),
    ],
};

/// Reads of the kernel API reference from cells (v2), emitted at session end beside `agent
/// session ended` (which sits near the backend's 128-key cap) only when a cell read it:
/// `api-help` calls, `api-help search:` calls, and the searches that matched no passage. Counts only:
/// never a topic, a query, or what was printed.
pub(in crate::catalog) const AGENT_KERNEL_REFERENCE_LOOKUPS: EventRule = EventRule {
    name: "agent kernel reference lookups",
    since: 2,
    properties: &[
        ("session_id", required(uuid())),
        ("api_help_count", required(count())),
        ("api_search_count", required(count())),
        ("api_search_miss_count", required(count())),
    ],
};

/// Secret masking of cell results (v2), emitted at session end beside `agent session ended`
/// (which sits near the backend's 128-key cap) only when a cell result had secret-like values
/// masked before the model read it: the results masked, and the values masked by kind (a
/// credential auth.json holds, a private key block, an AWS access key id, a GitHub token, an
/// `sk-` API key, a Slack token, a Google API key, a JSON Web Token, an env-style secret line).
/// Counts only: never a value, a variable's name, or output.
pub(in crate::catalog) const AGENT_SECRET_MASKING: EventRule = EventRule {
    name: "agent secret masking",
    since: 2,
    properties: &[
        ("session_id", required(uuid())),
        ("secret_masked_result_count", required(count())),
        ("secret_masked_credential_count", required(count())),
        ("secret_masked_private_key_count", required(count())),
        ("secret_masked_aws_count", required(count())),
        ("secret_masked_github_count", required(count())),
        ("secret_masked_api_key_count", required(count())),
        ("secret_masked_slack_count", required(count())),
        ("secret_masked_google_count", required(count())),
        ("secret_masked_jwt_count", required(count())),
        ("secret_masked_env_count", required(count())),
    ],
};

/// The kernel's per-cell step budget (v2), emitted at session end beside `agent session ended`
/// (which sits near the backend's 128-key cap) only when a cell was stopped by its step budget
/// or changed the budget (`session-info "step-budget"`). Counts only: never code, output, a
/// limit, or a count of steps.
pub(in crate::catalog) const AGENT_KERNEL_STEP_BUDGET: EventRule = EventRule {
    name: "agent kernel step budget",
    since: 2,
    properties: &[
        ("session_id", required(uuid())),
        ("cell_step_budget_exhausted_count", required(count())),
        ("cell_step_budget_changed_count", required(count())),
    ],
};

/// The kernel's fan-outs (v2), emitted at session end beside `agent session ended` (which sits
/// near the backend's 128-key cap) only when a cell ran one: fan-outs run (`par-map`, `par`), the
/// tasks they ran, their host requests sent while another of the same fan-out was in flight, the
/// fan-outs a task's error stopped, and the fan-outs the kernel ran on its own (a `map` or
/// `for-each` of a read-only host function), and the times a background cell parked off the
/// engine to wait on the host, and the `[jobs-done]` notices that told of several background
/// commands of one cell at once (and the commands they named), and the `eval` cells that started
/// while the model still streamed their message (`speculativeLaunch`). Counts only: never code, a
/// value, a request, or a duration.
pub(in crate::catalog) const AGENT_KERNEL_CONCURRENCY: EventRule = EventRule {
    name: "agent kernel concurrency",
    since: 2,
    properties: &[
        ("session_id", required(uuid())),
        ("fan_out_count", required(count())),
        ("fan_out_task_count", required(count())),
        ("fan_out_overlapped_count", required(count())),
        ("fan_out_failed_count", required(count())),
        ("fan_out_automatic_count", required(count())),
        ("fan_out_stopped_task_count", required(count())),
        ("cell_parked_count", required(count())),
        ("jobs_done_notice_count", required(count())),
        ("jobs_done_job_count", required(count())),
        ("scoped_job_own_notice_count", required(count())),
        ("cell_early_start_count", required(count())),
    ],
};

/// `autoDelegateLargeReads` for one session (v2), emitted at session end beside `agent session
/// ended` only when the setting is on and a cell ended: results a read-only reader summarized,
/// results at or under the threshold that reached the model whole, and readers that failed or a
/// spending cap refused (their result reached the model whole). Counts only: never a result, a
/// summary, or a size.
pub(in crate::catalog) const AGENT_AUTO_DELEGATIONS: EventRule = EventRule {
    name: "agent auto delegations",
    since: 2,
    properties: &[
        ("session_id", required(uuid())),
        ("auto_delegation_summary_count", required(count())),
        ("auto_delegation_below_threshold_count", required(count())),
        ("auto_delegation_failed_count", required(count())),
        ("auto_delegation_cost_refused_count", required(count())),
    ],
};
