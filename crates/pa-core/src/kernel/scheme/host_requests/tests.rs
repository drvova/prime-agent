//! Host requests under their tickets, through a real session kernel.

use std::time::Duration;

use serde_json::json;

use super::HostRequests;
use crate::kernel::scheme::SchemeKernelProvisioner;
use crate::kernel::shared::{host_handler, HostRequestHandlers, HostRequestPayload};
use crate::tools::kernel_cell::{
    ExecuteResult, ExecuteStatus, KernelExecuteOptions, KernelExecutor, KernelProvisioner,
};
use crate::tools::tool_definition::AbortSignal;

/// How long a test waits for something that must happen before it fails.
const PATIENCE: Duration = Duration::from_secs(30);

fn options(signal: Option<AbortSignal>) -> KernelExecuteOptions<'static> {
    KernelExecuteOptions {
        signal,
        timeout_ms: None,
        on_stream: None,
        on_late_sent_agent_message: None,
        tool_call_id: None,
    }
}

async fn run(kernel: &dyn KernelExecutor, code: &str) -> ExecuteResult {
    tokio::time::timeout(PATIENCE, kernel.execute(code, options(None)))
        .await
        .expect("the cell ended")
        .unwrap()
}

/// Sends once when dropped: the handler's future observed its end.
struct Dropped(Option<tokio::sync::oneshot::Sender<()>>);

impl Drop for Dropped {
    fn drop(&mut self) {
        if let Some(dropped) = self.0.take() {
            let _ = dropped.send(());
        }
    }
}

/// A cell stopped while its ticket is in flight leaves the engine within the
/// stuck-cell grace, the handler's future is dropped (the handler observes
/// the stop), and the next cell runs.
#[tokio::test(flavor = "multi_thread")]
async fn a_cell_stopped_with_a_ticket_in_flight_leaves_and_its_handler_observes_it() {
    let (started, mut was_started) = tokio::sync::mpsc::unbounded_channel();
    let (dropped, was_dropped) = tokio::sync::oneshot::channel();
    let dropped = std::sync::Mutex::new(Some(dropped));
    let mut handlers = HostRequestHandlers::new();
    handlers.register(
        "gate.hang",
        host_handler(move |_payload: HostRequestPayload| {
            let started = started.clone();
            let guard = Dropped(dropped.lock().unwrap().take());
            async move {
                let _guard = guard;
                let _ = started.send(());
                std::future::pending::<anyhow::Result<serde_json::Value>>().await
            }
        }),
    );
    let kernel = SchemeKernelProvisioner::with_host_request_seam(handlers, "/")
        .ensure(None, None)
        .await
        .unwrap();
    let signal = AbortSignal::new();
    let abort = signal.clone();
    let aborting = tokio::spawn(async move {
        was_started.recv().await.unwrap();
        abort.cancel();
    });
    let stopped = tokio::time::timeout(
        super::super::cell::STUCK_CELL_GRACE,
        kernel.execute(
            r#"(test-host-request "gate.hang" '())"#,
            options(Some(signal)),
        ),
    )
    .await
    .expect("the stopped cell left the engine within the grace")
    .unwrap();
    aborting.await.unwrap();
    let observed = tokio::time::timeout(PATIENCE, was_dropped).await;
    let after = run(kernel.as_ref(), "(+ 1 2)").await;
    assert_eq!(
        (
            stopped.status,
            observed.is_ok_and(|dropped| dropped.is_ok()),
            after.status,
            after.result
        ),
        (
            ExecuteStatus::Aborted,
            true,
            ExecuteStatus::Ok,
            Some("3".to_string())
        )
    );
}

/// A request's handler runs on the session's runtime in the scope of the
/// thread that submitted it, though the runtime's own threads carry none.
#[test]
fn a_handler_runs_in_the_scope_of_its_submitter() {
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(1)
        .enable_all()
        .build()
        .unwrap();
    let mut handlers = HostRequestHandlers::new();
    handlers.register(
        "scope.id",
        host_handler(|_payload: HostRequestPayload| async move {
            tokio::task::yield_now().await;
            Ok(json!(
                pa_types::session_scope::current().map(|scope| scope.id().to_string())
            ))
        }),
    );
    let requests = HostRequests {
        handlers,
        admission: crate::kernel::call_policy::Admission(None),
        runtime: runtime.handle().clone(),
        next: std::sync::atomic::AtomicU64::new(1),
        in_flight: std::sync::Mutex::new(std::collections::HashMap::new()),
    };
    let _scope = pa_types::session_scope::enter(Some(pa_types::session_scope::SessionScope::new(
        "scoped-session".to_string(),
        std::path::PathBuf::from("/"),
        std::collections::BTreeMap::new(),
        std::collections::BTreeSet::new(),
    )));
    let ticket = requests.submit("scope.id", "{}");
    assert_eq!(
        requests.await_for(None, &[ticket], super::Waiting::OnEngine),
        Ok(json!({"value": "scoped-session", "ticket": ticket}).to_string())
    );
}
