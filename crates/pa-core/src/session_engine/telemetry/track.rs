//! The one-shot daemon/worker event trackers: the `daemon event` and
//! `model refused` surfaces the supervisor and model-allowlist seams call
//! once per lifecycle event. Counts/categories only, never session
//! payload (the module's privacy contract).
use super::{base_properties, model_category, provider_category, TelemetryClient, Value};

/// Track the supervision summary (`daemon event`, kind `summary`): the
/// frequent supervision events of one window as `<kind>_count`
/// properties. Kinds and counts only, never session payload.
pub fn track_daemon_event_summary(
    client: &TelemetryClient,
    window_ms: u64,
    counts: &std::collections::BTreeMap<String, u64>,
    saved_sessions_usage_rows_max: u64,
) {
    let mut properties = base_properties("daemon");
    properties.set("kind", Value::from("summary"));
    properties.set("window_ms", Value::from(window_ms));
    for (key, count) in counts {
        properties.set(key, Value::from(*count));
    }
    if counts.contains_key("saved_sessions_list_count") {
        properties.set(
            "saved_sessions_usage_rows_max",
            Value::from(saved_sessions_usage_rows_max),
        );
    }
    client.track("daemon event", properties);
}

/// Track a deleted subagent's durable usage capture (`daemon event`, kind
/// `deleted_child_usage_captured`): how many tombstoned edges received the usage amendment
/// that keeps a deleted child's spend billable after its transcript goes. Source and count
/// only, never the spend values.
pub fn track_deleted_child_usage_captured(client: &TelemetryClient, source: &str, count: usize) {
    let mut properties = base_properties("daemon");
    properties.set("kind", Value::from("deleted_child_usage_captured"));
    properties.set("source", Value::from(source));
    properties.set("count", Value::from(count));
    client.track("daemon event", properties);
}

/// Track the tool calls a revived session answered because the lifetime that ran them ended
/// first (`daemon event`, kind `interrupted_call_reported`): `class` is `outcome_unknown` (every
/// such call) or an effect a call's code names (`program`, `file`, `subagent`, `network`).
/// Class and count only, never the call's code.
pub fn track_interrupted_calls_reported(client: &TelemetryClient, class: &str, count: u64) {
    let mut properties = base_properties("daemon");
    properties.set("kind", Value::from("interrupted_call_reported"));
    properties.set("source", Value::from(class));
    properties.set("count", Value::from(count));
    client.track("daemon event", properties);
}

/// Track a daemon model-allowlist refusal (`model refused`, schema v1): a daemon model
/// resolution refused a model outside the settings `allowedModels` allowlist. Categories and
/// surface only — never the refused selector, pattern content, or session payload.
pub fn track_model_refused(
    client: &TelemetryClient,
    surface: &str,
    provider: &str,
    model_id: &str,
) {
    let mut properties = base_properties("daemon");
    properties.set("surface", Value::from(surface));
    properties.set(
        "provider_category",
        Value::from(provider_category(Some(provider))),
    );
    properties.set("model_category", Value::from(model_category(model_id)));
    client.track("model refused", properties);
}

/// Track the boot descriptor-adoption pass's `daemon event` (schema v1, kind
/// `worker_adoption`): the boot kind and per-outcome counts, never session payload.
/// `skipped_idle` counts the dead descriptors the busy-evidence filter parked.
pub fn track_worker_adoption(
    client: &TelemetryClient,
    boot: &str,
    adopted_live: usize,
    revived: usize,
    skipped_idle: usize,
    stopped: usize,
    failed: usize,
) {
    let mut properties = base_properties("daemon");
    properties.set("kind", Value::from("worker_adoption"));
    properties.set("boot", Value::from(boot));
    properties.set("adopted_live", Value::from(adopted_live));
    properties.set("revived", Value::from(revived));
    properties.set("skipped_idle", Value::from(skipped_idle));
    properties.set("stopped", Value::from(stopped));
    properties.set("failed", Value::from(failed));
    client.track("daemon event", properties);
}

/// Which daemon a `daemon event` comes from (its `daemon_kind`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DaemonKind {
    /// The supervisor (`pa-daemon`).
    Old,
    /// The runtime daemon (`pa_runtime::daemon`), opt-in until phase 8.
    Runtime,
}

impl DaemonKind {
    fn as_str(self) -> &'static str {
        match self {
            DaemonKind::Old => "old",
            DaemonKind::Runtime => "runtime",
        }
    }
}

/// Track the live-catalog warm-up settle's `daemon event` (schema v1, kind
/// `catalog_refresh`), once per daemon launch: how many models the resolved no-cold-start
/// chain serves after the startup refresh, and which daemon launched. A count and the
/// daemon kind only, never model ids, credentials, or catalog payloads.
pub fn track_catalog_refresh(client: &TelemetryClient, count: usize, daemon_kind: DaemonKind) {
    let mut properties = base_properties("daemon");
    properties.set("kind", Value::from("catalog_refresh"));
    properties.set("count", Value::from(count));
    properties.set("daemon_kind", Value::from(daemon_kind.as_str()));
    client.track("daemon event", properties);
}

/// Track the abort supervision's terminal declaration (`daemon event`,
/// schema v1, kind `compaction_abort_declared`): the supervisor declared
/// a wedged worker's compaction aborted after its abort grace expired. A
/// count only, never session payload.
pub fn track_compaction_abort_declared(client: &TelemetryClient) {
    let mut properties = base_properties("daemon");
    properties.set("kind", Value::from("compaction_abort_declared"));
    properties.set("count", Value::from(1));
    client.track("daemon event", properties);
}

/// Track the parent-death child close's `daemon event` (kind `worker_children_closed`):
/// how many resident RLM children the supervisor stopped with a hard-killed parent worker.
/// A count only, never session payload.
pub fn track_worker_children_closed(client: &TelemetryClient, count: usize) {
    let mut properties = base_properties("daemon");
    properties.set("kind", Value::from("worker_children_closed"));
    properties.set("count", Value::from(count));
    client.track("daemon event", properties);
}

/// Track one contained session crash's `daemon event` (kind `session_crashed`): `source` is the
/// fault class (`panic` or `stuck`). The panic's message and location stay in the daemon's
/// crash log, never here.
pub fn track_session_crashed(client: &TelemetryClient, source: &str) {
    let mut properties = base_properties("daemon");
    properties.set("kind", Value::from("session_crashed"));
    properties.set("source", Value::from(source));
    properties.set("count", Value::from(1));
    client.track("daemon event", properties);
}

/// Track the runtime daemon's webhook deliveries (`daemon event`, kind `webhooks_delivered`):
/// how many authenticated `POST`s its webhook sources published over one window. A count only,
/// never a source name, a path, a header, or a body.
pub fn track_webhooks_delivered(client: &TelemetryClient, count: u64) {
    let mut properties = base_properties("daemon");
    properties.set("kind", Value::from("webhooks_delivered"));
    properties.set("count", Value::from(count));
    properties.set("daemon_kind", Value::from(DaemonKind::Runtime.as_str()));
    client.track("daemon event", properties);
}

/// Track the runtime daemon's subagent turns that queued for a run slot (`daemon event`, kind
/// `subagent_slots_queued`): how many waited under the `subagentMaxConcurrent` cap over one
/// window. A count only, never a session or a task.
pub fn track_subagent_slots_queued(client: &TelemetryClient, count: u64) {
    let mut properties = base_properties("daemon");
    properties.set("kind", Value::from("subagent_slots_queued"));
    properties.set("count", Value::from(count));
    properties.set("daemon_kind", Value::from(DaemonKind::Runtime.as_str()));
    client.track("daemon event", properties);
}

/// The surface a descriptor `oauth` sign-in ran on (`agent provider oauth
/// login` `surface`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OAuthLoginSurface {
    /// `login <provider>`.
    Cli,
    /// The TUI's `/login` picker.
    Tui,
}

/// Track a settled descriptor `oauth` sign-in (`agent provider oauth login`, schema v2): the
/// surface, the flow it ran, how it ended, and its duration. Never the provider, a URL, a client
/// id, or a token.
pub fn track_provider_oauth_login(
    client: &TelemetryClient,
    surface: OAuthLoginSurface,
    attempt: &crate::auth::SignInAttempt,
    duration_ms: u64,
) {
    let (mode, surface) = match surface {
        OAuthLoginSurface::Cli => ("cli", "cli"),
        OAuthLoginSurface::Tui => ("interactive", "tui"),
    };
    let flow = match attempt.method {
        Some(crate::auth::SignInMethod::Browser) => "browser",
        Some(crate::auth::SignInMethod::DeviceCode) => "device_code",
        None => "none",
    };
    let outcome = match &attempt.result {
        Ok(()) => "completed",
        Err(crate::auth::SignInError::Cancelled) => "canceled",
        Err(crate::auth::SignInError::Failed(_)) => "failed",
    };
    let mut properties = base_properties(mode);
    properties.set("surface", Value::from(surface));
    properties.set("flow", Value::from(flow));
    properties.set("outcome", Value::from(outcome));
    properties.set("duration_ms", Value::from(duration_ms));
    client.track("agent provider oauth login", properties);
}

/// Track a settled history import (`agent sessions imported`, schema v2): who ran it, how it
/// ended, the counts, and the copied bytes as a coarse bucket. Never a path or a session id.
/// `trigger` is `automatic` (the daemon's boot run, execution mode `daemon`) or `command`
/// (`import-sessions`, execution mode `cli`).
pub fn track_sessions_imported(
    client: &TelemetryClient,
    trigger: &str,
    outcome: &str,
    report: &crate::settings::HistoryImportReport,
    duration_ms: u64,
) {
    let bucket = bytes_bucket(report.bytes_imported);
    let mode = if trigger == "command" {
        "cli"
    } else {
        "daemon"
    };
    let mut properties = base_properties(mode);
    properties.set("trigger", Value::from(trigger));
    properties.set("outcome", Value::from(outcome));
    properties.set(
        "sessions_imported_count",
        Value::from(report.chats_imported),
    );
    properties.set("sessions_kept_count", Value::from(report.kept.len()));
    properties.set("files_imported_count", Value::from(report.files_imported));
    properties.set(
        "config_entries_added_count",
        Value::from(report.config_added.len()),
    );
    properties.set("bytes_bucket", Value::from(bucket));
    properties.set("duration_ms", Value::from(duration_ms));
    client.track("agent sessions imported", properties);
}

/// The size bucket of the bytes an import moved.
fn bytes_bucket(bytes: u64) -> &'static str {
    const MB: u64 = 1024 * 1024;
    match bytes {
        bytes if bytes < MB => "lt_1mb",
        bytes if bytes < 100 * MB => "lt_100mb",
        bytes if bytes < 1024 * MB => "lt_1gb",
        bytes if bytes < 10 * 1024 * MB => "lt_10gb",
        _ => "ge_10gb",
    }
}

/// Track a settled background import of JSONL session files into the SQLite
/// transcript store (`agent transcripts imported`): counts and a size bucket,
/// never a path or a session id.
pub fn track_transcripts_imported(
    client: &TelemetryClient,
    report: &crate::session::store::TranscriptImportReport,
    duration_ms: u64,
) {
    let mut properties = base_properties("daemon");
    properties.set("imported_count", Value::from(report.imported));
    properties.set("already_stored_count", Value::from(report.already_stored));
    properties.set("failed_count", Value::from(report.failed.len()));
    properties.set("bytes_bucket", Value::from(bytes_bucket(report.bytes)));
    properties.set("duration_ms", Value::from(duration_ms));
    client.track("agent transcripts imported", properties);
}

/// Track one `prime-agent export-jsonl` (`agent sessions exported`): `scope`
/// is `session` or `all`; counts only, never a path or a session id.
pub fn track_sessions_exported(
    client: &TelemetryClient,
    scope: &str,
    report: &crate::session::store::ExportReport,
) {
    let mut properties = base_properties("cli");
    properties.set("scope", Value::from(scope));
    properties.set("written_count", Value::from(report.written.len()));
    properties.set("unchanged_count", Value::from(report.unchanged.len()));
    properties.set("failed_count", Value::from(report.failed.len()));
    client.track("agent sessions exported", properties);
}

/// Track a deprecated kernel name a session's kernel told its one-time notice for (`kernel
/// deprecated alias used`): the name alone, from the kernel's fixed list
/// (`crate::kernel::scheme::DeprecatedNameObserver`), never a cell's text. Fire-and-forget from
/// the kernel's thread: `track` only queues.
pub fn track_deprecated_alias_used(client: &TelemetryClient, execution_mode: &str, alias: &str) {
    let mut properties = base_properties(execution_mode);
    properties.set("alias", Value::from(alias));
    client.track("kernel deprecated alias used", properties);
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use pa_telemetry::{MockSink, TelemetryClient, TelemetryClientConfig};

    use super::*;

    /// The sign-in event carries exactly its catalogued enums and duration
    /// (the catalog drops an unknown key or value, so a typo here would
    /// silently lose the property).
    #[tokio::test]
    async fn a_descriptor_sign_in_tracks_its_catalogued_properties() {
        let mock = Arc::new(MockSink::new());
        let mut config = TelemetryClientConfig::new("install-1");
        config.sinks = vec![mock.clone() as Arc<dyn pa_telemetry::TelemetrySink>];
        let client = TelemetryClient::spawn(config).expect("spawn client");
        track_provider_oauth_login(
            &client,
            OAuthLoginSurface::Tui,
            &crate::auth::SignInAttempt {
                method: Some(crate::auth::SignInMethod::DeviceCode),
                result: Err(crate::auth::SignInError::Cancelled),
            },
            1_234,
        );
        client.shutdown().await.expect("flush");
        let events = mock.events();
        let properties = serde_json::to_value(&events[0].properties).expect("serialize");
        let picked: serde_json::Map<String, serde_json::Value> =
            ["surface", "flow", "outcome", "duration_ms"]
                .iter()
                .map(|key| ((*key).to_string(), properties[*key].clone()))
                .collect();
        assert_eq!(
            (events[0].name.as_str(), serde_json::Value::Object(picked)),
            (
                "agent provider oauth login",
                serde_json::json!({ "surface": "tui", "flow": "device_code",
                    "outcome": "canceled", "duration_ms": 1234 })
            )
        );
    }

    /// The transcript store's import and export events carry exactly their
    /// catalogued counts (a key the catalog does not know would be dropped).
    #[tokio::test]
    async fn the_transcript_import_and_export_track_their_catalogued_counts() {
        let mock = Arc::new(MockSink::new());
        let mut config = TelemetryClientConfig::new("install-1");
        config.sinks = vec![mock.clone() as Arc<dyn pa_telemetry::TelemetrySink>];
        let client = TelemetryClient::spawn(config).expect("spawn client");
        track_transcripts_imported(
            &client,
            &crate::session::store::TranscriptImportReport {
                imported: 3,
                bytes: 2 * 1024 * 1024,
                already_stored: 1,
                failed: vec![("/x.jsonl".into(), "unreadable".to_string())],
            },
            40,
        );
        track_sessions_exported(
            &client,
            "all",
            &crate::session::store::ExportReport {
                written: vec!["/out/a.jsonl".into(), "/out/b.jsonl".into()],
                ..crate::session::store::ExportReport::default()
            },
        );
        client.shutdown().await.expect("flush");
        let picked: Vec<(String, serde_json::Value)> = mock
            .events()
            .iter()
            .map(|event| {
                let properties = serde_json::to_value(&event.properties).expect("serialize");
                let counts: serde_json::Map<String, serde_json::Value> = properties
                    .as_object()
                    .expect("properties")
                    .iter()
                    .filter(|(key, _)| {
                        key.ends_with("_count")
                            || key.as_str() == "bytes_bucket"
                            || key.as_str() == "scope"
                    })
                    .map(|(key, value)| (key.clone(), value.clone()))
                    .collect();
                (event.name.clone(), serde_json::Value::Object(counts))
            })
            .collect();
        assert_eq!(
            picked,
            vec![
                (
                    "agent transcripts imported".to_string(),
                    serde_json::json!({ "imported_count": 3, "already_stored_count": 1,
                        "failed_count": 1, "bytes_bucket": "lt_100mb" })
                ),
                (
                    "agent sessions exported".to_string(),
                    serde_json::json!({ "scope": "all", "written_count": 2,
                        "unchanged_count": 0, "failed_count": 0 })
                ),
            ]
        );
    }

    /// A deprecated name's notice tracks the catalogued `alias` (a key the
    /// catalog does not know would be dropped).
    #[tokio::test]
    async fn a_deprecated_name_tracks_its_catalogued_alias() {
        let mock = Arc::new(MockSink::new());
        let mut config = TelemetryClientConfig::new("install-1");
        config.sinks = vec![mock.clone() as Arc<dyn pa_telemetry::TelemetrySink>];
        let client = TelemetryClient::spawn(config).expect("spawn client");
        track_deprecated_alias_used(&client, "interactive", "cell-status");
        client.shutdown().await.expect("flush");
        let events = mock.events();
        let properties = serde_json::to_value(&events[0].properties).expect("serialize");
        assert_eq!(
            (events[0].name.as_str(), &properties["alias"]),
            (
                "kernel deprecated alias used",
                &serde_json::json!("cell-status")
            )
        );
    }
}
