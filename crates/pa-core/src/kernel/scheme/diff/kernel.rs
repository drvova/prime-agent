//! Each engine's side: a session kernel built as a session's is, on that
//! engine, which may touch nothing.

use std::path::Path;
use std::sync::Arc;

use super::{CellRun, CELL_LIMIT};
use crate::kernel::call_policy::{CallKind, CallPolicy, CallRefused};
use crate::kernel::scheme::{SchemeEngine, SchemeKernelOptions, SchemeKernelProvisioner};
use crate::kernel::shared::HostRequestHandlers;
use crate::tools::kernel_cell::{ExecuteStatus, KernelExecuteOptions, KernelProvisioner};

/// Refuses every call a policy is asked about: every host request (the
/// network, subagents, the session's own state) and every side-effecting
/// native (files, commands, worktrees). Both engines then meet the same
/// refusal, and a cell changes nothing outside itself.
struct RefuseEverything;

impl CallPolicy for RefuseEverything {
    fn admit(&self, call: CallKind<'_>) -> Result<(), CallRefused> {
        let call = match call {
            CallKind::HostRequest { kind, .. } => kind,
            CallKind::Native { name, .. } => name,
        };
        Err(CallRefused {
            call: call.to_string(),
        })
    }
}

/// Runs `cells` in order in one new session kernel on `engine` working in
/// `dir`, and stops it.
///
/// # Errors
/// The kernel could not start, or a cell's run failed outside the cell.
#[tracing::instrument(level = "debug", skip_all, fields(cells = cells.len()))]
pub(in crate::kernel::scheme) async fn run(
    cells: &[String],
    dir: &Path,
    engine: SchemeEngine,
) -> anyhow::Result<Vec<CellRun>> {
    let provisioner = SchemeKernelProvisioner::with_options(SchemeKernelOptions {
        host_handlers: HostRequestHandlers::new(),
        cwd: dir.to_path_buf(),
        call_policy: Some(Arc::new(RefuseEverything)),
        engine,
        ..SchemeKernelOptions::default()
    });
    let kernel = provisioner.ensure(None, None).await?;
    let cwd = dir.to_string_lossy().into_owned();
    // As a written string shows it: Windows's separators escaped.
    let written_cwd = cwd.replace('\\', "\\\\");
    let mut runs = Vec::with_capacity(cells.len());
    for code in cells {
        let result = kernel
            .execute(
                code,
                KernelExecuteOptions {
                    signal: None,
                    timeout_ms: Some(u64::try_from(CELL_LIMIT.as_millis()).unwrap_or(u64::MAX)),
                    on_stream: None,
                    on_late_sent_agent_message: None,
                    tool_call_id: None,
                },
            )
            .await?;
        let error = match result.status {
            ExecuteStatus::Ok => None,
            // A timed-out cell is stopped, as Chez's is.
            ExecuteStatus::Aborted => Some("the cell was stopped".to_string()),
            ExecuteStatus::Error => Some(match result.error {
                Some(error) if error.ename == "SchemeError" => error.evalue,
                Some(error) if error.ename == "Timeout" => "the cell was stopped".to_string(),
                Some(error) => format!("{}: {}", error.ename, error.evalue),
                None => "the cell failed".to_string(),
            }),
        };
        // The directory is new each run: a cell that shows it, as text or
        // written as a string, shows `$CWD`.
        let unrooted = |text: String| text.replace(&written_cwd, "$CWD").replace(&cwd, "$CWD");
        runs.push(
            CellRun {
                result: result.result.map(unrooted),
                output: unrooted(result.stdout),
                error_output: unrooted(result.stderr),
                error: error.map(unrooted),
            }
            .canonical(),
        );
    }
    provisioner.kill().await;
    Ok(runs)
}
