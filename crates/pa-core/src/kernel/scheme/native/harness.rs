//! The continual harness store from a cell: the `harness-*` functions.
//!
//! Memories, prompt notes, skills, subagent specs, and refinement events
//! live in `harness/harness_state.json`: the session-local store under the
//! session's artifact dir, or the cross-session one under the agent dir
//! (`#:global #t`, or an id written `global:<id>`). The file is the one
//! `/refine` writes, and it is read and
//! written here through [`crate::refinement`]'s own loader and locked
//! writer, so every writer agrees on its format and its lock.
//!
//! A factory entry is written only while the `factory.enabled` setting is
//! on, and only with a spec (`arguments.dag` or `arguments.machine`) that
//! passes the factory's write-time validator; deleting one stays possible
//! while the factory is off.

use std::path::{Path, PathBuf};

use anyhow::{anyhow, bail};
use serde_json::{json, Map, Value};

use crate::refinement::ranking::{
    harness_query_term_idf, is_cjk, score_harness_entry_for_query, HarnessQueryTerms,
};
use crate::refinement::{
    get_global_harness_state_dir, get_harness_state_path, get_local_harness_state_dir,
    load_harness_state, try_update_harness_state, HarnessEntry, HarnessRefinementEvent,
    HarnessScope, HarnessState, RefinementKind,
};
use crate::session::manager::format_iso_now;

/// The kinds in the order the overview lists them.
const KINDS: [(RefinementKind, &str); 5] = [
    (RefinementKind::Prompt, "prompt"),
    (RefinementKind::Memory, "memory"),
    (RefinementKind::Skill, "skill"),
    (RefinementKind::Subagent, "subagent"),
    (RefinementKind::Factory, "factory"),
];

/// A delete that named no stored entry: the store is left as it was.
#[derive(Debug)]
struct NoSuchEntry;

impl std::fmt::Display for NoSuchEntry {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("no such entry")
    }
}

impl std::error::Error for NoSuchEntry {}

/// How a value reads in a rejection: what it is, not what it holds.
fn type_name(value: &Value) -> &'static str {
    match value {
        Value::Null => "nothing",
        Value::Bool(_) => "a boolean",
        Value::Number(_) => "a number",
        Value::String(text) if text.is_empty() => "an empty string",
        Value::String(_) => "a string",
        Value::Array(_) => "a list",
        Value::Object(_) => "a hash",
    }
}

/// The non-empty string in `field` of a write, or the rejection naming the
/// entry and the field.
fn required_text<'a>(
    kind: &str,
    entry: &str,
    field: &str,
    value: &'a Value,
) -> anyhow::Result<&'a str> {
    value
        .as_str()
        .filter(|text| !text.is_empty())
        .ok_or_else(|| {
            anyhow!(
                "{kind} entry '{entry}' rejected: {field} must be a non-empty string, got {}",
                type_name(value)
            )
        })
}

/// The hash in `field` of a write when one was given, or the rejection.
fn optional_record(
    kind: &str,
    entry: &str,
    field: &str,
    value: &Value,
) -> anyhow::Result<Option<Map<String, Value>>> {
    match value {
        Value::Null => Ok(None),
        Value::Object(fields) => Ok(Some(fields.clone())),
        Value::Bool(_) | Value::Number(_) | Value::String(_) | Value::Array(_) => Err(anyhow!(
            "{kind} entry '{entry}' rejected: {field} must be a hash when provided, got {}",
            type_name(value)
        )),
    }
}

/// `text` cut to `limit` characters, the last three of them an ellipsis.
fn clipped(text: &str, limit: usize) -> String {
    if text.chars().count() <= limit {
        return text.to_string();
    }
    let kept: String = text.chars().take(limit - 3).collect();
    format!("{kept}...")
}

/// One session's harness stores.
struct Harness {
    agent_dir: Option<PathBuf>,
    artifact_dir: Option<PathBuf>,
    /// Counts the global entries this session creates and finds.
    reuse: Option<crate::reuse::Recorder>,
}

impl Harness {
    /// The store a call addresses: its directory (`None`: this session has
    /// no local store) and scope. An id written `global:<id>` or
    /// `local:<id>`, as the overview shows it, is returned bare, and its
    /// `global:` prefix selects the global store.
    fn store<'a>(
        &self,
        options: &'a Value,
    ) -> anyhow::Result<(Option<PathBuf>, HarnessScope, Option<&'a str>)> {
        let mut global = options.get("global").and_then(Value::as_bool) == Some(true);
        let id = options
            .get("id")
            .and_then(Value::as_str)
            .map(|id| match id.split_once(':') {
                Some(("global", rest)) if !rest.is_empty() => {
                    global = true;
                    rest
                }
                Some(("local", rest)) if !rest.is_empty() => rest,
                Some(_) | None => id,
            });
        if !global {
            return Ok((
                get_local_harness_state_dir(self.artifact_dir.as_deref()),
                HarnessScope::Local,
                id,
            ));
        }
        let agent_dir = self.agent_dir.as_deref().ok_or_else(|| {
            anyhow!("this kernel was started without the session's agent dir, where the global harness store lives")
        })?;
        Ok((
            Some(get_global_harness_state_dir(agent_dir)),
            HarnessScope::Global,
            id,
        ))
    }

    /// The kind `name` names.
    fn kind_named(name: &Value) -> anyhow::Result<RefinementKind> {
        KINDS
            .iter()
            .find(|(_, known)| name == *known)
            .map(|(kind, _)| *kind)
            .ok_or_else(|| {
                anyhow!("unknown harness kind {name}; expected one of prompt, memory, skill, subagent, factory")
            })
    }

    /// The store a write addresses: an unsaved session has no local one.
    fn writable(dir: Option<PathBuf>) -> anyhow::Result<PathBuf> {
        dir.ok_or_else(|| {
            anyhow!(
                "this session is not saved, so it has no local harness store; pass #:global #t to persist across sessions"
            )
        })
    }

    /// Every entry of `kind` (or of every kind), ordered by kind, path,
    /// title, then id.
    fn listed(state: &HarnessState, kind: Option<RefinementKind>) -> Vec<HarnessEntry> {
        let mut entries: Vec<HarnessEntry> = KINDS
            .iter()
            .filter(|(known, _)| kind.is_none_or(|wanted| wanted == *known))
            .flat_map(|(known, _)| state.entries[known].values().cloned())
            .collect();
        entries.sort_by(|left, right| {
            (left.kind, &left.path, &left.title, &left.id).cmp(&(
                right.kind,
                &right.path,
                &right.title,
                &right.id,
            ))
        });
        entries
    }

    /// Create or update one entry: `{kind, id, content, title?, path?,
    /// reference?, arguments?, metadata?, global?}`. An entry that is not
    /// stored yet is created (titled after its id when no title is given);
    /// a stored one keeps every field the write omits.
    fn write(&self, options: &Value) -> anyhow::Result<Value> {
        let (dir, scope, given_id) = self.store(options)?;
        let dir = Self::writable(dir)?;
        let (kind, kind_name) = match options["kind"].as_str() {
            Some("prompt") => (RefinementKind::Prompt, "prompt"),
            Some("memory") => (RefinementKind::Memory, "memory"),
            Some("skill") => (RefinementKind::Skill, "skill"),
            Some("subagent") => (RefinementKind::Subagent, "subagent"),
            Some("factory") => (RefinementKind::Factory, "factory"),
            Some(_) | None => bail!(
                "unknown harness kind {}; expected one of prompt, memory, skill, subagent, factory",
                options["kind"]
            ),
        };
        // The factory gate comes before any spec work: while the factory is
        // off every factory write refuses with the one message.
        if kind == RefinementKind::Factory
            && !self
                .agent_dir
                .as_deref()
                .is_some_and(crate::refinement::factory_enabled)
        {
            bail!(crate::refinement::FACTORY_DISABLED_MESSAGE);
        }
        let shown = given_id.filter(|id| !id.is_empty()).unwrap_or("<unnamed>");
        required_text(kind_name, shown, "name", &options["id"])?;
        let id = given_id.unwrap_or_default().to_string();
        let title = if options["title"].is_null() {
            None
        } else {
            Some(required_text(kind_name, &id, "title", &options["title"])?)
        };
        let content = required_text(kind_name, &id, "content", &options["content"])?;
        let path = if options["path"].is_null() {
            None
        } else {
            Some(required_text(kind_name, &id, "path", &options["path"])?)
        };
        let reference = optional_record(kind_name, &id, "reference", &options["reference"])?;
        let arguments = optional_record(kind_name, &id, "arguments", &options["arguments"])?;
        let metadata = optional_record(kind_name, &id, "metadata", &options["metadata"])?;
        if let Some(reference) = reference.as_ref().filter(|_| kind == RefinementKind::Skill) {
            if let Some(problem) = crate::refinement::planner::skill_reference_problem(reference) {
                bail!("skill entry '{id}' rejected: {problem}");
            }
        }
        // An invalid factory spec never reaches the store through any
        // writer. A write that omits the arguments keeps the stored spec; a
        // new factory needs one (checked below, once the store is read).
        if kind == RefinementKind::Factory {
            if let Some(arguments) = &arguments {
                let given = |key: &str| arguments.get(key).filter(|spec| !spec.is_null());
                let problem = match (given("dag"), given("machine")) {
                    (Some(_), Some(_)) => Some("pass either dag or machine, not both".to_string()),
                    (dag, machine) => match machine.or(dag).filter(|spec| spec.is_object()) {
                        None => Some(
                            "factory entries require a dag or machine object in arguments"
                                .to_string(),
                        ),
                        Some(spec) => {
                            Some(crate::kernel::scheme::validate_factory_spec(spec).join("; "))
                                .filter(|errors| !errors.is_empty())
                        }
                    },
                };
                if let Some(problem) = problem {
                    bail!("factory entry '{id}' rejected: {problem}");
                }
            }
        }
        let mut created = false;
        let (entry, _) = try_update_harness_state(&dir, scope, |state| {
            let records = state.entries.entry(kind).or_default();
            let entry = if let Some(stored) = records.get(&id) {
                HarnessEntry {
                    title: title.map_or_else(|| stored.title.clone(), str::to_string),
                    content: content.to_string(),
                    path: path.map_or_else(|| stored.path.clone(), str::to_string),
                    reference: reference
                        .clone()
                        .unwrap_or_else(|| stored.reference.clone()),
                    arguments: arguments
                        .clone()
                        .unwrap_or_else(|| stored.arguments.clone()),
                    metadata: metadata.clone().unwrap_or_else(|| stored.metadata.clone()),
                    source: "agent".to_string(),
                    updated_at: format_iso_now(),
                    version: stored.version + 1,
                    ..stored.clone()
                }
            } else {
                if kind == RefinementKind::Skill && reference.is_none() {
                    bail!("skill entry '{id}' rejected: skill entries require a Scheme reference");
                }
                if kind == RefinementKind::Factory && arguments.is_none() {
                    bail!(
                        "factory entry '{id}' rejected: factory entries require a dag or machine object in arguments"
                    );
                }
                created = true;
                let now = format_iso_now();
                HarnessEntry {
                    id: id.clone(),
                    kind,
                    title: title.unwrap_or(&id).to_string(),
                    content: content.to_string(),
                    path: path
                        .unwrap_or(if kind == RefinementKind::Prompt {
                            "policy"
                        } else {
                            "general"
                        })
                        .to_string(),
                    scope: Some(scope),
                    reference: reference.clone().unwrap_or_default(),
                    arguments: arguments.clone().unwrap_or_default(),
                    metadata: metadata.clone().unwrap_or_default(),
                    source: "agent".to_string(),
                    created_at: now.clone(),
                    updated_at: now,
                    version: 1,
                }
            };
            records.insert(id.clone(), entry.clone());
            Ok(entry)
        })?;
        if let Some(reuse) = self
            .reuse
            .as_ref()
            .filter(|_| created && scope == HarnessScope::Global)
        {
            // The entry is stored: a ledger that cannot be written is the
            // ledger's loss, not the call's.
            if let Err(error) = reuse.record(
                crate::reuse::Event::Created(crate::reuse::Creation::New),
                &[crate::reuse::EntryKey::Harness(kind, id)],
            ) {
                tracing::warn!("the reuse ledger was not updated: {error:#}");
            }
        }
        Ok(serde_json::to_value(entry)?)
    }

    /// Delete one entry: `{kind, id, global?}`; whether it was stored.
    fn delete(&self, options: &Value) -> anyhow::Result<Value> {
        let (dir, scope, id) = self.store(options)?;
        let dir = Self::writable(dir)?;
        let id = id.unwrap_or_default();
        let kind = Self::kind_named(&options["kind"])?;
        let removed = try_update_harness_state(&dir, scope, |state| {
            state
                .entries
                .get_mut(&kind)
                .and_then(|records| records.remove(id))
                .map(|_| ())
                .ok_or_else(|| anyhow!(NoSuchEntry))
        });
        match removed {
            Ok(_) => {
                if let Some(reuse) = self
                    .reuse
                    .as_ref()
                    .filter(|_| scope == HarnessScope::Global)
                {
                    if let Err(error) = crate::reuse::forget(
                        reuse.agent_dir(),
                        &[crate::reuse::EntryKey::Harness(kind, id.to_string())],
                    ) {
                        tracing::warn!("the reuse ledger was not updated: {error:#}");
                    }
                }
                Ok(json!(true))
            }
            Err(error) if error.is::<NoSuchEntry>() => Ok(json!(false)),
            Err(error) => Err(error),
        }
    }

    /// Record one refinement pass: `{trigger, changes, evidence, outcome,
    /// id?, global?}`; the stored event.
    fn record_refinement(&self, options: &Value) -> anyhow::Result<Value> {
        let (dir, scope, id) = self.store(options)?;
        let dir = Self::writable(dir)?;
        let trigger = options["trigger"]
            .as_str()
            .filter(|trigger| !trigger.is_empty())
            .ok_or_else(|| {
                anyhow!(
                    "refinement event rejected: trigger must be a non-empty string, got {}",
                    type_name(&options["trigger"])
                )
            })?;
        let changes: Vec<String> = match &options["changes"] {
            Value::String(change) if !change.is_empty() => vec![change.clone()],
            Value::Array(changes)
                if changes
                    .iter()
                    .all(|change| change.as_str().is_some_and(|text| !text.is_empty())) =>
            {
                changes
                    .iter()
                    .filter_map(|change| change.as_str().map(str::to_string))
                    .collect()
            }
            Value::Null
            | Value::Bool(_)
            | Value::Number(_)
            | Value::String(_)
            | Value::Array(_)
            | Value::Object(_) => bail!(
                "refinement event rejected: changes must be a non-empty string or a list of non-empty strings, got {}",
                type_name(&options["changes"])
            ),
        };
        let text = |field: &str| {
            options[field].as_str().map(str::to_string).ok_or_else(|| {
                anyhow!(
                    "refinement event rejected: {field} must be a string when provided, got {}",
                    type_name(&options[field])
                )
            })
        };
        let (evidence, outcome) = (text("evidence")?, text("outcome")?);
        if !options["id"].is_null() && id.is_none_or(str::is_empty) {
            bail!(
                "refinement event rejected: id must be a non-empty string when provided, got {}",
                type_name(&options["id"])
            );
        }
        let (event, _) = try_update_harness_state(&dir, scope, |state| {
            let event = HarnessRefinementEvent {
                id: id.map_or_else(
                    || format!("refine_{:04}", state.refinements.len() + 1),
                    str::to_string,
                ),
                trigger: trigger.to_string(),
                changes,
                evidence,
                outcome,
                created_at: format_iso_now(),
            };
            state.refinements.push(event.clone());
            Ok(event)
        })?;
        Ok(serde_json::to_value(event)?)
    }

    /// A readable summary of one store: `{max_entries_per_kind, global?}`.
    fn overview(&self, options: &Value) -> anyhow::Result<Value> {
        let (dir, scope, _) = self.store(options)?;
        let limit = options["max_entries_per_kind"]
            .as_u64()
            .and_then(|limit| usize::try_from(limit).ok())
            .ok_or_else(|| anyhow!("#:max-entries-per-kind must be a non-negative integer"))?;
        let (state, file, scope_name) = Self::read(dir.as_deref(), scope);
        let mut lines = vec![
            format!("Harness state ({scope_name}): {file}"),
            "Call contract: ids read [scope:id] and are accepted as written. Skill entries describe Scheme functions of installed skills (a reference naming the skill and the function, plus arguments): call them as their call pattern shows. An entry whose reference type is python predates the Scheme kernel and cannot be called. Spawn a subagent spec by composing a concise task prompt for (rlm-spawn task #:name \"worker\"): admission returns its handle at once, never the child's answer, and results arrive through agent messages or files. Factory entries declare state-machine workflows of subagent states and are written and run through the factory functions.".to_string(),
        ];
        for (kind, name) in KINDS {
            let entries = Self::listed(&state, Some(kind));
            lines.push(format!("{name}: {}", entries.len()));
            for entry in entries.iter().take(limit) {
                let summary = clipped(&entry.content.trim().replace('\n', " "), 120);
                let described = |label: &str, fields: &Map<String, Value>| {
                    if kind != RefinementKind::Skill || fields.is_empty() {
                        return String::new();
                    }
                    let mut sorted: Vec<(&String, &Value)> = fields.iter().collect();
                    sorted.sort_by_key(|(key, _)| *key);
                    let sorted: Map<String, Value> = sorted
                        .into_iter()
                        .map(|(key, value)| (key.clone(), value.clone()))
                        .collect();
                    format!(
                        " {label}={}",
                        clipped(&Value::Object(sorted).to_string(), 120)
                    )
                };
                lines.push(format!(
                    "  - [{scope_name}:{}] {} ({}, v{}){}{}: {summary}",
                    entry.id,
                    entry.title,
                    entry.path,
                    entry.version,
                    described("ref", &entry.reference),
                    described("args", &entry.arguments),
                ));
            }
            if entries.len() > limit {
                lines.push(format!("  - +{} more", entries.len() - limit));
            }
        }
        lines.push(format!("refinements: {}", state.refinements.len()));
        for event in state.refinements.iter().rev().take(5).rev() {
            lines.push(format!(
                "  - [{}] {}: {}",
                event.id,
                event.trigger,
                event.changes.join(", ")
            ));
        }
        Ok(json!(lines.join("\n")))
    }

    /// One store's state, where it is kept, and its scope's name. A session
    /// without a local store reads an empty one.
    fn read(dir: Option<&Path>, scope: HarnessScope) -> (HarnessState, String, &'static str) {
        let scope_name = match scope {
            HarnessScope::Local => "local",
            HarnessScope::Global => "global",
        };
        match dir {
            Some(dir) => (
                load_harness_state(dir, scope),
                get_harness_state_path(dir).to_string_lossy().into_owned(),
                scope_name,
            ),
            None => (
                crate::refinement::empty_harness_state(),
                "(none: this session is not saved)".to_string(),
                scope_name,
            ),
        }
    }

    /// Entries ranked by weighted term overlap with a query: `{query,
    /// kind?, limit, global?}`. A term scores in an entry's title, content,
    /// and path with id; matching more of them counts more, and a term rare
    /// among the entries outweighs one most of them hold. Ties go to the
    /// entry updated last.
    fn search(&self, options: &Value) -> anyhow::Result<Value> {
        let (dir, scope, _) = self.store(options)?;
        let query = options["query"]
            .as_str()
            .ok_or_else(|| anyhow!("the query must be a string"))?;
        let limit = options["limit"]
            .as_u64()
            .filter(|limit| *limit >= 1)
            .and_then(|limit| usize::try_from(limit).ok())
            .ok_or_else(|| anyhow!("#:limit must be a positive integer"))?;
        let kind = if options["kind"].is_null() {
            None
        } else {
            Some(Self::kind_named(&options["kind"])?)
        };
        // The query's lowercase runs of letters, digits, and marks of any
        // script: punctuation only separates them, and a run breaks where
        // CJK meets another script.
        let mut runs: Vec<Vec<char>> = Vec::new();
        let mut open = false;
        for letter in query.to_lowercase().chars() {
            if !letter.is_alphanumeric() && !unicode_normalization::char::is_combining_mark(letter)
            {
                open = false;
                continue;
            }
            match runs.last_mut() {
                Some(run)
                    if open
                        && run
                            .last()
                            .is_some_and(|last| is_cjk(*last) == is_cjk(letter)) =>
                {
                    run.push(letter);
                }
                Some(_) | None => runs.push(vec![letter]),
            }
            open = true;
        }
        // A CJK run becomes overlapping bigrams (it has no spaces between
        // words); an ASCII run is a term from three characters, a run of
        // another script from two. Each term counts once.
        let mut terms = HarnessQueryTerms::new();
        for run in runs {
            if run.iter().copied().any(is_cjk) && run.len() > 1 {
                terms.extend(run.windows(2).map(|pair| (pair.iter().collect(), 1.0)));
            } else if run.iter().copied().any(is_cjk)
                || run.len() >= if run.iter().all(char::is_ascii) { 3 } else { 2 }
            {
                terms.insert(run.iter().collect(), 1.0);
            }
        }
        let entries = Self::listed(&Self::read(dir.as_deref(), scope).0, kind);
        let idf = harness_query_term_idf(&entries, &terms);
        let mut ranked: Vec<(f64, HarnessEntry)> = entries
            .into_iter()
            .map(|entry| (score_harness_entry_for_query(&entry, &idf, None), entry))
            .filter(|(score, _)| *score > 0.0)
            .collect();
        ranked.sort_by(|(left_score, left), (right_score, right)| {
            right_score
                .total_cmp(left_score)
                .then_with(|| right.updated_at.cmp(&left.updated_at))
        });
        let found: Vec<HarnessEntry> = ranked
            .into_iter()
            .take(limit)
            .map(|(_, entry)| entry)
            .collect();
        if let Some(reuse) = self
            .reuse
            .as_ref()
            .filter(|_| scope == HarnessScope::Global)
        {
            let keys: Vec<crate::reuse::EntryKey> = found
                .iter()
                .map(|entry| crate::reuse::EntryKey::Harness(entry.kind, entry.id.clone()))
                .collect();
            if let Err(error) = reuse.record(crate::reuse::Event::Used, &keys) {
                tracing::warn!("the reuse ledger was not updated: {error:#}");
            }
        }
        Ok(serde_json::to_value(found)?)
    }

    /// One store in full: `{state_dir?, global?}` to `{scope, file_path,
    /// entries, refinements}`. `state_dir` reads another agent's store.
    fn state(&self, options: &Value) -> anyhow::Result<Value> {
        let (dir, scope, _) = self.store(options)?;
        let dir = match options["state_dir"].as_str() {
            Some(elsewhere) => Some(PathBuf::from(elsewhere)),
            None => dir,
        };
        let (state, file, scope_name) = Self::read(dir.as_deref(), scope);
        Ok(json!({
            "scope": scope_name,
            "file_path": file,
            "entries": state.entries,
            "refinements": state.refinements,
        }))
    }
}

/// Define `%harness-call` in a session's engine: `(operation payload-json)`
/// to the reply JSON its Scheme wrapper decodes.
pub(super) fn register(
    engine: &mut dyn crate::kernel::scheme::engine::KernelEngine,
    session: &crate::kernel::scheme::SessionEnvironment,
) {
    let harness = Harness {
        agent_dir: session.agent_dir.clone(),
        artifact_dir: session.artifact_dir.clone(),
        reuse: session.reuse.clone(),
    };
    let admission = session.admission.clone();
    super::define_request(
        engine,
        "%harness-call",
        move |operation: String, payload: String| -> String {
            let who = operation
                .split_once(':')
                .map_or(operation.as_str(), |(_, who)| who);
            let outcome = serde_json::from_str::<Value>(&payload)
                .map_err(|error| anyhow!("the payload is not JSON: {error}"))
                .and_then(|options| {
                    // These calls write files without the session's runtime.
                    pa_types::session_scope::ensure_live()?;
                    admission.admit(crate::kernel::call_policy::CallKind::Native {
                        family: crate::kernel::call_policy::NativeFamily::Harness,
                        name: who,
                    })?;
                    // The user's master switch, read on every call so a
                    // change in /settings applies at once.
                    let disabled = harness
                        .agent_dir
                        .as_deref()
                        .and_then(|dir| std::fs::read_to_string(dir.join("settings.json")).ok())
                        .and_then(|raw| serde_json::from_str::<Value>(&raw).ok())
                        .is_some_and(|document| {
                            document.get("harnessRefinements") == Some(&Value::Bool(false))
                        });
                    if disabled {
                        bail!("Harness refinements are disabled in /settings");
                    }
                    match operation
                        .split_once(':')
                        .map_or(operation.as_str(), |(verb, _)| verb)
                    {
                        "write" => harness.write(&options),
                        "delete" => harness.delete(&options),
                        "record-refinement" => harness.record_refinement(&options),
                        "overview" => harness.overview(&options),
                        "search" => harness.search(&options),
                        "state" => harness.state(&options),
                        unknown => Err(anyhow!("unknown harness operation: {unknown}")),
                    }
                });
            super::reply_json(who, outcome)
        },
    );
}

#[cfg(test)]
mod tests {
    use super::super::worktree::tests::evaluate;
    use super::*;
    use crate::kernel::scheme::engine::on_each_engine;
    use crate::kernel::scheme::{SchemeEngine, SchemeKernelOptions, SchemeKernelProvisioner};
    use crate::kernel::shared::HostRequestHandlers;
    use crate::tools::kernel_cell::{KernelExecuteOptions, KernelExecutor, KernelProvisioner};

    /// A kernel for the saved session `s1` under `root`.
    async fn kernel_under(engine: SchemeEngine, root: &Path) -> Box<dyn KernelExecutor> {
        SchemeKernelProvisioner::with_options(SchemeKernelOptions {
            engine,
            cwd: root.to_path_buf(),
            agent_dir: Some(root.join("agent")),
            artifact_dir: Some(root.join("sessions").join("s1")),
            ..SchemeKernelOptions::default()
        })
        .ensure(None, None)
        .await
        .unwrap()
    }

    /// The global store as the Python kernel's `rlm.harness` wrote it.
    const PYTHON_WRITTEN: &str = r#"{
  "schema": 1,
  "entries": {
    "prompt": {},
    "memory": {
      "deploy_steps": {
        "id": "deploy_steps",
        "kind": "memory",
        "title": "Deploy steps",
        "content": "run make deploy",
        "path": "ops",
        "scope": "global",
        "reference": {},
        "arguments": {},
        "metadata": {
          "tag": "release"
        },
        "source": "agent",
        "created_at": "2026-01-05T10:00:00.123456+00:00",
        "updated_at": "2026-01-05T10:00:00.123456+00:00",
        "version": 1
      }
    },
    "skill": {},
    "subagent": {},
    "factory": {}
  },
  "refinements": []
}"#;

    on_each_engine! {
    /// `harness-put` is an upsert: an entry the Python kernel wrote is
    /// updated in place (its omitted fields kept), new entries land in the
    /// store their scope names, and the file stays the one `/refine`'s
    /// loader reads.
    async fn entries_are_written_to_the_store_the_other_writers_share(engine) {
        let dir = tempfile::tempdir().unwrap();
        let global = dir.path().join("agent").join("harness");
        std::fs::create_dir_all(&global).unwrap();
        std::fs::write(get_harness_state_path(&global), PYTHON_WRITTEN).unwrap();
        let kernel = kernel_under(engine, dir.path()).await;
        let seen = |expression: &str| {
            format!(
                "(let ([entry {expression}]) (map (lambda (field) (hash-ref entry field)) '(id kind path scope source version created_at)))"
            )
        };
        let mut returned = Vec::new();
        for expression in [
            seen(r#"(harness-put "memory" "global:deploy_steps" "run make release" #:title "Deploy steps")"#),
            seen(r#"(harness-put "memory" "build_notes" "use make check" #:title "Build notes!" #:metadata (hash 'tag "ci"))"#),
            seen(r#"(harness-put "prompt" "tone" "be brief" #:title "Tone" #:global #t)"#),
            seen(
                r#"(harness-put "skill" "lint" "runs the linter" #:title "Lint" #:reference (hash 'type "scheme" 'skill "lint" 'callable "lint-run") #:arguments (hash 'path "str"))"#,
            ),
            r#"(harness-delete "memory" "build_notes")"#.to_string(),
            r#"(harness-delete "memory" "build_notes")"#.to_string(),
            r#"(map symbol->string (hash-keys->list (hash-ref (hash-ref (harness-query #:view "state") 'entries) 'skill)))"#
                .to_string(),
        ] {
            returned.push(evaluate(kernel.as_ref(), &expression).await.map(|mut value| {
                // The time of a new entry's creation is this run's.
                if value[5] == 1 {
                    value[6] = Value::Null;
                }
                value
            }));
        }
        let stored = load_harness_state(&global, HarnessScope::Global);
        let mut updated = stored.entries[&RefinementKind::Memory]["deploy_steps"].clone();
        updated.updated_at = String::new();
        let created = "2026-01-05T10:00:00.123456+00:00";
        assert_eq!(
            (
                returned,
                updated,
                stored.entries[&RefinementKind::Prompt]
                    .keys()
                    .map(String::as_str)
                    .collect::<Vec<_>>()
            ),
            (
                vec![
                    Ok(json!([
                        "deploy_steps",
                        "memory",
                        "ops",
                        "global",
                        "agent",
                        2,
                        created
                    ])),
                    Ok(json!([
                        "build_notes",
                        "memory",
                        "general",
                        "local",
                        "agent",
                        1,
                        null
                    ])),
                    Ok(json!([
                        "tone", "prompt", "policy", "global", "agent", 1, null
                    ])),
                    Ok(json!([
                        "lint", "skill", "general", "local", "agent", 1, null
                    ])),
                    Ok(json!(true)),
                    Ok(json!(false)),
                    Ok(json!(["lint"])),
                ],
                HarnessEntry {
                    id: "deploy_steps".to_string(),
                    kind: RefinementKind::Memory,
                    title: "Deploy steps".to_string(),
                    content: "run make release".to_string(),
                    path: "ops".to_string(),
                    scope: Some(HarnessScope::Global),
                    reference: Map::new(),
                    arguments: Map::new(),
                    metadata: json!({"tag": "release"}).as_object().unwrap().clone(),
                    source: "agent".to_string(),
                    created_at: created.to_string(),
                    updated_at: String::new(),
                    version: 2,
                },
                vec!["tone"],
            )
        );
    }
    }

    on_each_engine! {
    /// A write that would break the store or its contract is refused with
    /// the entry and the reason, and leaves the file as it was.
    async fn invalid_writes_are_refused_and_change_nothing(engine) {
        let dir = tempfile::tempdir().unwrap();
        let global = dir.path().join("agent").join("harness");
        std::fs::create_dir_all(&global).unwrap();
        std::fs::write(get_harness_state_path(&global), PYTHON_WRITTEN).unwrap();
        let kernel = kernel_under(engine, dir.path()).await;
        let unsaved =
            SchemeKernelProvisioner::new_on(engine, HostRequestHandlers::new(), dir.path())
                .ensure(None, None)
                .await
                .unwrap();
        let mut refused = Vec::new();
        for expression in [
            r#"(harness-put "memory" "title" (list "not" "text") #:global #t)"#,
            r#"(harness-put "skill" "lint" "runs the linter" #:global #t)"#,
            r#"(harness-put "skill" "lint" "runs the linter" #:reference (hash 'type "shell") #:global #t)"#,
            r#"(harness-put "refinement" #f "" #:trigger "" #:changes "a change" #:global #t)"#,
            r#"(harness-delete "memory" "missing" #:global #t)"#,
        ] {
            refused.push(evaluate(kernel.as_ref(), expression).await);
        }
        refused.push(evaluate(unsaved.as_ref(), r#"(harness-put "memory" "title" "text")"#).await);
        let untouched = std::fs::read_to_string(get_harness_state_path(&global)).unwrap();
        std::fs::write(
            dir.path().join("agent").join("settings.json"),
            r#"{"harnessRefinements": false}"#,
        )
        .unwrap();
        refused.push(evaluate(kernel.as_ref(), "(harness-query)").await);
        let raised = |reason: &str| Err(format!("Error: Generic:  {reason}"));
        assert_eq!(
            (refused, untouched),
            (
                vec![
                    raised("harness-put: memory entry 'title' rejected: content must be a non-empty string, got a list"),
                    raised("harness-put: skill entry 'lint' rejected: skill entries require a Scheme reference"),
                    raised("harness-put: skill entry 'lint' rejected: skill reference.type must be 'scheme'"),
                    raised("harness-put: refinement event rejected: trigger must be a non-empty string, got an empty string"),
                    Ok(json!(false)),
                    raised("harness-put: this session is not saved, so it has no local harness store; pass #:global #t to persist across sessions"),
                    raised("harness-query: Harness refinements are disabled in /settings"),
                ],
                PYTHON_WRITTEN.to_string(),
            )
        );
    }
    }

    on_each_engine! {
    /// Search ranks by the query's words (a rare word outweighs a common
    /// one, punctuation is no word), and the overview lists what is stored.
    async fn entries_are_searched_by_term_overlap_and_summarized(engine) {
        let dir = tempfile::tempdir().unwrap();
        let kernel = kernel_under(engine, dir.path()).await;
        let mut returned = Vec::new();
        for expression in [
            r#"(begin
                 (harness-put "memory" "deploy_checklist" "run the deploy script, then verify" #:title "Deploy checklist" #:path "ops")
                 (harness-put "memory" "deploy_rollback" "revert the deploy with the rollback script" #:title "Deploy rollback")
                 (harness-put "subagent" "reviewer" "review the diff for 修复登录 regressions" #:title "Reviewer")
                 (hash-ref (harness-put "refinement" #f "" #:trigger "the deploy failed twice" #:changes "create memory:deploy_rollback") 'id))"#,
            r#"(map (lambda (entry) (hash-ref entry 'id)) (harness-query "rollback deploy?"))"#,
            r#"(map (lambda (entry) (hash-ref entry 'id)) (harness-query "deploy" #:kind "subagent"))"#,
            r#"(map (lambda (entry) (hash-ref entry 'id)) (harness-query "登录 to" #:limit 1))"#,
            r#"(refine "tests flake" #:plan-only #t)"#,
            "(harness-query #:limit 1)",
        ] {
            returned.push(evaluate(kernel.as_ref(), expression).await);
        }
        let file = dir
            .path()
            .join("sessions")
            .join("s1")
            .join("harness")
            .join("harness_state.json");
        let overview = returned.pop().unwrap().unwrap();
        let lines: Vec<&str> = overview.as_str().unwrap().lines().collect();
        assert_eq!(
            (returned, lines[0], &lines[2..]),
            (
                vec![
                    Ok(json!("refine_0001")),
                    Ok(json!(["deploy_rollback", "deploy_checklist"])),
                    Ok(json!([])),
                    Ok(json!(["reviewer"])),
                    Ok(json!([
                        "Diagnose the repeated failure or opportunity: tests flake",
                        "Update the smallest useful prompt note, memory item, skill, or subagent spec.",
                        "Run the next action with the changed harness state, then record the outcome.",
                    ])),
                ],
                format!("Harness state (local): {}", file.display()).as_str(),
                &[
                    "prompt: 0",
                    "memory: 2",
                    "  - [local:deploy_rollback] Deploy rollback (general, v1): revert the deploy with the rollback script",
                    "  - +1 more",
                    "skill: 0",
                    "subagent: 1",
                    "  - [local:reviewer] Reviewer (general, v1): review the diff for 修复登录 regressions",
                    "factory: 0",
                    "refinements: 1",
                    "  - [refine_0001] the deploy failed twice: create memory:deploy_rollback",
                ][..],
            )
        );
    }
    }

    on_each_engine! {
    /// `harness-put "refinement"` records the pass `refine-record` recorded,
    /// and refuses an entry's options for it and its options for an entry.
    async fn a_refinement_put_records_what_refine_record_recorded(engine) {
        let dir = tempfile::tempdir().unwrap();
        let kernel = kernel_under(engine, dir.path()).await;
        // The alias prints its notice, so its record is read back by name.
        kernel
            .execute(
                r#"(define recorded (refine-record "the deploy failed twice" (list "create memory:a" "update skill:b") #:evidence "two runs" #:outcome "passed" #:id "r1"))"#,
                KernelExecuteOptions {
                    signal: None,
                    timeout_ms: None,
                    on_stream: None,
                    on_late_sent_agent_message: None,
                    tool_call_id: None,
                },
            )
            .await
            .unwrap();
        let mut returned = Vec::new();
        for expression in [
            "recorded",
            r#"(harness-put "refinement" "r2" "" #:trigger "the deploy failed twice" #:changes (list "create memory:a" "update skill:b") #:evidence "two runs" #:outcome "passed")"#,
            r#"(harness-put "refinement" #f "text" #:trigger "t" #:changes "c")"#,
            r#"(harness-put "refinement" #f "" #:trigger "t" #:changes "c" #:title "x")"#,
            r#"(harness-put "memory" "m" "text" #:trigger "t")"#,
        ] {
            returned.push(evaluate(kernel.as_ref(), expression).await.map(|mut row| {
                if let Some(row) = row.as_object_mut() {
                    row.remove("created_at");
                }
                row
            }));
        }
        let recorded = |id: &str| {
            Ok(json!({
                "id": id,
                "trigger": "the deploy failed twice",
                "changes": ["create memory:a", "update skill:b"],
                "evidence": "two runs",
                "outcome": "passed",
            }))
        };
        let raised = |reason: &str| Err(format!("Error: Generic:  {reason}"));
        assert_eq!(
            returned,
            vec![
                recorded("r1"),
                recorded("r2"),
                raised("harness-put: a refinement is its #:trigger and #:changes; its content is the empty string"),
                raised("harness-put: a refinement takes #:trigger, #:changes, #:evidence, #:outcome and #:global only"),
                Err(r#"Error: Generic: harness-put: #:trigger, #:changes, #:evidence and #:outcome record a refinement; pass the kind "refinement""#.to_string()),
            ]
        );
    }
    }
}
