//! Records what this crate answers to `odin/chez/testdata/scenarios.json`, for the
//! Odin package that takes over from it: how every cell ends, and what the collection
//! policy decides. Run it from the repository's root:
//! `cargo run -p pa-chez --example record_golden`.

use pa_chez::{Activation, CancelToken, CellOutcome, HostFunction, Sandbox, StepBudget};
use serde_json::{json, Map, Value};

#[path = "../src/collection.rs"]
#[allow(
    dead_code,
    reason = "the crate's private module, of which only the decisions are recorded"
)]
mod collection;

const DIRECTORY: &str = "odin/chez/testdata";

fn texts(value: &Value) -> Vec<&str> {
    let items = value.as_array().into_iter().flatten();
    items.filter_map(Value::as_str).collect()
}

/// The host functions a scenario may name.
fn host(name: &str) -> HostFunction {
    match name {
        "fail" => HostFunction::new(name, |input| Err(input.to_owned())),
        "%length" => HostFunction::new(name, |input| Ok(input.len().to_string())),
        _ => HostFunction::new(name, |input| Ok(input.to_owned())),
    }
}

fn run(sandbox: &mut Sandbox, activation: &Activation, cell: &Value) -> Value {
    let cancel = CancelToken::new();
    if cell["stopped"] == true {
        cancel.cancel();
    }
    let steps = cell["steps"]
        .as_u64()
        .map_or_else(StepBudget::unlimited, StepBudget::new);
    let source = cell["source"].as_str().expect("a cell has its source");
    let report = sandbox.run_cell(activation, source, &cancel, &steps);
    let (ending, text) = match report.outcome {
        CellOutcome::Value(text) => ("value", text),
        CellOutcome::Raised(text) => ("raised", text),
        CellOutcome::Cancelled => ("stopped", String::new()),
        CellOutcome::HeapCapExceeded(text) => ("heapCapExceeded", text),
        CellOutcome::StepBudgetExhausted(limit) => {
            assert_eq!(Some(limit), cell["steps"].as_u64());
            ("stepsSpent", String::new())
        }
    };
    json!({
        "ending": ending,
        "text": text,
        "output": report.output,
        "errorOutput": report.error_output,
    })
}

fn sandbox(activation: &Activation, scenario: &Value) -> Value {
    let hosts: Vec<_> = texts(&scenario["hosts"]).into_iter().map(host).collect();
    let mut sandbox = match Sandbox::new(activation, &texts(&scenario["allow"]), &hosts) {
        Ok(sandbox) => sandbox,
        Err(refusal) => return json!({ "problem": refusal.to_string() }),
    };
    let cells = scenario["cells"].as_array().expect("a scenario has cells");
    let reports: Vec<_> = cells
        .iter()
        .map(|cell| run(&mut sandbox, activation, cell))
        .collect();
    json!({ "reports": reports })
}

fn main() {
    let read = std::fs::read_to_string(format!("{DIRECTORY}/scenarios.json"));
    let scenarios: Value = serde_json::from_str(&read.expect("read the scenarios")).expect("JSON");
    let activation = Activation::enter().expect("boot Chez");
    let sandboxes: Map<String, Value> = scenarios["sandboxes"]
        .as_object()
        .expect("the sandboxes by name")
        .iter()
        .map(|(name, scenario)| (name.clone(), sandbox(&activation, scenario)))
        .collect();

    let bytes = |value: &Value| usize::try_from(value.as_u64().expect("bytes")).expect("64 bits");
    // The boot's own collection was recorded with the crate's copy of the policy, not this one.
    let collections: Vec<_> = scenarios["collections"]
        .as_array()
        .expect("the trips")
        .iter()
        .map(|trip| {
            let young = collection::young(bytes(&trip[0]));
            let old = collection::old(bytes(&trip[1]), bytes(&trip[2]));
            if !trip[3].is_null() {
                collection::full_done(bytes(&trip[3]));
            }
            json!([young, old])
        })
        .collect();
    let counts: Vec<_> = scenarios["counts"]
        .as_array()
        .expect("the counts")
        .iter()
        .map(|count| collection::generation_bytes(bytes(count)))
        .collect();

    let golden = json!({
        "sandboxes": sandboxes,
        "collections": collections,
        "counts": counts,
    });
    let written = serde_json::to_string_pretty(&golden).expect("JSON") + "\n";
    std::fs::write(format!("{DIRECTORY}/golden.json"), written).expect("write the recording");
}
