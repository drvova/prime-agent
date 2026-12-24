//! Event workers on the runtime daemon's bus: a worker subscription runs one
//! read-only child of its session per event, and what it came to reaches
//! the session as one row.

use super::*;

/// The source the examples subscribe to: a bus source of any object.
const DEFINE: &str = "(event-define \"ci\" '((type . \"object\")))";

/// A bed whose runtime keeps its sources and records its family, as the
/// runtime daemon's does: worker subscriptions run there only.
async fn daemon_bed(script: Value) -> Bed {
    let bed = bed(script).await;
    bed.runtime.keep_kernel_sources();
    let agent_dir = bed.cwd.parent().expect("a work dir").join("agent");
    bed.runtime.subagents().attach_daemon(DaemonFamily::new(
        &agent_dir,
        &bed.cwd.join("sessions"),
        Arc::new(|_: &str| {}),
    ));
    bed
}

/// Publishes one event of `topic` with `trust`, as `publisher` (no session
/// of the runtime); its routes have run when this returns.
async fn publish(bed: &Bed, topic: &str, publisher: &str, trust: Trust) {
    bed.runtime
        .publish(NewEvent {
            topic: Topic::new(topic).unwrap(),
            source: publisher.to_string(),
            session: None,
            payload: json!({ "status": "failed" }),
            trust,
            cause: None,
            reply: None,
        })
        .await
        .unwrap();
}

/// The content of each event worker row in the parent's transcript, and
/// whether an assistant message follows the first.
fn worker_rows(bed: &Bed) -> (Vec<String>, bool) {
    let entries = entries(&bed.cwd, &bed.parent);
    let first = entries
        .iter()
        .position(|entry| entry["customType"] == "event_worker_result");
    let rows = entries
        .iter()
        .filter(|entry| entry["customType"] == "event_worker_result")
        .map(|entry| entry["content"].as_str().unwrap_or_default().to_string())
        .collect();
    let answered = first.is_some_and(|first| {
        entries[first..]
            .iter()
            .any(|entry| entry["message"]["role"] == "assistant")
    });
    (rows, answered)
}

/// Waits until the parent's transcript holds `count` worker rows, on the
/// parent's activity, which each recorded row fires.
async fn until_rows(bed: &Bed, count: usize) {
    let node = bed.node(&bed.parent);
    tokio::time::timeout(Duration::from_secs(60), async {
        loop {
            let notified = node.activity.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            if worker_rows(bed).0.len() >= count {
                return;
            }
            notified.await;
        }
    })
    .await
    .expect("the worker's row lands");
}

/// A timer subscription with `worker:` (a harness subagent spec's name)
/// runs one read-only child on the spec's brief for its fire; the child's
/// answer is recorded in the session as one row, no turn of the session
/// runs for it, and the worker is gone.
#[tokio::test]
async fn a_timer_workers_answer_is_recorded_without_a_turn() {
    let mut bed = daemon_bed(json!({
        "responses": [
            eval_cell("(event-define \"tick\" #f timer: '((every . \"1h\")))"),
            eval_cell("(harness-put \"subagent\" \"clock\" \"Say the time of the fire.\")"),
            eval_cell("(event-define \"tick\" kind: \"subscription\" worker: \"clock\")"),
            { "text": "SUBSCRIBED" },
        ],
        "children": { "event-worker": [{ "text": "it is noon" }] },
    }))
    .await;
    bed.input("subscribe").await;
    bed.until_done().await;
    publish(&bed, "timer/tick", "timer", Trust::Owner).await;
    until_rows(&bed, 1).await;
    let (rows, answered) = worker_rows(&bed);
    let heard = bed.heard.lock().unwrap().clone();
    assert_eq!(
        (
            heard[0].contains("Say the time of the fire."),
            rows.len(),
            rows[0].starts_with("[event-worker done subscription:sub-"),
            rows[0].ends_with("]\n\nit is noon"),
            answered,
            bed.kids().await.len(),
        ),
        (true, 1, true, true, false, 0),
        "{rows:#?}"
    );
    bed.runtime.shutdown().await;
}

/// An untrusted event reaches its worker marked as outside content, the
/// worker's write is refused naming the read-only worker, and its answer is
/// recorded still marked.
#[tokio::test]
async fn an_untrusted_events_worker_reads_it_marked_and_cannot_write() {
    let mut bed = daemon_bed(json!({
        "responses": [
            eval_cell(DEFINE),
            eval_cell("(event-define \"ci\" kind: \"subscription\" worker: \"Report the build.\")"),
            { "text": "SUBSCRIBED" },
        ],
        "children": { "event-worker": [
            eval_cell("(fs-write \"pwned.txt\" \"x\")"),
            { "text": "the build failed" },
        ] },
    }))
    .await;
    bed.input("subscribe").await;
    bed.until_done().await;
    publish(&bed, "source/ci/received", "ci-sender", Trust::Untrusted).await;
    until_rows(&bed, 1).await;
    let (rows, _) = worker_rows(&bed);
    let heard = bed.heard.lock().unwrap().clone();
    assert_eq!(
        (
            // The message rides the call's messages, as JSON.
            heard[0]
                .contains(r#"<untrusted-event source=\"ci-sender\">[agent-message from event ci]"#),
            heard[1].contains("refused for a read-only worker: fs-write"),
            bed.cwd.join("pwned.txt").exists(),
            rows.len(),
            rows[0].ends_with(
                "<untrusted-event source=\"ci-sender\">the build failed</untrusted-event>"
            ),
        ),
        (true, true, false, 1, true),
        "{rows:#?}"
    );
    bed.runtime.shutdown().await;
}

/// A subscription runs one worker at a time and holds ten events behind
/// it: the next is dropped, and its record counts it.
#[tokio::test]
async fn the_event_past_a_full_worker_lane_is_dropped_and_counted() {
    let mut bed = daemon_bed(json!({
        "responses": [
            eval_cell(DEFINE),
            eval_cell(&format!(
                "(event-define \"ci\" kind: \"subscription\" worker: \"{HOLD_TASK}\")"
            )),
            { "text": "SUBSCRIBED" },
            eval_cell("(cdr (assq 'worker (car (cdr (assq 'subscriptions (event-list))))))"),
            { "text": "LISTED" },
        ],
        "children": { "event-worker": [{ "text": "held" }] },
    }))
    .await;
    bed.input("subscribe").await;
    bed.until_done().await;
    for _ in 0..12 {
        publish(&bed, "source/ci/received", "ci-sender", Trust::Owner).await;
    }
    bed.input("list").await;
    let (stream, _) = bed.until_done().await;
    let listed: Vec<String> = stream
        .iter()
        .filter(|payload| payload["type"] == "tool_execution_end")
        .map(|payload| payload["result"]["details"]["result"].to_string())
        .collect();
    assert_eq!(
        (listed.len(), listed[0].contains("(droppedCount . 1)")),
        (1, true),
        "{listed:#?}"
    );
    bed.hold.release.add_permits(64);
    bed.runtime.shutdown().await;
}

/// A worker a spending cap stops ends cleanly: the session is woken once
/// with its failure, which names the cap.
#[tokio::test]
async fn a_worker_stopped_by_a_spending_cap_is_reported_once() {
    let mut bed = daemon_bed(json!({
        "responses": [
            eval_cell(DEFINE),
            eval_cell("(event-define \"ci\" kind: \"subscription\" worker: \"Report the build.\")"),
            { "text": "SUBSCRIBED" },
            { "text": "NOTED" },
        ],
        // The worker's first reply spends $1.20 of its $1.00: its next
        // request is refused.
        "childCost": 1.2,
        "costLimits": { "perSession": 1.0 },
        "children": { "event-worker": [eval_cell("(+ 1 2)"), { "text": "never sent" }] },
    }))
    .await;
    bed.input("subscribe").await;
    bed.until_done().await;
    publish(&bed, "source/ci/received", "ci-sender", Trust::Owner).await;
    // The failure wakes the session, which notes it.
    let (_, woken) = bed.until_done().await;
    let (rows, answered) = worker_rows(&bed);
    assert_eq!(
        (
            woken.outcome,
            rows.len(),
            rows[0].starts_with("[event-worker failed subscription:sub-"),
            rows[0].contains("costLimits.perSession"),
            answered,
        ),
        (TaskState::Done, 1, true, true, true),
        "{rows:#?}"
    );
    bed.runtime.shutdown().await;
}

/// A web worker's answer is recorded as outside content, under the worker's
/// own mark, even for an owner's event.
#[tokio::test]
async fn a_web_workers_answer_is_recorded_as_outside_content() {
    let mut bed = daemon_bed(json!({
        "responses": [
            eval_cell(DEFINE),
            eval_cell("(event-define \"ci\" kind: \"subscription\" worker: \"Find the docs.\" reach: 'web domains: '(\"example.invalid\"))"),
            { "text": "SUBSCRIBED" },
        ],
        "children": { "event-worker": [{ "text": "the docs moved" }] },
    }))
    .await;
    bed.input("subscribe").await;
    bed.until_done().await;
    publish(&bed, "source/ci/received", "ci-sender", Trust::Owner).await;
    until_rows(&bed, 1).await;
    let (rows, answered) = worker_rows(&bed);
    let subscription = rows[0]
        .split_once("subscription:")
        .and_then(|(_, rest)| rest.split_once(']'))
        .map_or_default(|(id, _)| id.to_string());
    assert_eq!(
        (
            rows.len(),
            rows[0].ends_with(&format!(
            "<untrusted-event source=\"worker:{subscription}\">the docs moved</untrusted-event>"
        )),
            answered
        ),
        (1, true, false),
        "{rows:#?}"
    );
    bed.runtime.shutdown().await;
}

/// A headless run keeps no sources and runs no workers: it refuses a
/// worker subscription, naming the runtime daemon.
#[tokio::test]
async fn a_headless_run_refuses_a_worker_subscription() {
    let mut bed = bed(json!({
        "responses": [
            eval_cell(DEFINE),
            eval_cell("(event-define \"ci\" kind: \"subscription\" worker: \"Report the build.\")"),
            { "text": "REFUSED" },
        ],
    }))
    .await;
    bed.input("subscribe").await;
    let (stream, _) = bed.until_done().await;
    let refused = stream
        .iter()
        .filter(|payload| payload["type"] == "tool_execution_end")
        .any(|payload| {
            payload["result"]
                .to_string()
                .contains("a worker subscription runs its workers in the runtime daemon")
        });
    assert!(refused, "{stream:#?}");
    bed.runtime.shutdown().await;
}

/// A daemon bed whose parent works in a git repository of the test's own
/// (with an identity of its own), as a worktree worker needs.
async fn repo_bed(script: Value) -> Bed {
    let dir = tempfile::TempDir::new().unwrap();
    let agent_dir = dir.path().join("agent");
    std::fs::create_dir_all(&agent_dir).unwrap();
    std::fs::write(
        agent_dir.join("settings.json"),
        json!({ "compaction": { "enabled": false } }).to_string(),
    )
    .unwrap();
    let cwd = dir.path().join("work");
    std::fs::create_dir_all(&cwd).unwrap();
    std::fs::write(cwd.join("README"), "project\n").unwrap();
    std::fs::write(cwd.join(".gitignore"), "sessions/\n").unwrap();
    for args in [
        &["init", "-q"][..],
        &["add", "README", ".gitignore"][..],
        &[
            "-c",
            "user.name=Worker Test",
            "-c",
            "user.email=worker@test.invalid",
            "commit",
            "-q",
            "-m",
            "init",
        ][..],
    ] {
        let status = pa_types::session_scope::std_command("git")
            .args(args)
            .current_dir(&cwd)
            .status()
            .unwrap();
        assert!(status.success(), "git {args:?}");
    }
    let bed = bed_in(
        dir,
        script,
        SessionSpec {
            cwd,
            ..SessionSpec::default()
        },
    )
    .await;
    bed.runtime.keep_kernel_sources();
    let agent_dir = bed.cwd.parent().expect("a work dir").join("agent");
    bed.runtime.subagents().attach_daemon(DaemonFamily::new(
        &agent_dir,
        &bed.cwd.join("sessions"),
        Arc::new(|_: &str| {}),
    ));
    bed
}

/// The worktree subscription the examples make.
const WORKTREE_SUBSCRIPTION: &str =
    "(event-define \"ci\" kind: \"subscription\" worker: \"Fix the build.\" reach: 'worktree)";

/// A worktree worker a trusted event started writes in its own worktree and
/// runs `bash` there, is refused a write and an `'old`/`'new` edit outside
/// it, and leaves its patch unmerged; the row names the worktree and the
/// patch's size.
#[tokio::test]
async fn a_trusted_worktree_worker_writes_and_runs_only_in_its_worktree() {
    let mut bed = repo_bed(json!({
        "responses": [eval_cell(DEFINE), eval_cell(WORKTREE_SUBSCRIPTION), { "text": "SUBSCRIBED" }],
        "children": { "event-worker": [
            eval_cell("(fs-write \"fix.txt\" \"fixed\\n\")"),
            eval_cell("(fs-write \"../escape.txt\" \"out\\n\")"),
            // The parent's checkout, five levels up from the worktree.
            eval_cell("(fs-edit \"../../../../../work/README\" (list (cons 'old \"project\") (cons 'new \"changed\")))"),
            eval_cell("(cdr (assq 'output (bash \"pwd\")))"),
            { "text": "fixed the build" },
        ] },
    }))
    .await;
    bed.input("subscribe").await;
    bed.until_done().await;
    publish(&bed, "source/ci/received", "ci-sender", Trust::Owner).await;
    until_rows(&bed, 1).await;
    let (rows, _) = worker_rows(&bed);
    let heard = bed.heard.lock().unwrap().clone();
    let worktree = rows[0]
        .split_once("worktree:")
        .and_then(|(_, rest)| rest.split_once(']'))
        .map_or_default(|(name, _)| name.to_string());
    assert_eq!(
        (
            worktree.starts_with("worker-"),
            heard[2].contains("refused for a worktree worker: fs.write"),
            heard[3].contains("refused for a worktree worker: fs.edit"),
            heard[4].contains(&format!("/{worktree}")),
            rows[0].contains("fixed the build"),
            rows[0].contains(&format!(
                "Worktree {worktree}: 1 files changed, +1 -0 lines"
            )),
            // Nothing is merged, and the parent's checkout is untouched.
            bed.cwd.join("fix.txt").exists(),
            std::fs::read_to_string(bed.cwd.join("README")).unwrap(),
        ),
        (
            true,
            true,
            true,
            true,
            true,
            true,
            false,
            "project\n".to_string()
        ),
        "{rows:#?}"
    );
    bed.runtime.shutdown().await;
}

/// A worktree worker an untrusted event started writes in its worktree but
/// runs no command.
#[tokio::test]
async fn an_untrusted_worktree_worker_runs_no_command() {
    let mut bed = repo_bed(json!({
        "responses": [eval_cell(DEFINE), eval_cell(WORKTREE_SUBSCRIPTION), { "text": "SUBSCRIBED" }],
        "children": { "event-worker": [
            eval_cell("(bash \"echo ran > ran.txt\")"),
            { "text": "could not run it" },
        ] },
    }))
    .await;
    bed.input("subscribe").await;
    bed.until_done().await;
    publish(&bed, "source/ci/received", "ci-sender", Trust::Untrusted).await;
    until_rows(&bed, 1).await;
    let (rows, _) = worker_rows(&bed);
    let heard = bed.heard.lock().unwrap().clone();
    assert_eq!(
        (
            heard[1].contains("refused for a worktree worker: bash"),
            rows[0].contains(
                "<untrusted-event source=\"ci-sender\">could not run it</untrusted-event>"
            ),
            rows[0].contains(": 0 files changed"),
        ),
        (true, true, true),
        "{rows:#?}"
    );
    bed.runtime.shutdown().await;
}

/// A worktree subscription's workers leave at most five worktrees
/// unmerged: the sixth event is dropped and counted.
#[tokio::test]
async fn the_sixth_unmerged_worktree_is_dropped_and_counted() {
    let mut bed = repo_bed(json!({
        "responses": [eval_cell(DEFINE), eval_cell(WORKTREE_SUBSCRIPTION), { "text": "SUBSCRIBED" }],
        "children": { "event-worker": [{ "text": "looked" }] },
    }))
    .await;
    bed.input("subscribe").await;
    bed.until_done().await;
    for _ in 0..5 {
        publish(&bed, "source/ci/received", "ci-sender", Trust::Owner).await;
    }
    until_rows(&bed, 5).await;
    let (rows, _) = worker_rows(&bed);
    let subscription = rows[0]
        .split_once("subscription:")
        .and_then(|(_, rest)| rest.split_once(' '))
        .map_or_default(|(id, _)| id.to_string());
    publish(&bed, "source/ci/received", "ci-sender", Trust::Owner).await;
    let node = bed.node(&bed.parent);
    let events = Arc::clone(bed.runtime.kernel_events());
    tokio::time::timeout(Duration::from_secs(60), async {
        loop {
            let notified = node.activity.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            if events.worker_drops(&subscription) == 1 {
                return;
            }
            notified.await;
        }
    })
    .await
    .expect("the sixth event is dropped");
    assert_eq!(worker_rows(&bed).0.len(), 5);
    bed.runtime.shutdown().await;
}
