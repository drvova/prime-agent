//! Records what this crate answers into `odin/telemetry/testdata/golden.json`,
//! the reference the Odin port is tested against:
//! `cargo run -p pa-telemetry --example record_golden`.

use std::sync::Arc;

use pa_telemetry::{
    base_properties, catalog, feature_outcome_key, input_stage_key, parse_bool_override, sanitize,
    AgentInstallationStage, AgentStartupStage, AnalyticsSink, EventRule, FileSink, MockSink,
    OnboardingStage, PropKind, Properties, PropertyRule, TelemetryClient, TelemetryClientConfig,
    TelemetryEvent, TelemetrySink, ToolCategory, UpdateHomebrewRefusal, BASE_PROPERTIES,
    CAPABILITY_EVENTS_AFTER_SESSION_END, CAPABILITY_EVENTS_BEFORE_SESSION_END, FEATURE_NAMES,
    FEATURE_OUTCOMES, INPUT_STAGES,
};
use serde_json::{json, Map, Value};

const GOLDEN: &str = concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../odin/telemetry/testdata/golden.json"
);
const INSTALL_ID: &str = "0b5f4c1e-6a59-4c6e-9d3a-2f1e8b7c9a10";

fn kind(kind: PropKind) -> Value {
    match kind {
        PropKind::Enum {
            values,
            fallback,
            nullable,
        } => json!({"is": "choice", "values": values, "fallback": fallback, "nullable": nullable}),
        PropKind::Number {
            max,
            integer,
            nullable,
        } => json!({"is": "number", "max": max, "integer": integer, "nullable": nullable}),
        PropKind::Cost { max, nullable } => json!({"is": "cost", "max": max, "nullable": nullable}),
        PropKind::Boolean { nullable } => json!({"is": "boolean", "nullable": nullable}),
        PropKind::Uuid => json!({"is": "uuid"}),
        PropKind::Version => json!({"is": "version"}),
        PropKind::BoundedString { max } => json!({"is": "text", "max": max}),
        PropKind::PrimitiveMap => json!({"is": "map"}),
    }
}

fn rules(rules: &[(&str, PropertyRule)]) -> Value {
    rules
        .iter()
        .map(|(key, rule)| json!({"key": key, "kind": kind(rule.kind), "required": rule.required}))
        .collect()
}

fn names(events: &[&EventRule]) -> Value {
    events.iter().map(|event| event.name).collect()
}

/// Every value a property is tried with. The strings meet each kind's shape,
/// its cap and a character the cap would cut in two.
fn probes() -> Vec<Value> {
    vec![
        Value::Null,
        json!(true),
        json!(false),
        json!(0),
        json!(7),
        json!(-1),
        json!(i64::MAX),
        json!(0.0),
        json!(2.5),
        json!(-2.5),
        json!(1e300),
        json!(""),
        json!("success"),
        json!("rate_limit"),
        json!("Success"),
        json!("0197d0a0-8f5c-7f2a-b0e3-2d7e0d2b3b1a"),
        json!("0197D0A0-8F5C-7F2A-B0E3-2D7E0D2B3B1A"),
        json!("0197d0a0-8f5c-7f2a-b0e3-2d7e0d2b3b1"),
        json!("0197d0a0-8f5c-7f2a-b0e3-2d7e0d2b3b1g"),
        json!("0197d0a008f5c-7f2a-b0e3-2d7e0d2b3b1a"),
        json!("x".repeat(200)),
        json!(format!("{}é", "x".repeat(63))),
        json!(format!("{}é", "x".repeat(31))),
    ]
}

fn sanitized(event: &str, properties: &[(&str, Value)]) -> Value {
    let mut map = Properties::new();
    for (key, value) in properties {
        map.set(key, value.clone());
    }
    sanitize(event, &mut map);
    Value::Object(Map::from(map))
}

/// The first property of each kind (every choice counts as one of two: with
/// and without null) tried with every probe.
fn kind_cases() -> Value {
    let mut seen: Vec<PropKind> = Vec::new();
    let mut cases = Vec::new();
    for event in catalog() {
        for (key, rule) in event.properties {
            let class = match rule.kind {
                PropKind::Enum { nullable, .. } => PropKind::Enum {
                    values: &[],
                    fallback: "",
                    nullable,
                },
                other => other,
            };
            if seen.contains(&class) {
                continue;
            }
            seen.push(class);
            let answers: Vec<Value> = probes()
                .into_iter()
                .map(|probe| {
                    let answer = sanitized(event.name, &[(key, probe.clone())]);
                    json!([probe, answer])
                })
                .collect();
            cases.push(json!({"event": event.name, "key": key, "answers": answers}));
        }
    }
    Value::Array(cases)
}

fn event_cases() -> Value {
    let session = ("session_id", json!("0197d0a0-8f5c-7f2a-b0e3-2d7e0d2b3b1a"));
    let cases: Vec<(&str, Vec<(&str, Value)>)> = vec![
        (
            "agent run completed",
            vec![
                ("version", json!("1.2.3")),
                ("libc", json!("bionic")),
                session.clone(),
                ("outcome", json!("exploded")),
                ("tool_name", json!("private_tool")),
                ("trigger", json!("prompt")),
                ("duration_ms", json!(5)),
                ("schema_version", json!("two")),
            ],
        ),
        ("a future event", vec![("anything", json!("kept"))]),
        ("agent started", vec![]),
    ];
    cases
        .into_iter()
        .map(|(event, properties)| {
            json!({
                "event": event,
                "given": properties.iter().map(|(key, value)| json!([key, value])).collect::<Vec<_>>(),
                "answer": sanitized(event, &properties),
            })
        })
        .collect()
}

/// Each lifecycle event with every field set, then with only what it needs.
async fn lifecycle() -> Value {
    let sink = Arc::new(MockSink::new());
    let mut config = TelemetryClientConfig::new(INSTALL_ID);
    config.sinks = vec![sink.clone() as Arc<dyn TelemetrySink>];
    let client = TelemetryClient::spawn(config).expect("a client");
    let attempt = "550e8400-e29b-41d4-a716-446655440000".to_string();
    for full in [true, false] {
        OnboardingStage {
            onboarding_id: attempt.clone(),
            stage: "ready",
            outcome: "completed",
            duration_ms: full.then_some(12),
            auth_category: full.then_some("oauth"),
            entry_reason: full.then_some("first_setup"),
            timing_scope: full.then_some("system_work"),
        }
        .track(&client);
        AgentStartupStage {
            stage: "ui_ready",
            outcome: "completed",
            duration_ms: Some(34),
            startup_kind: full.then_some("cold"),
            timing_scope: full.then_some("system_work"),
        }
        .track(&client);
        AgentInstallationStage {
            installation_attempt_id: attempt.clone(),
            installation_action: "update",
            installation_source: "cli",
            stage: "download",
            outcome: "failed",
            reason: full.then_some("download_failed"),
            from_version: full.then(|| "1.0.0".to_string()),
            target_version: full.then(|| "1.1.0".to_string()),
            observed_version: full.then(|| "1.0.1".to_string()),
            duration_ms: full.then_some(56),
            exit_code: full.then_some(7),
            session_restore_total: full.then_some(3),
            session_restore_failed: full.then_some(1),
        }
        .track(&client);
        UpdateHomebrewRefusal { kind: "cask" }.track(&client);
    }
    client.shutdown().await.expect("a flush");
    sink.events()
        .iter()
        .map(|event| json!({"name": event.name, "properties": event.to_owned().properties}))
        .collect()
}

fn events() -> Vec<TelemetryEvent> {
    let mut properties = Properties::new();
    properties.set("version", json!("9.9.9"));
    properties.set("quote", json!("a \"b\"\n"));
    properties.set("cost", json!(1.0));
    properties.set("usage_complete", json!(true));
    properties.set("visible_ttft_ms", Value::Null);
    let mut timings = Properties::new();
    timings.set("daemon_ready", json!(120));
    properties.set_map("phase_timings", &timings);
    [0, 951_825_600_500, 1_790_700_705_951, 4_102_444_800_000]
        .into_iter()
        .enumerate()
        .map(|(index, timestamp_ms)| TelemetryEvent {
            id: format!("0197d0a0-8f5c-4f2a-b0e3-00000000000{index}"),
            name: "startup".to_string(),
            timestamp_ms,
            properties: if index == 0 {
                properties.clone()
            } else {
                Properties::new()
            },
        })
        .collect()
}

#[tokio::main]
async fn main() {
    let tools = [
        "read",
        "Write",
        "edit",
        "bash:run",
        "grep_files",
        "find",
        "ls",
        "python_repl",
        "ipython",
        "eval",
        "mcp__server",
        "",
        "_hidden",
        "web_search",
        "READ",
    ];
    let switches = [
        "1", "true", "yes", "on", " True ", "ON", "0", "false", "no", "off", "OFF\n", "", "maybe",
        "2",
    ];
    let feature_keys: Vec<Option<String>> = FEATURE_NAMES
        .iter()
        .flat_map(|name| {
            FEATURE_OUTCOMES
                .iter()
                .map(move |outcome| feature_outcome_key(name, outcome))
        })
        .chain([
            feature_outcome_key("goal", "exploded"),
            feature_outcome_key("nope", "completed"),
        ])
        .collect();
    let input_keys: Vec<Option<String>> = INPUT_STAGES
        .iter()
        .copied()
        .chain(["nope"])
        .map(input_stage_key)
        .collect();
    let mirror_dir = tempfile::tempdir().expect("a directory");
    let mirror = FileSink::new(mirror_dir.path());
    mirror.send_batch(INSTALL_ID, events()).await;

    let golden = json!({
        "base": rules(BASE_PROPERTIES),
        "events": catalog()
            .iter()
            .map(|event| json!({"name": event.name, "properties": rules(event.properties)}))
            .collect::<Vec<_>>(),
        "before_session_end": names(CAPABILITY_EVENTS_BEFORE_SESSION_END),
        "after_session_end": names(CAPABILITY_EVENTS_AFTER_SESSION_END),
        "kind_cases": kind_cases(),
        "event_cases": event_cases(),
        "lifecycle": lifecycle().await,
        "tools": tools
            .iter()
            .map(|tool| json!([tool, ToolCategory::from_tool_name(tool).as_str()]))
            .collect::<Vec<_>>(),
        "switches": switches
            .iter()
            .map(|text| json!([text, parse_bool_override(Some(text))]))
            .collect::<Vec<_>>(),
        "feature_keys": feature_keys,
        "input_keys": input_keys,
        "base_property_keys": base_properties("interactive")
            .iter()
            .map(|(key, _)| key)
            .collect::<Vec<_>>(),
        "body": AnalyticsSink::batch_body(INSTALL_ID, &events()).to_string(),
        "mirror": std::fs::read_to_string(mirror.path()).expect("the mirror"),
    });
    let sections: Vec<String> = golden
        .as_object()
        .expect("an object")
        .iter()
        .map(|(name, section)| match section {
            Value::Array(items) => {
                let lines: Vec<String> = items.iter().map(|item| format!("  {item}")).collect();
                format!("{}: [\n{}\n]", json!(name), lines.join(",\n"))
            }
            other => format!("{}: {other}", json!(name)),
        })
        .collect();
    let text = format!("{{\n{}\n}}\n", sections.join(",\n"));
    std::fs::write(GOLDEN, text).expect("write the recording");
}
