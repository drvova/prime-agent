//! Fan-outs through a real session kernel, with handlers that hold their
//! replies until the test lets them go.

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use serde_json::{json, Value};

use crate::kernel::scheme::{SchemeKernelOptions, SchemeKernelProvisioner};
use crate::kernel::shared::{
    host_handler, ConcurrencyFact, HostRequestHandlers, HostRequestPayload,
};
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

async fn kernel(
    handlers: HostRequestHandlers,
    host_concurrency: Option<u32>,
    on_concurrency: Option<crate::kernel::shared::ConcurrencyObserver>,
) -> Box<dyn KernelExecutor> {
    SchemeKernelProvisioner::with_options(SchemeKernelOptions {
        host_handlers: handlers,
        cwd: "/".into(),
        host_request_seam: true,
        host_concurrency,
        on_concurrency,
        ..SchemeKernelOptions::default()
    })
    .ensure(None, None)
    .await
    .unwrap()
}

async fn run(kernel: &dyn KernelExecutor, code: &str) -> ExecuteResult {
    tokio::time::timeout(PATIENCE, kernel.execute(code, options(None)))
        .await
        .expect("the cell ended")
        .unwrap()
}

/// What a cell answered, for whole-value comparison.
fn answer(result: ExecuteResult) -> (ExecuteStatus, String, Option<String>, Option<String>) {
    (
        result.status,
        result.stdout,
        result.result,
        result.error.map(|error| error.evalue),
    )
}

/// `gate.meet`: answers `{"index": i}` only once `count` requests are in
/// flight together, so a fan-out that sent them one after another never
/// gets an answer (and fails after `PATIENCE`).
fn meeting(count: usize) -> HostRequestHandlers {
    let barrier = Arc::new(tokio::sync::Barrier::new(count));
    let mut handlers = HostRequestHandlers::new();
    handlers.register(
        "gate.meet",
        host_handler(move |payload: HostRequestPayload| {
            let barrier = Arc::clone(&barrier);
            async move {
                tokio::time::timeout(PATIENCE, barrier.wait())
                    .await
                    .map_err(|_| anyhow::anyhow!("the requests were not in flight together"))?;
                Ok(json!(payload.data["index"]))
            }
        }),
    );
    handlers
}

/// The requests of a fan-out are in flight together, and its results and
/// output come back in the items' order.
#[tokio::test(flavor = "multi_thread")]
async fn a_fan_outs_requests_are_in_flight_together_and_come_back_in_order() {
    let kernel = kernel(meeting(4), None, None).await;
    let result = run(
        kernel.as_ref(),
        r#"(par-map (lambda (i)
                      (let ([got (test-host-request "gate.meet" (list (cons 'index i)))])
                        (display i)
                        (* 10 got)))
                    '(0 1 2 3))"#,
    )
    .await;
    assert_eq!(
        answer(result),
        (
            ExecuteStatus::Ok,
            "0123".to_string(),
            Some("(0.0 10.0 20.0 30.0)".to_string()),
            None
        )
    );
}

/// `kernelHostConcurrency` bounds the requests one fan-out has in flight.
#[tokio::test(flavor = "multi_thread")]
async fn a_fan_out_keeps_at_most_the_settings_requests_in_flight() {
    let in_flight = Arc::new(AtomicUsize::new(0));
    let most = Arc::new(AtomicUsize::new(0));
    let mut handlers = HostRequestHandlers::new();
    let (counting, peak) = (Arc::clone(&in_flight), Arc::clone(&most));
    handlers.register(
        "gate.count",
        host_handler(move |_payload: HostRequestPayload| {
            let (in_flight, most) = (Arc::clone(&counting), Arc::clone(&peak));
            async move {
                let now = in_flight.fetch_add(1, Ordering::SeqCst) + 1;
                most.fetch_max(now, Ordering::SeqCst);
                tokio::time::sleep(Duration::from_millis(30)).await;
                in_flight.fetch_sub(1, Ordering::SeqCst);
                Ok(Value::Null)
            }
        }),
    );
    let kernel = kernel(handlers, Some(2), None).await;
    let result = run(
        kernel.as_ref(),
        r#"(length (par-map (lambda (i) (test-host-request "gate.count" '())) (iota 7)))"#,
    )
    .await;
    assert_eq!(
        (answer(result), most.load(Ordering::SeqCst)),
        (
            (
                ExecuteStatus::Ok,
                String::new(),
                Some("7".to_string()),
                None
            ),
            2
        )
    );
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

/// Handlers for the failure tests: `gate.fail` raises, `gate.ok` answers
/// once `gate.fail` was asked, and `gate.hang` never answers, reporting
/// through `hung` that its future was dropped.
fn failing(hung: tokio::sync::oneshot::Sender<()>) -> HostRequestHandlers {
    let failed = Arc::new(tokio::sync::Notify::new());
    let hung = Arc::new(Mutex::new(Some(hung)));
    let mut handlers = HostRequestHandlers::new();
    let failing = Arc::clone(&failed);
    handlers.register(
        "gate.fail",
        host_handler(move |_payload: HostRequestPayload| {
            failing.notify_waiters();
            failing.notify_one();
            async move { Err(anyhow::anyhow!("gate.fail: the second item failed")) }
        }),
    );
    handlers.register(
        "gate.ok",
        host_handler(move |payload: HostRequestPayload| {
            let failed = Arc::clone(&failed);
            async move {
                failed.notified().await;
                Ok(payload.data["index"].clone())
            }
        }),
    );
    handlers.register(
        "gate.hang",
        host_handler(move |_payload: HostRequestPayload| {
            let guard = Dropped(hung.lock().unwrap().take());
            async move {
                let _guard = guard;
                std::future::pending::<anyhow::Result<Value>>().await
            }
        }),
    );
    handlers
}

/// The items' calls: the first answers after the second failed, the second
/// fails, the third never answers.
const FAILING_ITEMS: &str = r#"(lambda (i)
                                 (display i)
                                 (test-host-request
                                   (list-ref '("gate.ok" "gate.fail" "gate.hang") i)
                                   (list (cons 'index i))))"#;

/// The first item in order that fails stops the items after it (the third's
/// request is withdrawn: its handler is dropped) while those before it run
/// on, and its error is raised once they ended.
#[tokio::test(flavor = "multi_thread")]
async fn the_first_failure_in_order_stops_the_items_after_it_and_is_raised() {
    let (hung, was_dropped) = tokio::sync::oneshot::channel();
    let kernel = kernel(failing(hung), None, None).await;
    let result = run(
        kernel.as_ref(),
        &format!("(par-map {FAILING_ITEMS} '(0 1 2))"),
    )
    .await;
    let dropped = tokio::time::timeout(PATIENCE, was_dropped).await;
    assert_eq!(
        (answer(result), dropped.is_ok_and(|dropped| dropped.is_ok())),
        (
            (
                ExecuteStatus::Error,
                "012".to_string(),
                None,
                Some("Exception in gate.fail: the second item failed".to_string())
            ),
            true
        )
    );
}

/// A failure that withdraws every request in flight hands the freed slots
/// to the items before it still waiting for one, so they run to their end.
/// With one request in flight at a time: item 1's reply lets item 2's
/// request out while item 0 waits for a slot for its second; item 1 then
/// fails and withdraws item 2's, and item 0 must still send and finish.
#[tokio::test(flavor = "multi_thread")]
async fn a_failure_hands_the_slots_it_frees_to_the_items_before_it() {
    let mut handlers = HostRequestHandlers::new();
    handlers.register(
        "gate.echo",
        host_handler(
            |payload: HostRequestPayload| async move { Ok(payload.data["index"].clone()) },
        ),
    );
    let kernel = kernel(handlers, Some(1), None).await;
    let result = run(
        kernel.as_ref(),
        r#"(define (echo i) (test-host-request "gate.echo" (list (cons 'index i))))
           (par (lambda () (echo 0) (echo 0) (display "done") 0)
                (lambda () (echo 1) (car 1))
                (lambda () (echo 2) 2))"#,
    )
    .await;
    assert_eq!(
        answer(result),
        (
            ExecuteStatus::Error,
            "done".to_string(),
            None,
            Some("Exception in car: 1 is not a pair".to_string())
        )
    );
}

/// `settle: #t` runs every item and returns each one's outcome.
#[tokio::test(flavor = "multi_thread")]
async fn settle_returns_each_items_outcome() {
    let (hung, _was_dropped) = tokio::sync::oneshot::channel();
    let kernel = kernel(failing(hung), None, None).await;
    let result = run(
        kernel.as_ref(),
        &format!(
            "(par-map {} '(0 1) settle: #t)",
            FAILING_ITEMS.replace("(display i)", "")
        ),
    )
    .await;
    assert_eq!(
        answer(result),
        (
            ExecuteStatus::Ok,
            String::new(),
            Some(
                r#"(((ok . #t) (value . 0.0)) ((ok . #f) (error . "Exception in gate.fail: the second item failed")))"#
                    .to_string()
            ),
            None
        )
    );
}

/// A task's dynamic extent is left at each park and entered again as it
/// resumes: its `dynamic-wind` thunks run each time, and its `guard` and
/// `parameterize` are its own again, whatever the other tasks set meanwhile.
#[tokio::test(flavor = "multi_thread")]
async fn a_tasks_guard_dynamic_wind_and_parameters_hold_across_its_parks() {
    let kernel = kernel(meeting(2), None, None).await;
    let result = run(
        kernel.as_ref(),
        r#"(define entered (vector 0 0))
           (define left (vector 0 0))
           (define (bump! counts i) (vector-set! counts i (+ 1 (vector-ref counts i))))
           (define depth (make-parameter 'top))
           (define (task i)
             (guard (e [#t (list 'caught i (condition-irritants e))])
               (parameterize ([depth i])
                 (dynamic-wind
                   (lambda () (bump! entered i))
                   (lambda ()
                     (test-host-request "gate.meet" (list (cons 'index i)))
                     (error 'task "failed" (depth)))
                   (lambda () (bump! left i))))))
           (list (par (lambda () (task 0)) (lambda () (task 1))) entered left (depth))"#,
    )
    .await;
    assert_eq!(
        answer(result),
        (
            ExecuteStatus::Ok,
            String::new(),
            Some("(((caught 0 (0)) (caught 1 (1))) #(2 2) #(2 2) top)".to_string()),
            None
        )
    );
}

/// Counts its drops: a handler's future observed its end.
struct Counted(Arc<AtomicUsize>);

impl Drop for Counted {
    fn drop(&mut self) {
        self.0.fetch_add(1, Ordering::SeqCst);
    }
}

/// A cell stopped inside a fan-out leaves the engine within the stuck-cell
/// grace, every parked request's handler observes the stop, and the next
/// cell's request runs outside the dead fan-out.
#[tokio::test(flavor = "multi_thread")]
async fn a_cell_stopped_inside_a_fan_out_leaves_and_the_next_cell_starts_outside_it() {
    let (started, mut was_started) = tokio::sync::mpsc::unbounded_channel();
    let dropped = Arc::new(AtomicUsize::new(0));
    let mut handlers = HostRequestHandlers::new();
    let counting = Arc::clone(&dropped);
    handlers.register(
        "gate.hang",
        host_handler(move |_payload: HostRequestPayload| {
            let started = started.clone();
            let guard = Counted(Arc::clone(&counting));
            async move {
                let _guard = guard;
                let _ = started.send(());
                std::future::pending::<anyhow::Result<Value>>().await
            }
        }),
    );
    handlers.register(
        "gate.echo",
        host_handler(|payload: HostRequestPayload| async move { Ok(payload.data["v"].clone()) }),
    );
    let kernel = kernel(handlers, None, None).await;
    let signal = AbortSignal::new();
    let abort = signal.clone();
    let aborting = tokio::spawn(async move {
        was_started.recv().await.unwrap();
        was_started.recv().await.unwrap();
        abort.cancel();
    });
    let stopped = tokio::time::timeout(
        crate::kernel::scheme::cell::STUCK_CELL_GRACE,
        kernel.execute(
            r#"(par-map (lambda (i) (test-host-request "gate.hang" '())) '(0 1))"#,
            options(Some(signal)),
        ),
    )
    .await
    .expect("the stopped cell left the engine within the grace")
    .unwrap();
    aborting.await.unwrap();
    let both_dropped = tokio::time::timeout(PATIENCE, async {
        while dropped.load(Ordering::SeqCst) < 2 {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await;
    let after = run(
        kernel.as_ref(),
        r#"(test-host-request "gate.echo" '((v . 7)))"#,
    )
    .await;
    assert_eq!(
        (stopped.status, both_dropped.is_ok(), answer(after)),
        (
            ExecuteStatus::Aborted,
            true,
            (
                ExecuteStatus::Ok,
                String::new(),
                Some("7.0".to_string()),
                None
            )
        )
    );
}

/// Each fan-out is reported once with its counts.
#[tokio::test(flavor = "multi_thread")]
async fn each_fan_out_is_reported_with_its_counts() {
    let facts = Arc::new(Mutex::new(Vec::new()));
    let heard = Arc::clone(&facts);
    let kernel = kernel(
        meeting(3),
        None,
        Some(Arc::new(move |fact| heard.lock().unwrap().push(fact))),
    )
    .await;
    run(
        kernel.as_ref(),
        r#"(par-map (lambda (i) (test-host-request "gate.meet" (list (cons 'index i)))) '(0 1 2))"#,
    )
    .await;
    assert_eq!(
        facts.lock().unwrap().clone(),
        vec![ConcurrencyFact::FanOut {
            tasks: 3,
            overlapped: 2,
            failed: false,
            automatic: false,
            stopped: 0,
        }]
    );
}

/// The cell's result card lists each fan-out it ran, with each task's
/// status and time: a task that waited on the host took at least its wait,
/// the failing one is `error`, and one its failure stopped before it ran is
/// `stopped`, with no time.
#[tokio::test(flavor = "multi_thread")]
async fn the_result_card_lists_each_fan_out_with_its_tasks() {
    const WAIT_MS: u64 = 50;
    let mut handlers = HostRequestHandlers::new();
    handlers.register(
        "gate.slow",
        host_handler(|_payload: HostRequestPayload| async {
            tokio::time::sleep(Duration::from_millis(WAIT_MS)).await;
            Ok(json!(1))
        }),
    );
    let kernel = kernel(handlers, None, None).await;
    let result = run(
        kernel.as_ref(),
        r#"(guard (e [#t 'caught])
             (par-map (lambda (i)
                        (if (= i 1) (error 'task "boom") (test-host-request "gate.slow" '())))
                      '(0 1 2)))
           (par (lambda () 1))"#,
    )
    .await;
    let waited = result.fan_outs[0]["tasks"][0]["durationMs"]
        .as_u64()
        .is_some_and(|ms| ms >= WAIT_MS);
    let shape: Vec<Value> = result
        .fan_outs
        .iter()
        .map(|fan_out| {
            json!({
                "kind": fan_out["kind"],
                "count": fan_out["count"],
                "statuses": fan_out["tasks"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|task| task["status"].clone())
                    .collect::<Vec<_>>(),
            })
        })
        .collect();
    assert_eq!(
        (
            shape,
            waited,
            result.fan_outs[0]["tasks"][2]["durationMs"].clone()
        ),
        (
            vec![
                json!({ "kind": "par-map", "count": 3, "statuses": ["ok", "error", "stopped"] }),
                json!({ "kind": "par", "count": 1, "statuses": ["ok"] }),
            ],
            true,
            json!(0),
        )
    );
}

/// `web.read` answering whether `marker` exists, once `count` reads are in
/// flight together (a read that waits alone for the others answers after
/// `ALONE` instead), counting the most in flight at once.
fn reads(count: usize, marker: std::path::PathBuf, most: Arc<AtomicUsize>) -> HostRequestHandlers {
    /// How long a read waits for the others before it answers alone.
    const ALONE: Duration = Duration::from_millis(300);
    let in_flight = Arc::new(AtomicUsize::new(0));
    let met = Arc::new(tokio::sync::Notify::new());
    let mut handlers = HostRequestHandlers::new();
    handlers.register(
        "web.read",
        host_handler(move |_payload: HostRequestPayload| {
            let (in_flight, most, met, marker) = (
                Arc::clone(&in_flight),
                Arc::clone(&most),
                Arc::clone(&met),
                marker.clone(),
            );
            async move {
                let now = in_flight.fetch_add(1, Ordering::SeqCst) + 1;
                most.fetch_max(now, Ordering::SeqCst);
                if now == count {
                    met.notify_waiters();
                } else {
                    let _ = tokio::time::timeout(ALONE, met.notified()).await;
                }
                in_flight.fetch_sub(1, Ordering::SeqCst);
                Ok(json!(marker.exists()))
            }
        }),
    );
    handlers
}

async fn kernel_in(
    dir: &std::path::Path,
    handlers: HostRequestHandlers,
) -> Box<dyn KernelExecutor> {
    SchemeKernelProvisioner::with_options(SchemeKernelOptions {
        host_handlers: handlers,
        cwd: dir.to_path_buf(),
        host_request_seam: true,
        ..SchemeKernelOptions::default()
    })
    .ensure(None, None)
    .await
    .unwrap()
}

/// A `map` of a read-only host function overlaps its calls on its own, and
/// a write between two such maps is a barrier: the reads before it ran
/// before it, the reads after it see it.
#[tokio::test(flavor = "multi_thread")]
async fn a_map_of_web_read_overlaps_its_reads_and_a_write_is_a_barrier() {
    let dir = tempfile::tempdir().unwrap();
    let most = Arc::new(AtomicUsize::new(0));
    let kernel = kernel_in(
        dir.path(),
        reads(3, dir.path().join("written.txt"), Arc::clone(&most)),
    )
    .await;
    let result = run(
        kernel.as_ref(),
        r#"(define before (map web-read '("https://a.test" "https://b.test" "https://c.test")))
           (fs-write "written.txt" "now")
           (list before (map web-read '("https://a.test" "https://b.test" "https://c.test")))"#,
    )
    .await;
    assert_eq!(
        (answer(result), most.load(Ordering::SeqCst)),
        (
            (
                ExecuteStatus::Ok,
                String::new(),
                Some("((#f #f #f) (#t #t #t))".to_string()),
                None
            ),
            3
        )
    );
}

/// A `lambda` that calls a read-only host function is not one: its `map`
/// runs item by item, as the lambda could write.
#[tokio::test(flavor = "multi_thread")]
async fn a_map_of_a_lambda_runs_item_by_item() {
    let dir = tempfile::tempdir().unwrap();
    let most = Arc::new(AtomicUsize::new(0));
    let kernel = kernel_in(
        dir.path(),
        reads(2, dir.path().join("never.txt"), Arc::clone(&most)),
    )
    .await;
    let result = run(
        kernel.as_ref(),
        r#"(map (lambda (url) (web-read url)) '("https://a.test" "https://b.test"))"#,
    )
    .await;
    assert_eq!(
        (answer(result), most.load(Ordering::SeqCst)),
        (
            (
                ExecuteStatus::Ok,
                String::new(),
                Some("(#f #f)".to_string()),
                None
            ),
            1
        )
    );
}

/// `rlm-query` is one of the read-only host functions: a `map` of it asks
/// its questions together.
#[tokio::test(flavor = "multi_thread")]
async fn a_map_of_rlm_query_asks_its_questions_together() {
    let barrier = Arc::new(tokio::sync::Barrier::new(3));
    let mut handlers = HostRequestHandlers::new();
    handlers.register(
        "rlm.query",
        host_handler(move |payload: HostRequestPayload| {
            let barrier = Arc::clone(&barrier);
            async move {
                tokio::time::timeout(PATIENCE, barrier.wait())
                    .await
                    .map_err(|_| anyhow::anyhow!("the queries were not in flight together"))?;
                Ok(json!({ "text": format!("answer to {}", payload.data["prompt"].as_str().unwrap_or_default()) }))
            }
        }),
    );
    let kernel = kernel(handlers, None, None).await;
    let result = run(kernel.as_ref(), r#"(map rlm-query '("a" "b" "c"))"#).await;
    assert_eq!(
        answer(result),
        (
            ExecuteStatus::Ok,
            String::new(),
            Some(r#"("answer to a" "answer to b" "answer to c")"#.to_string()),
            None
        )
    );
}
