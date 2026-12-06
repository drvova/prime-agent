//! Golden differential tests: replay the corpus recorded from the REAL
//! TypeScript tools (frozen in `tests/golden/corpus/`) against the Rust port
//! and assert identical model-facing output.
//!
//! Corpus cases cover the composition of a kernel cell's tool result.

use std::path::Path;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use super::{
    execute_kernel_cell, ExecuteResult, ExecuteStatus, KernelAttachment, KernelErrorInfo,
    KernelExecuteOptions, KernelExecutor, KernelProvisioner, KernelToolOptions,
};

const CORPUS_DIR: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/golden/corpus");

fn corpus(name: &str) -> serde_json::Value {
    let path = Path::new(CORPUS_DIR).join(format!("{name}.json"));
    serde_json::from_str(&std::fs::read_to_string(path).expect("corpus file")).expect("corpus JSON")
}

fn assert_json_eq(actual: &serde_json::Value, expected: &serde_json::Value, what: &str) {
    assert!(
        actual == expected,
        "{what} mismatch\nexpected: {expected}\n  actual: {actual}"
    );
}

struct MockKernel {
    executions: Mutex<Vec<ExecuteResult>>,
    exec_calls: AtomicUsize,
    next_index: AtomicUsize,
}

#[derive(Clone)]
struct ClonableKernel(Arc<MockKernel>);

impl KernelExecutor for ClonableKernel {
    fn execute<'a>(
        &self,
        code: &str,
        options: KernelExecuteOptions<'a>,
    ) -> std::pin::Pin<
        Box<dyn std::future::Future<Output = anyhow::Result<ExecuteResult>> + Send + 'a>,
    > {
        self.0.execute(code, options)
    }
}

impl MockKernel {
    fn clone_kernel(self: &Arc<Self>) -> ClonableKernel {
        ClonableKernel(self.clone())
    }
}

impl KernelExecutor for MockKernel {
    fn execute(
        &self,
        _code: &str,
        _options: KernelExecuteOptions<'_>,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = anyhow::Result<ExecuteResult>> + Send>>
    {
        self.exec_calls.fetch_add(1, Ordering::SeqCst);
        // TS harness: executions[min(i++, len-1)] — the last item repeats.
        let item = {
            let executions = self.executions.lock().unwrap();
            if executions.is_empty() {
                ExecuteResult::default()
            } else {
                let last = executions.len() - 1;
                executions[self.next_index.fetch_add(1, Ordering::SeqCst).min(last)].clone()
            }
        };
        Box::pin(std::future::ready(Ok(item)))
    }
}

struct MockProvisioner {
    kernel: Arc<MockKernel>,
    ensure_calls: AtomicUsize,
    kill_calls: AtomicUsize,
}

impl KernelProvisioner for MockProvisioner {
    fn ensure(
        &self,
        _on_progress: Option<std::sync::Arc<dyn Fn(&str) + Send + Sync>>,
        _signal: Option<crate::tools::tool_definition::AbortSignal>,
    ) -> std::pin::Pin<
        Box<dyn std::future::Future<Output = anyhow::Result<Box<dyn KernelExecutor>>> + Send>,
    > {
        self.ensure_calls.fetch_add(1, Ordering::SeqCst);
        let kernel = self.kernel.clone();
        let executor: Box<dyn KernelExecutor> = Box::new(kernel.clone_kernel());
        Box::pin(std::future::ready(Ok(executor)))
    }

    fn kill(&self) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send>> {
        self.kill_calls.fetch_add(1, Ordering::SeqCst);
        Box::pin(std::future::ready(()))
    }
}

fn mock_execution(entry: &serde_json::Value) -> ExecuteResult {
    let mut result = ExecuteResult {
        status: match entry["status"].as_str().unwrap_or("ok") {
            "ok" => ExecuteStatus::Ok,
            "error" => ExecuteStatus::Error,
            "aborted" => ExecuteStatus::Aborted,
            other => panic!("unknown status {other}"),
        },
        stdout: entry["stdout"].as_str().unwrap_or("").to_string(),
        stderr: entry["stderr"].as_str().unwrap_or("").to_string(),
        result: entry
            .get("result")
            .and_then(serde_json::Value::as_str)
            .map(str::to_string),
        duration_ms: entry.get("durationMs").and_then(serde_json::Value::as_u64),
        background_output: entry
            .get("backgroundOutput")
            .and_then(serde_json::Value::as_str)
            .map(str::to_string),
        ..ExecuteResult::default()
    };
    if let Some(error) = entry.get("error") {
        result.error = Some(KernelErrorInfo {
            ename: error["ename"].as_str().unwrap_or("").to_string(),
            evalue: error["evalue"].as_str().unwrap_or("").to_string(),
            traceback: error["traceback"].as_array().map_or_default(|lines| {
                lines
                    .iter()
                    .map(|l| l.as_str().unwrap_or("").to_string())
                    .collect()
            }),
        });
    }
    result.attachments = Vec::<KernelAttachment>::new();
    result.sent_agent_messages = entry["sentAgentMessages"]
        .as_array()
        .map_or_default(|rows| {
            rows.iter()
                .filter_map(crate::kernel::shared::parse_sent_agent_message)
                .collect()
        });
    result
}

#[tokio::test]
async fn golden_cell_result_group_matches_ts() {
    let corpus = corpus("kernel-cell");
    let mut checked = 0;
    for case in corpus["cases"].as_array().expect("cases array") {
        let name = case["name"].as_str().expect("name");
        let executions: Vec<ExecuteResult> = case["mockResults"]
            .as_array()
            .expect("mockResults")
            .iter()
            .map(mock_execution)
            .collect();
        let kernel = Arc::new(MockKernel {
            executions: Mutex::new(executions),
            exec_calls: AtomicUsize::new(0),
            next_index: AtomicUsize::new(0),
        });
        let provisioner = Arc::new(MockProvisioner {
            kernel: kernel.clone(),
            ensure_calls: AtomicUsize::new(0),
            kill_calls: AtomicUsize::new(0),
        });
        let options = KernelToolOptions {
            provisioner: provisioner.clone(),
            on_late_sent_agent_message: None,
            secret_masking: None,
            large_reads: None,
        };
        let result = execute_kernel_cell(
            &options,
            "call-1",
            case["code"].as_str().expect("code"),
            None,
            None,
            None,
            None,
        )
        .await;
        let recorded = &case["result"];
        match result {
            Ok(result) => {
                assert!(
                    recorded["ok"].as_bool().expect("ok"),
                    "kernel-cell/{name}: TS failed, Rust succeeded"
                );
                assert_eq!(
                    result.is_error,
                    recorded["isError"].as_bool().expect("isError"),
                    "kernel-cell/{name} isError"
                );
                let text = result.content[0].as_text().expect("text block");
                assert_eq!(
                    text,
                    recorded["outputText"].as_str().expect("outputText"),
                    "kernel-cell/{name} outputText"
                );
            }
            Err(err) => {
                assert!(
                    !recorded["ok"].as_bool().expect("ok"),
                    "kernel-cell/{name}: TS succeeded, Rust failed: {err}"
                );
                assert_eq!(
                    err.to_string(),
                    recorded["error"].as_str().expect("error"),
                    "kernel-cell/{name} error"
                );
            }
        }
        let calls = serde_json::json!({
            "ensure": provisioner.ensure_calls.load(Ordering::SeqCst),
            "execute": kernel.exec_calls.load(Ordering::SeqCst),
            "kill": provisioner.kill_calls.load(Ordering::SeqCst),
        });
        assert_json_eq(
            &calls,
            &case["provisionerCalls"].clone(),
            "kernel-cell/{name} calls",
        );
        checked += 1;
    }
    assert_eq!(checked, corpus["caseCount"].as_u64().expect("caseCount"));
}

/// Cell edits reach the result details as the edit tool's numbered diff text.
#[tokio::test]
async fn cell_details_carry_the_cell_edit_diffs() {
    let diff = |start_line| crate::kernel::shared::KernelDiffDisplay {
        path: "src/app.py".to_string(),
        old_str: "x = 1".to_string(),
        new_str: "x = 2".to_string(),
        start_line,
    };
    let result = ExecuteResult {
        diffs: vec![diff(Some(10)), diff(None)],
        ..ExecuteResult::default()
    };
    let options = KernelToolOptions {
        provisioner: Arc::new(MockProvisioner {
            kernel: Arc::new(MockKernel {
                executions: Mutex::new(vec![result]),
                exec_calls: AtomicUsize::new(0),
                next_index: AtomicUsize::new(0),
            }),
            ensure_calls: AtomicUsize::new(0),
            kill_calls: AtomicUsize::new(0),
        }),
        on_late_sent_agent_message: None,
        secret_masking: None,
        large_reads: None,
    };
    let result = execute_kernel_cell(&options, "call-1", "edit()", None, None, None, None)
        .await
        .expect("cell executes");
    assert_eq!(
        result.details.expect("details")["diffs"],
        serde_json::json!([
            { "path": "src/app.py", "diff": "-10 x = 1\n+10 x = 2" },
            { "path": "src/app.py", "diff": "-1 x = 1\n+1 x = 2" },
        ])
    );
}

/// Every result the kernel writes names its dialect, however the cell ended:
/// a Scheme cell's result without it is from before the kernel spoke R6RS.
#[tokio::test]
async fn every_cell_result_names_the_r6rs_dialect() {
    let executions = vec![
        ExecuteResult::default(),
        ExecuteResult {
            status: ExecuteStatus::Error,
            ..ExecuteResult::default()
        },
        ExecuteResult {
            status: ExecuteStatus::Aborted,
            ..ExecuteResult::default()
        },
        ExecuteResult {
            backgrounded_cell: Some("cell-1".to_string()),
            ..ExecuteResult::default()
        },
    ];
    let count = executions.len();
    let options = KernelToolOptions {
        provisioner: Arc::new(MockProvisioner {
            kernel: Arc::new(MockKernel {
                executions: Mutex::new(executions),
                exec_calls: AtomicUsize::new(0),
                next_index: AtomicUsize::new(0),
            }),
            ensure_calls: AtomicUsize::new(0),
            kill_calls: AtomicUsize::new(0),
        }),
        on_late_sent_agent_message: None,
        secret_masking: None,
        large_reads: None,
    };
    let mut details = Vec::new();
    for _ in 0..count {
        let result = execute_kernel_cell(&options, "call-1", "1", None, None, None, None)
            .await
            .expect("cell executes");
        details.push(result.details.expect("details"));
    }
    assert_eq!(
        details,
        vec![
            serde_json::json!({ "status": "ok", "dialect": "r6rs" }),
            serde_json::json!({ "status": "error", "dialect": "r6rs" }),
            serde_json::json!({ "status": "aborted", "dialect": "r6rs" }),
            serde_json::json!({ "status": "backgrounded", "dialect": "r6rs",
                "backgroundCell": "cell-1" }),
        ]
    );
}
