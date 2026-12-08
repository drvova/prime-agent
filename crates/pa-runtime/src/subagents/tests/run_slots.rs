//! The `subagentMaxConcurrent` cap: subagents past it wait for a run slot,
//! and a subagent waiting on its own children holds none, so a fan-out wider
//! than the cap at two levels finishes.

use super::*;

/// How long a test waits for the runtime to reach a state it must reach.
const PATIENCE: Duration = Duration::from_secs(60);

/// A task list cell spawning one child per name, each on `prompt`: the
/// statuses of the table it returns.
fn spawn_list(names: &[&str], prompt: &str) -> Value {
    let tasks: Vec<String> = names
        .iter()
        .map(|name| format!("'((name . \"{name}\") (prompt . \"{prompt}\"))"))
        .collect();
    eval_cell(&format!(
        "(map (lambda (row) (cdr (assq 'status row))) (rlm-spawn (list {})))",
        tasks.join(" ")
    ))
}

/// The table each `eval` result on the session's stream shows.
fn tables(stream: &[Value]) -> Vec<Value> {
    stream
        .iter()
        .filter(|payload| payload["type"] == "tool_execution_end")
        .map(|payload| payload["result"]["details"]["result"].clone())
        .collect()
}

/// Four children under a cap of two: two run their turns (each held in its
/// model call) while the other two wait for a slot, and no more than two
/// are ever in a model call at once.
#[tokio::test(flavor = "multi_thread")]
async fn subagents_past_the_cap_wait_for_a_run_slot() {
    let names = ["a", "b", "c", "d"];
    let mut bed = bed(json!({
        "settings": { "subagentMaxConcurrent": 2 },
        "responses": [spawn_list(&names, HOLD_TASK), { "text": "ALL" }],
        "children": {
            "a": [{ "text": "a" }],
            "b": [{ "text": "b" }],
            "c": [{ "text": "c" }],
            "d": [{ "text": "d" }],
        },
    }))
    .await;
    let mut queued = bed.runtime.subagents().slots.queued();
    let mut in_flight = bed.hold.in_flight.subscribe();
    bed.input("fan out").await;
    tokio::time::timeout(PATIENCE, async {
        queued.wait_for(|queued| *queued == 2).await.unwrap();
        in_flight.wait_for(|running| *running == 2).await.unwrap();
    })
    .await
    .expect("two children run and two wait for a slot");
    bed.hold.release.add_permits(1);
    let (stream, done) = bed.until_done().await;
    assert_eq!(
        (
            done.outcome,
            tables(&stream),
            bed.hold.most.load(std::sync::atomic::Ordering::SeqCst)
        ),
        (
            TaskState::Done,
            vec![json!("(\"done\" \"done\" \"done\" \"done\")")],
            2
        )
    );
}

/// Three children, each fanning out to three of its own, under a cap of
/// two: each child gives its slot back while it waits on its children, so
/// the whole tree finishes. Were a waiting child to keep its slot, two
/// children would hold both slots waiting on grandchildren that never get
/// one.
#[tokio::test(flavor = "multi_thread")]
async fn a_nested_fan_out_wider_than_the_cap_finishes() {
    let mut children = serde_json::Map::new();
    for child in ["a", "b", "c"] {
        let grandchildren: Vec<String> = (1..=3).map(|n| format!("{child}{n}")).collect();
        let names: Vec<&str> = grandchildren.iter().map(String::as_str).collect();
        children.insert(
            child.to_string(),
            json!([spawn_list(&names, "leaf"), { "text": format!("{child} done") }]),
        );
        for grandchild in grandchildren {
            children.insert(grandchild, json!([{ "text": "leaf done" }]));
        }
    }
    let mut bed = bed(json!({
        "settings": { "subagentMaxConcurrent": 2, "rlmMaxDepth": 3 },
        "responses": [spawn_list(&["a", "b", "c"], "branch"), { "text": "TREE" }],
        "children": children,
    }))
    .await;
    bed.input("fan out twice").await;
    let (stream, done) = tokio::time::timeout(PATIENCE, bed.until_done())
        .await
        .expect("the tree finishes: no child keeps its slot while it waits on its children");
    assert_eq!(
        (done.outcome, tables(&stream)),
        (TaskState::Done, vec![json!("(\"done\" \"done\" \"done\")")])
    );
}
