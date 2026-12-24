//! Runs `odin/store/testdata/scenarios.json` and records what this crate answers
//! into `golden.json` beside it, the reference the Odin port is tested against:
//! `cargo run -p pa-log --example record_golden`.
//!
//! Bytes are written as text, a character a byte. A clock reading that is
//! plausible is recorded as 0, and an event's id as `evt`.

use std::path::Path;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result};
use pa_log::{
    AppendMode, EventRetention, Log, MoveOutcome, NewTranscript, Origin, Partition, PutMode,
    SourceKind, SourceRow, SourceSet, SubscriptionRow, TranscriptRow,
};
use pa_types::event_log::{Event, Task};
use serde_json::{json, Map, Value};

const TESTDATA: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../../odin/store/testdata");

fn now_ms() -> u64 {
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap();
    u64::try_from(now.as_millis()).unwrap()
}

/// 0 for a reading of the clock made in the last minute.
fn clock(ms: u64) -> u64 {
    if (now_ms() - 60_000..=now_ms()).contains(&ms) {
        0
    } else {
        ms
    }
}

fn bytes(text: &str) -> Vec<u8> {
    text.chars()
        .map(|c| u8::try_from(u32::from(c)).expect("a character a byte"))
        .collect()
}

fn latin1(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| char::from(*byte)).collect()
}

fn transcript(row: Option<&TranscriptRow>) -> Value {
    row.map_or(Value::Null, |row| {
        json!({
            "id": row.id, "locator": row.locator, "dir": row.dir, "session": row.session,
            "len": row.len, "lines": row.lines, "version": row.version,
            "createdNs": row.created_ns, "modifiedNs": row.modified_ns, "source": row.source,
        })
    })
}

fn event(event: &Event) -> Result<Value> {
    let id = event.id.0.strip_prefix("evt-").context("an event id")?;
    let stored = uuid::Uuid::parse_str(id).is_ok_and(|id| id.get_version_num() == 7);
    let mut value = serde_json::to_value(event)?;
    value["ts"] = json!(clock(event.ts));
    if stored {
        value["id"] = json!("evt");
    }
    Ok(value)
}

fn partition(row: &Partition) -> Value {
    json!({
        "scope": row.scope, "importedFrom": row.imported_from,
        "sourceSha256": row.source_sha256, "heldSince": clock(row.held_since),
    })
}

const KINDS: [(&str, SourceKind); 4] = [
    ("timer", SourceKind::Timer),
    ("bus", SourceKind::Bus),
    ("watch", SourceKind::Watch),
    ("webhook", SourceKind::Webhook),
];

fn source_set(step: &Value) -> SourceSet {
    let text = |row: &Value, key: &str| row[key].as_str().unwrap().to_string();
    let rows = |key: &str| step[key].as_array().cloned().unwrap_or_default();
    SourceSet {
        sources: rows("sources")
            .iter()
            .map(|row| SourceRow {
                id: text(row, "id"),
                kind: KINDS
                    .iter()
                    .find(|(name, _)| row["kind"] == *name)
                    .unwrap()
                    .1,
                spec: text(row, "spec"),
                claim: row["claim"].as_str().map(str::to_string),
            })
            .collect(),
        subscriptions: rows("subscriptions")
            .iter()
            .map(|row| SubscriptionRow {
                id: text(row, "id"),
                source: text(row, "source"),
                spec: text(row, "spec"),
            })
            .collect(),
    }
}

/// The rows of `sql`, whose one column is JSON.
fn query(path: &Path, sql: &str) -> Result<Value> {
    let connection = rusqlite::Connection::open(path)?;
    let mut statement = connection.prepare(sql)?;
    let rows = statement
        .query_map([], |row| row.get::<_, String>(0))?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    rows.iter()
        .map(|row| Ok(serde_json::from_str::<Value>(row)?))
        .collect()
}

#[allow(clippy::too_many_lines, reason = "one arm per call of the API")]
fn answer(log: &Log, path: &Path, step: &Value) -> Result<Value> {
    let text = |key: &str| step[key].as_str().unwrap_or_default().to_string();
    let maybe = |key: &str| step[key].as_str().map(str::to_string);
    let signed = |key: &str| step[key].as_i64().unwrap_or_default();
    let unsigned = |key: &str| step[key].as_u64().unwrap_or_default();
    let count = |key: &str| usize::try_from(unsigned(key)).unwrap();
    let origin = || match maybe("from") {
        Some(from) => Origin::Imported {
            from,
            sha256: text("sha256"),
        },
        None => Origin::Written,
    };
    let events =
        |events: Vec<Event>| -> Result<Value> { events.iter().map(event).collect::<Result<_>>() };
    let transcripts = |rows: Vec<TranscriptRow>| -> Value {
        rows.iter().map(|row| transcript(Some(row))).collect()
    };
    Ok(match text("call").as_str() {
        "query" => query(path, &text("sql"))?,
        "exec" => {
            rusqlite::Connection::open(path)?.execute_batch(&text("sql"))?;
            Value::Null
        }
        "appendEvent" => {
            let new = serde_json::from_value(step["event"].clone())?;
            event(&log.append_event(new).wait_blocking()?)?
        }
        "eventsSince" => events(log.events_since(unsigned("seq"), count("limit"))?)?,
        "eventsBefore" => events(log.events_before(unsigned("seq"), count("limit"))?)?,
        "pruneEvents" => json!(log
            .prune_events(now_ms() + unsigned("inMs"))
            .wait_blocking()?),
        "putTranscript" => {
            let mode = if step["ifAbsent"] == true {
                PutMode::IfAbsent
            } else {
                PutMode::Replace
            };
            let new = NewTranscript {
                locator: text("locator"),
                dir: text("dir"),
                bytes: bytes(&text("bytes")),
                created_ns: signed("createdNs"),
                modified_ns: signed("modifiedNs"),
                source: maybe("source"),
            };
            transcript(log.put_transcript(new, mode).wait_blocking()?.as_ref())
        }
        "appendTranscript" => {
            let mode = if step["asIs"] == true {
                AppendMode::AsIs
            } else {
                AppendMode::NewLine
            };
            let appended = bytes(&text("bytes"));
            transcript(
                log.append_transcript(text("locator"), appended, mode, signed("modifiedNs"))
                    .wait_blocking()?
                    .as_ref(),
            )
        }
        "transcriptBytes" => log
            .transcript_bytes(signed("id"), unsigned("start"), count("atLeast"))?
            .map_or(Value::Null, |chunk| json!(latin1(&chunk.bytes))),
        "moveTranscript" => match log
            .move_transcript(text("locator"), text("to"), text("dir"))
            .wait_blocking()?
        {
            MoveOutcome::Moved(row) => transcript(Some(&row)),
            MoveOutcome::Missing => json!("missing"),
            MoveOutcome::Occupied => json!("occupied"),
        },
        "removeTranscript" => json!(log.remove_transcript(text("locator")).wait_blocking()?),
        "transcript" => transcript(log.transcript(&text("locator"))?.as_ref()),
        "transcriptById" => transcript(log.transcript_by_id(signed("id"))?.as_ref()),
        "transcriptsIn" => transcripts(log.transcripts_in(&text("dir"))?),
        "allTranscripts" => transcripts(log.all_transcripts()?),
        "meta" => json!(log.meta(&text("key"))?),
        "setMeta" => json!(log.set_meta(text("key"), text("value")).wait_blocking()?),
        "partition" => log
            .partition(&text("scope"))?
            .as_ref()
            .map_or(Value::Null, partition),
        "partitions" => log
            .partitions(&text("scope"))?
            .iter()
            .map(partition)
            .collect(),
        "replaceSources" => json!(log
            .replace_sources(&text("scope"), source_set(step), origin())
            .wait_blocking()?),
        "sources" => {
            let set = log.sources(&text("scope"))?;
            let kind = |kind| KINDS.iter().find(|(_, known)| *known == kind).unwrap().0;
            json!({
                "sources": set.sources.iter().map(|row| json!({
                    "id": row.id, "kind": kind(row.kind), "spec": row.spec, "claim": row.claim,
                })).collect::<Vec<_>>(),
                "subscriptions": set.subscriptions.iter().map(|row| json!({
                    "id": row.id, "source": row.source, "spec": row.spec,
                })).collect::<Vec<_>>(),
            })
        }
        "putValue" => json!(log
            .put_value(&text("scope"), &text("key"), text("value"), origin())
            .wait_blocking()?),
        "value" => json!(log.value(&text("scope"), &text("key"))?),
        "appendCrashes" => {
            let records = serde_json::from_value(step["records"].clone())?;
            json!(log
                .append_crashes(&text("scope"), records, origin())
                .wait_blocking()?)
        }
        "crashes" => log
            .crashes(&text("scope"))?
            .into_iter()
            .map(|row| {
                json!({ "seq": row.seq, "storedAt": clock(row.stored_at), "record": row.record })
            })
            .collect(),
        "saveTask" => {
            let task: Task = serde_json::from_value(step["task"].clone())?;
            json!(log.save_task(task).wait_blocking()?)
        }
        "unfinishedTasks" => serde_json::to_value(log.unfinished_tasks(&text("session"))?)?,
        "taskSavedAt" => json!(log.task_saved_at(&text("id"))?.map(clock)),
        other => anyhow::bail!("no call is {other}"),
    })
}

fn main() -> Result<()> {
    let testdata = Path::new(TESTDATA);
    let scenarios: Map<String, Value> =
        serde_json::from_slice(&std::fs::read(testdata.join("scenarios.json"))?)?;
    let mut golden = Map::new();
    for (name, steps) in &scenarios {
        let dir = tempfile::tempdir()?;
        let path = dir.path().join("agent.db");
        let keep = EventRetention {
            keep: Some(Duration::from_secs(60)),
        };
        let log = Log::open(&path, keep)?;
        let answers: Vec<Value> = steps
            .as_array()
            .context("a scenario's steps")?
            .iter()
            .map(|step| {
                answer(&log, &path, step)
                    .unwrap_or_else(|error| json!({ "error": format!("{error:#}") }))
            })
            .collect();
        golden.insert(name.clone(), Value::Array(answers));
    }
    let mut text = serde_json::to_string_pretty(&golden)?;
    text.push('\n');
    std::fs::write(testdata.join("golden.json"), text)?;
    Ok(())
}
