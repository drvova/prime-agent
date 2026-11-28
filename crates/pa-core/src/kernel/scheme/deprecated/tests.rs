//! Deprecated aliases through a real session kernel: each answers as its
//! old function did and tells its notice once per kernel.

use std::sync::Arc;
use std::time::Duration;

use serde_json::json;

use crate::kernel::cell_window::{CellWindow, CellWindowConfig};
use crate::kernel::scheme::{SchemeKernelOptions, SchemeKernelProvisioner};
use crate::kernel::shared::{host_handler, HostRequestHandlers, HostRequestPayload};
use crate::tools::kernel_cell::{
    ExecuteResult, KernelExecuteOptions, KernelExecutor, KernelProvisioner,
};

/// Run one cell, waiting for the engine up to `timeout_ms` when given.
async fn run(kernel: &dyn KernelExecutor, code: &str, timeout_ms: Option<u64>) -> ExecuteResult {
    kernel
        .execute(
            code,
            KernelExecuteOptions {
                signal: None,
                timeout_ms,
                on_stream: None,
                on_late_sent_agent_message: None,
                tool_call_id: None,
            },
        )
        .await
        .unwrap()
}

/// A deprecated job function answers as it did and prints its notice the
/// first time a kernel calls it; while a background cell holds the engine,
/// its control form is answered as before, without the notice (only the
/// alias itself tells it), and so is the job verb's.
#[tokio::test(flavor = "multi_thread")]
async fn a_deprecated_alias_says_so_once_per_session() {
    let dir = tempfile::tempdir().unwrap();
    let release = Arc::new(tokio::sync::Notify::new());
    let mut handlers = HostRequestHandlers::new();
    let held = Arc::clone(&release);
    handlers.register(
        "gate.wait",
        host_handler(move |_payload: HostRequestPayload| {
            let held = Arc::clone(&held);
            async move {
                held.notified().await;
                Ok(json!({}))
            }
        }),
    );
    let kernel = SchemeKernelProvisioner::with_options(SchemeKernelOptions {
        host_handlers: handlers,
        cwd: dir.path().to_path_buf(),
        cell_window: CellWindow::for_session(CellWindowConfig {
            daemonless: false,
            configured_ms: Some(100),
            agent_dir: dir.path(),
            project_dir: dir.path(),
            on_armed: None,
        }),
        ..SchemeKernelOptions::default()
    })
    .ensure(None, None)
    .await
    .unwrap();
    let patience = Some(Duration::from_secs(30).as_millis() as u64);
    let mut printed = Vec::new();
    for cell in ["(bash-jobs)", "(bash-jobs)", "(job-list #:kind \"bash\")"] {
        let result = run(kernel.as_ref(), cell, patience).await;
        printed.push((result.stdout, result.result));
    }
    let long = run(
        kernel.as_ref(),
        r#"(%host-request "gate.wait" (hash))"#,
        None,
    )
    .await;
    let id = long.backgrounded_cell.unwrap();
    for cell in ["(cell-status)", "(job-list #:kind \"cell\")"] {
        let result = run(kernel.as_ref(), cell, None).await;
        printed.push((
            result.stdout,
            result.result.map(|listed| listed.contains(&id).to_string()),
        ));
    }
    release.notify_one();
    let line = |old: &str, new: &str| {
        format!("{old} is deprecated and goes away in the next release: use {new}\n")
    };
    assert_eq!(
        printed,
        vec![
            (
                line(
                    "bash-jobs",
                    r#"(job-list #:kind "bash"), or (job-list #:persistent #t)"#
                ),
                Some("()".to_string())
            ),
            (String::new(), Some("()".to_string())),
            (String::new(), Some("()".to_string())),
            (String::new(), Some("true".to_string())),
            (String::new(), Some("true".to_string())),
        ]
    );
}
