//! The kernel-dialect notice (`kernel_dialect_changed`): the Scheme kernel
//! once spoke the Steel dialect, and a session saved then shows the model
//! `eval` cells in forms it should no longer write. Every cell result the
//! kernel writes now names its dialect (`details.dialect`,
//! [`crate::tools::kernel_cell::DIALECT_DETAIL`]), so a Scheme cell's result
//! without it is one of those. The model is told once, ahead of its next
//! turn, when its context holds such a result and no dialect notice; a
//! compaction that drops the notice while such results remain owes it again,
//! as the kernel-reset notice is owed (`super::state_restore_notice`).
//! `python_repl` cells are Python, an older case with its own handling.

use pa_types::ai::KernelLanguage;
use pa_types::session::{AgentMessage, CustomMessage};

use crate::tools::kernel_cell::DIALECT_DETAIL;

/// The row's custom type.
pub const KERNEL_DIALECT_CHANGED_CUSTOM_TYPE: &str = "kernel_dialect_changed";

/// The notice text: what the model would otherwise copy from the old cells.
pub const NOTICE_CONTENT: &str = "[kernel-dialect-changed]\n\nThis session's Scheme kernel now speaks R6RS on Chez Scheme, not the dialect its earlier `eval` cells were written in. Write:\n- `#t` and `#f` for the booleans, and `(void)` for the no-value value (`void` alone is the procedure);\n- API replies are alists: read a field with `(cdr (assq 'key reply))`, not with the `hash-*` functions;\n- keywords as `name:` (`(fs-read path start: 1)`), not `#:name`;\n- `define-record-type` and `guard`, not `struct` and `with-handler`;\n- `text-split`, `text-join`, `text-contains?`, `text-trim` and `text-replace` for text, and `(clock)` for the time;\n- a code point in a string as `\\x41;`, and a bytevector as `#vu8(...)`;\n- `lambda` and `define`, with R6RS's parameters (`case-lambda` for optional ones): `fn`, `λ` and `defn` are gone;\n- `(sort less? list)` and `(error 'who \"message\" irritant ...)`, as R6RS orders them.\nAn error reads as Chez reports it: `Exception in car: 5 is not a pair`. Earlier cells in this session were written in the old dialect, and their forms no longer run: don't copy them. `(api-help \"scheme\")` is the language's reference.";

/// The notice for a session whose context is `earlier`, or `None` when it
/// holds no Scheme cell result from before the dialect changed, or already
/// holds the notice.
#[must_use]
pub fn notice_for_context(earlier: &[AgentMessage]) -> Option<CustomMessage> {
    let told = earlier.iter().any(|message| {
        matches!(message, AgentMessage::Custom(row)
            if row.custom_type == KERNEL_DIALECT_CHANGED_CUSTOM_TYPE)
    });
    let unmarked = earlier.iter().any(|message| match message {
        AgentMessage::ToolResult(result) => {
            pa_types::ai::kernel_tool_language(&result.tool_name) == Some(KernelLanguage::Scheme)
                && result.details.as_ref().is_some_and(|details| {
                    // A result the kernel wrote has a `status`; one without
                    // (a call that failed before its cell ran, a revived
                    // turn's answer) holds none of the cell's forms.
                    details.get("status").is_some() && details.get(DIALECT_DETAIL).is_none()
                })
        }
        AgentMessage::User(_)
        | AgentMessage::Assistant(_)
        | AgentMessage::BashExecution(_)
        | AgentMessage::Custom(_)
        | AgentMessage::BranchSummary(_)
        | AgentMessage::CompactionSummary(_) => false,
    });
    (unmarked && !told).then(notice_message)
}

/// The next-turn notice row.
fn notice_message() -> CustomMessage {
    CustomMessage {
        custom_type: KERNEL_DIALECT_CHANGED_CUSTOM_TYPE.to_string(),
        content: pa_types::ai::UserContent::Text(NOTICE_CONTENT.to_string()),
        display: true,
        details: None,
        timestamp: std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or_default(|duration| duration.as_millis() as u64),
        rest: serde_json::Map::default(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cell_result(tool_name: &str, details: &serde_json::Value) -> AgentMessage {
        serde_json::from_value(serde_json::json!({
            "role": "toolResult",
            "toolCallId": "call-1",
            "toolName": tool_name,
            "content": [{ "type": "text", "text": "12" }],
            "details": details,
            "isError": false,
            "timestamp": 1,
        }))
        .unwrap()
    }

    fn told() -> AgentMessage {
        AgentMessage::Custom(notice_message())
    }

    /// The notice is owed exactly when a Scheme cell result the kernel wrote
    /// lacks the dialect marker and the context holds no notice yet.
    #[test]
    fn a_context_with_an_unmarked_scheme_cell_is_told_once() {
        let old = || cell_result("eval", &serde_json::json!({ "status": "ok" }));
        let owed = |earlier: &[AgentMessage]| {
            notice_for_context(earlier).map(|notice| (notice.custom_type, notice.content))
        };
        let notice = Some((
            KERNEL_DIALECT_CHANGED_CUSTOM_TYPE.to_string(),
            pa_types::ai::UserContent::Text(NOTICE_CONTENT.to_string()),
        ));
        assert_eq!(
            [
                owed(&[]),
                owed(&[old()]),
                owed(&[cell_result(
                    "eval",
                    &serde_json::json!({ "status": "ok", "dialect": "r6rs" })
                )]),
                owed(&[cell_result(
                    "eval",
                    &serde_json::json!({ "outcome": "unknown" })
                )]),
                owed(&[cell_result(
                    "python_repl",
                    &serde_json::json!({ "status": "ok" })
                )]),
                owed(&[old(), told()]),
                owed(&[told(), old()]),
            ],
            [None, notice, None, None, None, None, None]
        );
    }
}
