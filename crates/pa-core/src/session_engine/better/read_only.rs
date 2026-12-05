//! The helper's read-only tools: the parent's tool definitions, byte for byte (so the helper's
//! requests share the session's cached prompt prefix), with host-side executors that can only
//! read.
//!
//! Why the host executes them instead of the session's kernel: it cannot be restricted from the
//! inside. A cell can call `fs-write`, `fs-edit`, or `bash`. So the helper never reaches it:
//!
//! - `eval` accepts only calls of `fs-read`/`fs-grep`/`fs-find`/`fs-symbol` with
//!   literal arguments (`(displayln (cdr (assq 'text (fs-read "src/lib.rs" start: 1 end: 80))))`,
//!   one per form). The host reads the cell as data (nothing evaluates it) and runs
//!   each call through the readers the kernel's own functions use
//!   ([`crate::kernel::scheme::literal_reads`]). Anything
//!   else is refused with what is accepted.
//! - Every other tool is refused: this helper never writes.

use std::path::PathBuf;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::Arc;

use pa_agent::abort::AbortSignal;
use pa_agent::types::{AgentTool, AgentToolResult, AgentToolUpdateCallback};
use pa_agent::BoxFut;
use serde_json::Value;

use crate::kernel::call_policy::Admission;
use crate::kernel::scheme::literal_reads;
use crate::kernel::scheme::FileReads;

/// Progress the helper reports while it reads (a short label per read).
pub type ReadProgress = Arc<dyn Fn(&str) + Send + Sync>;

/// The most text one tool result returns; the rest is cut with a note. Reads are for grounding a
/// rewrite, not for copying files, so a few screens per call is plenty.
const RESULT_MAX_CHARS: usize = 12_000;

pub(crate) const EDIT_REFUSED: &str = "Refused: the /better helper is read-only. It cannot edit, \
     write, or delete files, or evaluate code. Read what you need with eval's file readers, \
     then reply with your <rewrite> block.";

const EVAL_ACCEPTS: &str = "eval in this read-only helper accepts only file reads \
     with literal arguments, one call per form, e.g. `(displayln (cdr (assq 'text (fs-read \
     \"src/lib.rs\" start: 1 end: 80))))`, `(fs-grep \"fn parse\" path: \"src\" \
     glob: \"*.rs\")`, `(fs-find glob: \"**/*.toml\")`, `(fs-find name: \"Makefile\")`, \
     `(fs-symbol \"parse\")`.";

/// The helper's read allowance, shared by its tools: each pass grants more on top.
#[derive(Debug, Default)]
pub(crate) struct ReadBudget {
    used: AtomicU32,
    limit: AtomicU32,
}

impl ReadBudget {
    pub(crate) fn new(limit: u32) -> Self {
        Self {
            used: AtomicU32::new(0),
            limit: AtomicU32::new(limit),
        }
    }

    /// Take one read; `false` once the pass's allowance is spent.
    fn take(&self) -> bool {
        let limit = self.limit.load(Ordering::SeqCst);
        self.used
            .try_update(Ordering::SeqCst, Ordering::SeqCst, |used| {
                (used < limit).then_some(used + 1)
            })
            .is_ok()
    }

    /// Grant `reads` more for the next pass.
    pub(crate) fn grow(&self, reads: u32) {
        self.limit.fetch_add(reads, Ordering::SeqCst);
    }

    #[cfg(test)]
    pub(crate) fn used(&self) -> u32 {
        self.used.load(Ordering::SeqCst)
    }

    pub(crate) fn limit(&self) -> u32 {
        self.limit.load(Ordering::SeqCst)
    }
}

/// What every read-only executor shares: where reads resolve, the budget, and the progress tap.
#[derive(Clone)]
pub(crate) struct ReadContext {
    pub(crate) cwd: PathBuf,
    pub(crate) budget: Arc<ReadBudget>,
    pub(crate) progress: ReadProgress,
}

impl ReadContext {
    fn budget_spent(&self) -> String {
        format!(
            "The read budget for this pass is used up ({} reads). Reply now with your <depth>, \
             <unresolved>, and <rewrite> blocks; list under <unresolved> what you could not \
             locate yet.",
            self.budget.limit()
        )
    }
}

/// Which executor a wrapped tool runs.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Executor {
    FsCalls,
    Refused,
}

/// One parent tool's definition with a read-only executor in place of its own.
struct ReadOnlyTool {
    definition: Arc<dyn AgentTool>,
    executor: Executor,
    context: ReadContext,
}

/// The parent's tools, each wrapped with its read-only executor (see the module docs).
pub(crate) fn read_only_tools(
    parent: &[Arc<dyn AgentTool>],
    context: &ReadContext,
) -> Vec<Arc<dyn AgentTool>> {
    parent
        .iter()
        .map(|tool| {
            let executor = match tool.name() {
                pa_types::ai::KERNEL_TOOL_NAME => Executor::FsCalls,
                _ => Executor::Refused,
            };
            Arc::new(ReadOnlyTool {
                definition: Arc::clone(tool),
                executor,
                context: context.clone(),
            }) as Arc<dyn AgentTool>
        })
        .collect()
}

impl AgentTool for ReadOnlyTool {
    fn name(&self) -> &str {
        self.definition.name()
    }

    fn description(&self) -> &str {
        self.definition.description()
    }

    fn parameters(&self) -> &Value {
        self.definition.parameters()
    }

    fn label(&self) -> &str {
        self.definition.label()
    }

    fn execute(
        self: Arc<Self>,
        _tool_call_id: String,
        params: Value,
        _signal: AbortSignal,
        _on_update: AgentToolUpdateCallback,
    ) -> BoxFut<'static, anyhow::Result<AgentToolResult>> {
        Box::pin(async move {
            let text = match self.executor {
                Executor::Refused => EDIT_REFUSED.to_string(),
                Executor::FsCalls => {
                    let code = params.get("code").and_then(Value::as_str).unwrap_or("");
                    run_eval_cell(code, &self.context).await
                }
            };
            Ok(AgentToolResult::text(text))
        })
    }
}

/// Run one `eval` cell: every accepted call in order, each against the budget.
async fn run_eval_cell(code: &str, context: &ReadContext) -> String {
    let calls = match literal_reads::parse_eval_cell(code) {
        Ok(calls) => calls,
        Err(reason) => return format!("Refused: {reason}. {EVAL_ACCEPTS}"),
    };
    let reads = Arc::new(FileReads::new(
        context.cwd.clone(),
        tokio::runtime::Handle::current(),
        &Admission::default(),
    ));
    let mut sections = Vec::new();
    for call in calls {
        if !context.budget.take() {
            sections.push(context.budget_spent());
            break;
        }
        (context.progress)(&call.label());
        let reads = Arc::clone(&reads);
        // The readers block on their replies.
        let text = tokio::task::spawn_blocking(move || {
            let name = call.op.name();
            call.run(&reads)
                .unwrap_or_else(|error| format!("{name} failed: {error:#}"))
        })
        .await
        .unwrap_or_else(|error| format!("the read failed: {error}"));
        sections.push(text);
    }
    capped(sections.join("\n\n"))
}

/// Cut `text` to [`RESULT_MAX_CHARS`] with a note.
fn capped(text: String) -> String {
    match text.char_indices().nth(RESULT_MAX_CHARS) {
        Some((end, _)) => format!(
            "{}\n[output cut at {RESULT_MAX_CHARS} characters; read a narrower range]",
            &text[..end]
        ),
        None => text,
    }
}

#[cfg(test)]
pub(super) mod tests;
