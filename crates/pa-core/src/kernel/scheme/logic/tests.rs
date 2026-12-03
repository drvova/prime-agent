//! miniKanren through a real session kernel.

use std::sync::{Arc, Mutex};

use serde_json::{json, Value};

use crate::kernel::scheme::SchemeKernelProvisioner;
use crate::kernel::shared::{host_handler, HostRequestHandlers, HostRequestPayload};
use crate::tools::kernel_cell::{
    ExecuteStatus, KernelExecuteOptions, KernelExecutor, KernelProvisioner,
};
use crate::tools::tool_definition::AbortSignal;

const NO_OPTIONS: KernelExecuteOptions<'static> = KernelExecuteOptions {
    signal: None,
    timeout_ms: None,
    on_stream: None,
    on_late_sent_agent_message: None,
    tool_call_id: None,
};

/// What each cell answered: its result, or its error.
async fn answers(kernel: &dyn KernelExecutor, cells: &[&str]) -> Vec<Result<String, String>> {
    let mut answers = Vec::new();
    for cell in cells {
        let result = kernel.execute(cell, NO_OPTIONS).await.unwrap();
        answers.push(match result.error {
            Some(error) => Err(error.evalue),
            None => Ok(result.result.unwrap_or_default()),
        });
    }
    answers
}

/// The classic relations answer as miniKanren's do: `mk-appendo` run
/// backwards splits a list every way, `mk-run` bounds an endless search,
/// fresh variables and disequalities are reified, and a small puzzle has its
/// one solution. Each run reports its count and its answers' to the host.
#[tokio::test(flavor = "multi_thread")]
async fn classic_relations_answer_as_minikanren_does() {
    let counted = Arc::new(Mutex::new(Vec::new()));
    let mut handlers = HostRequestHandlers::new();
    let noted = Arc::clone(&counted);
    handlers.register(
        "logic.used",
        host_handler(move |payload: HostRequestPayload| {
            noted
                .lock()
                .unwrap()
                .push((payload.data["fact"].clone(), payload.data["count"].clone()));
            async move { Ok(json!({})) }
        }),
    );
    let kernel = SchemeKernelProvisioner::new(handlers, "/")
        .ensure(None, None)
        .await
        .unwrap();
    let answered = answers(
        kernel.as_ref(),
        &[
            "(mk-run* (lambda (front back) (mk-appendo front back '(1 2 3))))",
            "(mk-run 3 (lambda (q) (mk-membero 'a q)))",
            "(mk-run* (lambda (q) (mk-fresh (lambda (a b) (mk-== q (list a b 'c))))))",
            "(mk-run* (lambda (q) (list (mk-membero q '(1 2 3)) (mk-=/= q 2))))",
            "(mk-run* (lambda (q) (mk-=/= q 1)))",
            "(define pets '(cat dog fish))
             (mk-run* (lambda (alice bob carol)
               (list (mk-membero alice pets) (mk-membero bob pets) (mk-membero carol pets)
                     (mk-=/= alice bob) (mk-=/= alice carol) (mk-=/= bob carol)
                     (mk-=/= alice 'cat) (mk-== bob 'dog))))",
        ],
    )
    .await;
    let run = |answers: u64| {
        [
            (json!("run"), json!(1)),
            (json!("answer"), Value::from(answers)),
        ]
    };
    assert_eq!(
        (answered, counted.lock().unwrap().clone()),
        (
            vec![
                Ok("((() (1 2 3)) ((1) (2 3)) ((1 2) (3)) ((1 2 3) ()))".to_string()),
                Ok("((a . _.0) (_.0 . (a . _.1)) (_.0 . (_.1 . (a . _.2))))".to_string()),
                Ok("((_.0 _.1 c))".to_string()),
                Ok("(1 3)".to_string()),
                Ok("((_.0 (=/= ((_.0 1)))))".to_string()),
                Ok("((fish dog cat))".to_string()),
            ],
            [run(4), run(3), run(1), run(2), run(1), run(1)].concat()
        )
    );
}

/// A search that never ends is stopped with its cell, at a timer slice like
/// any other Scheme, and the kernel answers the next run.
#[tokio::test(flavor = "multi_thread")]
async fn a_runaway_search_is_stopped_with_its_cell() {
    let kernel = SchemeKernelProvisioner::new(HostRequestHandlers::new(), "/")
        .ensure(None, None)
        .await
        .unwrap();
    let signal = AbortSignal::new();
    let abort = signal.clone();
    // Aborted once the cell's line has reached its stream: the search has
    // started by then, however slow the machine is.
    let printed = Mutex::new(String::new());
    let on_stream = move |text: &str, _stream: &'static str| {
        let mut printed = printed.lock().unwrap();
        printed.push_str(text);
        if printed.ends_with('\n') {
            abort.cancel();
        }
    };
    let aborted = kernel
        .execute(
            "(define (nevero) (mk-fresh (lambda () (nevero))))
             (displayln \"searching\")
             (mk-run 1 (lambda (q) (nevero)))",
            KernelExecuteOptions {
                signal: Some(signal),
                on_stream: Some(&on_stream),
                ..NO_OPTIONS
            },
        )
        .await
        .unwrap();
    let after = answers(
        kernel.as_ref(),
        &["(mk-run* (lambda (q) (mk-membero q '(1 2))))"],
    )
    .await;
    assert_eq!(
        ((aborted.status, aborted.stdout), after),
        (
            (ExecuteStatus::Aborted, "searching\n".to_string()),
            vec![Ok("(1 2)".to_string())]
        )
    );
}
