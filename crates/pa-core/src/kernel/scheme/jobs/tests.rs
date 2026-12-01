//! The job verbs through a real session kernel: how a handle's kind is told,
//! and the aliases they replaced.

use std::sync::{Arc, Mutex};
use std::time::Duration;

use serde_json::{json, Value};

use crate::kernel::cell_window::{CellWindow, CellWindowConfig};
use crate::kernel::scheme::engine::on_each_engine;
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

/// Handlers answering the children's requests, and the payloads they get.
fn children() -> (HostRequestHandlers, Arc<Mutex<Vec<Value>>>) {
    let received = Arc::new(Mutex::new(Vec::new()));
    let mut handlers = HostRequestHandlers::new();
    for (request, reply) in [
        (
            "rlm.collect",
            json!({"results": [{"rlm_child_id": "sub-1", "status": "done"}]}),
        ),
        (
            "rlm.abort",
            json!({"subagent": {"rlm_child_id": "sub-1"}, "outcome": "idle"}),
        ),
        ("agent_observe.list", json!({"current": "me", "agents": []})),
    ] {
        let received = Arc::clone(&received);
        handlers.register(
            request,
            host_handler(move |payload: HostRequestPayload| {
                received.lock().unwrap().push(payload.data);
                let reply = reply.clone();
                async move { Ok(reply) }
            }),
        );
    }
    (handlers, received)
}

on_each_engine! {
/// A hash names its own kind and a bare id is looked up (a `bash` job's id
/// is a job, an integer a rizin session, any other string a child); `#:kind`
/// says it instead; an option of one kind is refused on another, and a verb
/// a kind does not answer, before anything is sent; `job-list` without a
/// kind gives each kind's list under its name, and with `"agents"` the
/// roster; a message wait's options are refused on a job, and a job's
/// handle on a message wait.
async fn a_handle_names_its_kind_and_another_kinds_option_is_refused(engine) {
    let dir = tempfile::tempdir().unwrap();
    let (handlers, received) = children();
    let kernel = SchemeKernelProvisioner::with_options(SchemeKernelOptions {
        engine,
        host_handlers: handlers,
        cwd: dir.path().to_path_buf(),
        ..SchemeKernelOptions::default()
    })
    .ensure(None, None)
    .await
    .unwrap();
    let mut answers = Vec::new();
    for cell in [
        r#"(define job (bash "echo hi" #:background #t)) (hash-ref (job-wait (hash-ref job 'job)) 'exit-code)"#,
        r"(hash-ref (job-status job #:tail 1) 'output)",
        r#"(hash-ref (job-status "worker") 'status)"#,
        r#"(hash-ref (job-cancel (hash 'rlm_child_id "sub-1")) 'outcome)"#,
        r"(let ([all (job-list)]) (map (lambda (kind) (length (hash-ref all kind))) (list 'cell 'bash 'child 'factory)))",
        r#"(job-status "worker" #:tail 3)"#,
        "(job-cancel job #:delete #t)",
        r#"(job-wait "worker" 1 #:kind "run")"#,
        r#"(job-status (hash 'name "worker"))"#,
        "(job-wait 3)",
        r#"(job-status (hash 'session 7 'target "/bin/app"))"#,
        r#"(job-cancel "lane-a" #:force #t)"#,
        r#"(job-list "worker")"#,
        r#"(job-status "worker" #:kind "agents")"#,
        r#"(hash-ref (job-list #:kind "agents") 'current)"#,
        r#"(job-wait "worker" #:sender "beta")"#,
        r#"(job-wait "worker" #:kind "message" #:timeout-ms 5)"#,
    ] {
        let result = run(kernel.as_ref(), cell, None).await;
        answers.push(result.error.map_or_else(
            || Ok(result.result.unwrap_or_default()),
            |error| Err(error.evalue),
        ));
    }
    assert_eq!(
        (answers, received.lock().unwrap().clone()),
        (
            vec![
                Ok("0".to_string()),
                Ok("\"hi\"".to_string()),
                Ok("\"done\"".to_string()),
                Ok("\"idle\"".to_string()),
                Ok("(0 1 1 0)".to_string()),
                Err("Error: Generic:  job-status: #:tail is for a bash job, not a child job".to_string()),
                Err("Error: Generic:  job-cancel: #:delete is for a child job, not a bash job".to_string()),
                Err("Error: Generic:  job-wait: #:kind is one of cell, bash, child, factory, rz, worktree, agents, not run".to_string()),
                Err("Error: Generic:  job-status: the hash is no job's: it has none of 'cell, 'job, 'rlm_child_id, 'run_id, 'session, 'repo".to_string()),
                Err("Error: Generic: job-wait: an rz session has nothing to wait for".to_string()),
                Err("Error: Generic:  job-status: no rizin session 7 in this kernel".to_string()),
                Err("Error: Generic:  job-cancel: #:force is for a worktree, not a child job".to_string()),
                Err("Error: Generic:  job-list: a target is for the agents roster, not every kind's list".to_string()),
                Err(r#"Error: Generic: job-status: the agents roster is read with (job-list #:kind "agents")"#.to_string()),
                Ok("\"me\"".to_string()),
                Err(r#"Error: Generic: job-wait: #:timeout-ms, #:sender and #:sender-role are for #:kind "message" (#:timeout-ms also for #:until)"#.to_string()),
                Err(r#"Error: Generic: job-wait: #:kind "message" takes no handle or seconds; bound it with #:timeout-ms"#.to_string()),
            ],
            vec![
                json!({"type": "rlm.collect", "targets": ["worker"], "timeout_ms": 0}),
                json!({"type": "rlm.abort", "target": "sub-1"}),
                json!({"type": "rlm.collect", "targets": [], "timeout_ms": 0}),
                json!({"type": "agent_observe.list"}),
            ]
        )
    );
}
}

on_each_engine! {
/// A deprecated job function answers as it did and prints its notice the
/// first time a kernel calls it; while a background cell holds the engine,
/// its control form is answered as before, without the notice (only the
/// alias itself tells it), and so is the job verb's.
async fn a_deprecated_alias_says_so_once_per_session(engine) {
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
    handlers.register(
        "agent_observe.list",
        host_handler(|_payload: HostRequestPayload| async {
            Ok(json!({"current": "me", "agents": []}))
        }),
    );
    let kernel = SchemeKernelProvisioner::with_options(SchemeKernelOptions {
        engine,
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
    for cell in [
        "(bash-jobs)",
        "(bash-jobs)",
        "(job-list #:kind \"bash\")",
        "(hash-ref (agent-roster) 'current)",
        "(hash-ref (agent-roster) 'current)",
    ] {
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
            (
                line(
                    "agent-roster",
                    r#"(job-list [target] #:kind "agents" #:children #:recent #:limit #:max-chars)"#
                ),
                Some("\"me\"".to_string())
            ),
            (String::new(), Some("\"me\"".to_string())),
            (String::new(), Some("true".to_string())),
            (String::new(), Some("true".to_string())),
        ]
    );
}
}
