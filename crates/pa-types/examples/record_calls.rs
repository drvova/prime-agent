//! Records what this crate's functions answer, for the Odin packages that take over from it:
//! `cargo run -p pa-types --example record_calls`.
//!
//! `odin/<package>/testdata/calls.json` holds, by function, what it is `given`. This fills in
//! each `answer`.

use std::collections::BTreeMap;
use std::fmt::Write as _;
use std::path::Path;

use pa_types::ai::{self, ModelThinkingLevel, ServiceTier};
use pa_types::control::{self, Controller, ControllerConfig, RateBucket};
use pa_types::control::{DelegationOutcome, DepthController};
use pa_types::daemon::{self, agent_roster, framing, launch_env, message_delta};
use pa_types::event_log::{Event, Predicate, Topic, TopicFilter, TopicTrie};
use pa_types::incident::{self, IncidentEvent, IncidentLogEntry};
use pa_types::slash_commands::{self, SlashCommandExecution, SlashCommandRegistry};
use pa_types::{agent_traffic, better, billing, compaction, provider_usage, question};
use pa_types::{session, skill_blocks, todo, usage};
use serde::de::DeserializeOwned;
use serde_json::{json, Map, Value};

fn read<T: DeserializeOwned>(value: &Value) -> T {
    serde_json::from_value(value.clone()).unwrap_or_else(|error| panic!("{value}: {error}"))
}

fn text(value: &Value) -> &str {
    value
        .as_str()
        .unwrap_or_else(|| panic!("not a text: {value}"))
}

fn number(value: &Value) -> u64 {
    value
        .as_u64()
        .unwrap_or_else(|| panic!("not a number: {value}"))
}

fn small(value: &Value) -> u32 {
    u32::try_from(number(value)).expect("a small number")
}

fn list(value: &Value) -> &Vec<Value> {
    value
        .as_array()
        .unwrap_or_else(|| panic!("not a list: {value}"))
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().fold(String::new(), |mut text, byte| {
        write!(text, "{byte:02x}").expect("a string takes text");
        text
    })
}

fn unhex(text: &str) -> Vec<u8> {
    (0..text.len() / 2)
        .map(|i| u8::from_str_radix(&text[i * 2..i * 2 + 2], 16).expect("hex digits"))
        .collect()
}

fn ai_answer(name: &str, given: &Value) -> Value {
    match name {
        "kernel_tool_language" => json!(ai::kernel_tool_language(text(given))
            .map(|language| format!("{language:?}").to_lowercase())),
        "parse_diff_cut" => {
            json!(ai::DiffCut::parse(text(given)).map(|cut| [cut.added, cut.removed]))
        }
        "diff_cut_text" => {
            let [added, removed]: [usize; 2] = read(given);
            json!(ai::DiffCut { added, removed }.to_string())
        }
        "block" => {
            let block: ai::UserContentBlock = read(given);
            json!([block.text(), block.image()])
        }
        "content_text" => json!(read::<ai::UserContent>(given).text()),
        "native_compaction" => json!(read::<ai::UserMessage>(given).native_compaction()),
        "set_native_compaction" => {
            let mut message: ai::UserMessage = read(&given[0]);
            message.set_native_compaction(&read(&given[1]));
            json!(message)
        }
        "billing" => {
            let mut split = billing::BillingSplit::default();
            for call in list(&given[0]) {
                let mode: Option<billing::BillingMode> = read(&call[0]);
                split.add(mode.as_ref(), read(&call[1]));
            }
            split.merge(&read(&given[1]));
            json!(split)
        }
        "thinking" => {
            let model: ai::Model = read(given);
            json!({
                "supports": ai::supports_thinking(&model),
                "levels": ai::get_supported_thinking_levels(&model),
                "clamped": ai::EXTENDED_THINKING_LEVELS
                    .iter()
                    .map(|level| ai::clamp_thinking_level(&model, *level))
                    .collect::<Vec<ModelThinkingLevel>>(),
                "minimum": ai::minimum_reasoning(&model),
            })
        }
        "service_tiers" => {
            let model: ai::Model = read(given);
            let tiers: [ServiceTier; 5] =
                read(&json!(["auto", "default", "flex", "scale", "priority"]));
            json!({
                "supports": tiers.map(|tier| ai::supports_service_tier(&model, tier)),
                "clamped": tiers.map(|tier| ai::clamp_service_tier(Some(&model), Some(tier))),
                "clampedWithoutModel": tiers.map(|tier| ai::clamp_service_tier(None, Some(tier))),
                "unset": ai::clamp_service_tier(Some(&model), None),
                "fast": ai::supports_fast_mode(&model),
            })
        }
        "same_model" => {
            let [a, b]: [Option<ai::Model>; 2] = read(given);
            json!(ai::models_are_equal(a.as_ref(), b.as_ref()))
        }
        "compat_kind" => match read::<ai::ModelCompat>(given).kind() {
            Ok(ai::CompatKind::AnthropicMessages(compat)) => json!(["anthropic", compat]),
            Ok(ai::CompatKind::OpenAiResponses(compat)) => json!(["responses", compat]),
            Ok(ai::CompatKind::OpenAiCompletions(compat)) => json!(["completions", compat]),
            Err(_) => Value::Null,
        },
        _ => panic!("no such function: {name}"),
    }
}

fn config(given: &Value) -> ControllerConfig {
    let of = |index: usize| small(&given[index]);
    ControllerConfig {
        initial_concurrency: of(0),
        min_concurrency: of(1),
        max_concurrency: of(2),
        initial_rate_per_min: of(3),
        min_rate_per_min: of(4),
        max_rate_per_min: of(5),
        rate_step_per_min: of(6),
        decrease_keep_pct: of(7),
        latency_keep_pct: of(8),
        latency_rise_pct: of(9),
        latency_rise_samples: of(10),
        headroom_pct: of(11),
        decrease_spacing_ms: number(&given[12]),
        ceiling_ttl_ms: number(&given[13]),
    }
}

fn control_answer(name: &str, given: &Value) -> Value {
    match name {
        "service_deadline" => {
            json!(control::service_deadline_ms(
                read(&given[0]),
                number(&given[1])
            ))
        }
        "bucket" => {
            let mut bucket = RateBucket::new(small(&given[0]), number(&given[1]));
            list(&given[2])
                .iter()
                .map(|step| match text(&step[0]) {
                    "take" => match bucket.try_take(number(&step[1])) {
                        Ok(()) => json!(true),
                        Err(wait) => json!(wait),
                    },
                    "rate" => {
                        bucket.set_rate(small(&step[1]), number(&step[2]));
                        Value::Null
                    }
                    _ => {
                        bucket.sync(number(&step[1]), step[2].as_u64(), number(&step[3]));
                        Value::Null
                    }
                })
                .collect()
        }
        "controller" => {
            let now = number(&given[2]);
            let mut controller = if given[1].is_null() {
                Controller::new(config(&given[0]), now)
            } else {
                Controller::restore(config(&given[0]), read(&given[1]), now)
            };
            let mut told = vec![json!([controller.target(), controller.learned()])];
            for step in list(&given[3]) {
                let target = controller.observe(&read(&step[0]), number(&step[1]));
                told.push(json!([target, controller.learned()]));
            }
            json!(told)
        }
        "depth" => {
            let mut depth = DepthController::new();
            list(given)
                .iter()
                .map(|outcome| {
                    let change = depth.observe(match text(outcome) {
                        "checkedPassing" => DelegationOutcome::CheckedPassing,
                        "failed" => DelegationOutcome::Failed,
                        _ => DelegationOutcome::TimedOut,
                    });
                    json!([format!("{change:?}").to_lowercase(), depth.max_depth()])
                })
                .collect()
        }
        _ => panic!("no such function: {name}"),
    }
}

fn commands_answer(name: &str, given: &Value) -> Value {
    let registry = SlashCommandRegistry::builtin();
    match name {
        "table" => registry
            .all()
            .iter()
            .map(|command| {
                json!([
                    command.name,
                    command.aliases,
                    command.description,
                    command.argument_hint,
                    command.execution == SlashCommandExecution::Session,
                    command.takes_argument
                ])
            })
            .collect(),
        "find" => json!([
            registry.resolve_name(text(given)),
            registry.takes_argument(text(given)),
            registry.is_builtin(text(given)),
        ]),
        "parse_line" => json!(slash_commands::parse_slash_command(text(given))),
        "names" => json!(registry.suggestion_candidates()),
        "suggestion" => {
            let candidates = registry.suggestion_candidates();
            json!(slash_commands::find_slash_command_suggestion(
                text(given),
                &candidates
            ))
        }
        _ => panic!("no such function: {name}"),
    }
}

fn entry(entry: Option<IncidentLogEntry>) -> Value {
    json!(entry.map(|entry| json!([
        entry.time_ms,
        entry.level,
        entry.component,
        entry.msg,
        entry.socket_path,
        entry.pid,
        entry.fields
    ])))
}

fn events(events: &[IncidentEvent]) -> Value {
    events
        .iter()
        .map(|event| {
            json!([
                event.time_ms,
                event.severity.as_str(),
                event.category.as_str(),
                event.event_class,
                event.subject,
                event.summary,
                event.tokens
            ])
        })
        .collect()
}

fn incident_answer(name: &str, given: &Value) -> Value {
    match name {
        "duration_text" => json!(incident::format_incident_duration(read(given))),
        "parse_time" => json!(incident::timestamp_to_ms(text(given))),
        "parse_log_line" => entry(incident::parse_incident_log_line(text(given))),
        "parse_daemon_log_line" => entry(incident::parse_incident_daemon_log_line(text(given))),
        "worker_of_socket" => json!(incident::worker_id_from_socket_path(Some(text(given)))),
        "story" => {
            let entries: Vec<IncidentLogEntry> = list(given)
                .iter()
                .filter_map(|line| {
                    incident::parse_incident_log_line(text(line))
                        .or_else(|| incident::parse_incident_daemon_log_line(text(line)))
                })
                .collect();
            let told = incident::collect_incident_events(
                &entries,
                &incident::collect_worker_pid_map(&entries),
            );
            let stalls: BTreeMap<String, i64> =
                incident::latest_incident_stall_timeout_by_subject(&told)
                    .into_iter()
                    .collect();
            json!([
                events(&told),
                events(&incident::compute_incident_anomalies(&told)),
                stalls
            ])
        }
        _ => panic!("no such function: {name}"),
    }
}

fn session_answer(name: &str, given: &Value) -> Value {
    match name {
        "composer_outcome" => json!(better::classify_composer_outcome(
            text(&given[0]),
            text(&given[1]),
            given[2].as_str()
        )),
        "parse_skill_block" => json!(skill_blocks::parse_skill_block(text(given)).map(|block| [
            Some(block.name),
            Some(block.location),
            Some(block.content),
            block.user_message
        ])),
        "traffic_preview" => json!(agent_traffic::sanitize_agent_traffic_preview(text(given))),
        "context_usage" => {
            json!(usage::ContextUsage::of(
                number(&given[0]),
                number(&given[1])
            ))
        }
        "context_tokens" => json!(usage::calculate_context_tokens(given)),
        "finished_usage" => json!(usage::valid_assistant_usage(given)),
        "estimated_tokens" => json!(usage::estimate_tokens(given)),
        "is_compaction_threshold" => json!(compaction::is_valid_threshold_percent(read(given))),
        "used_fraction" => json!(read::<provider_usage::QuotaWindow>(given).used_fraction()),
        "total_tokens" => json!(read::<provider_usage::SpendTotals>(given).total_tokens()),
        "has_choice" => {
            json!(read::<question::QuestionItem>(&given[0]).has_choice(text(&given[1])))
        }
        "question_item" => {
            let question: question::Question = read(&given[0]);
            let index = usize::try_from(number(&given[1])).expect("an index");
            json!(question.item(index).map(|item| &item.text))
        }
        "form_answer" => {
            let values: question::FormValues = read(&given[0]);
            json!(values.at(usize::try_from(number(&given[1])).expect("an index")))
        }
        "image_bytes" => json!(read::<question::NoteImage>(given).byte_len()),
        "image_size_text" => json!(question::image_size_text(number(given))),
        "image_too_large" => json!(question::image_too_large(number(given))),
        "todo" => {
            let todo: todo::TodoList = read(given);
            json!([todo.closed_count(), todo.active(), todo.phases()])
        }
        "row_place" => {
            let row: session::FileEntry = read(given);
            json!([
                row.id().unwrap_or(""),
                row.parent_id().unwrap_or(""),
                row.timestamp()
            ])
        }
        "credential_pin" => json!(read::<session::SessionHeader>(given).credential_pin()),
        _ => panic!("no such function: {name}"),
    }
}

fn events_answer(name: &str, given: &Value) -> Value {
    let topic = |value: &Value| Topic::new(text(value)).expect("a topic");
    let filter = |value: &Value| TopicFilter::new(text(value)).expect("a filter");
    match name {
        "topic_problem" => {
            json!(Topic::new(text(given)).map_or_else(|error| error.to_string(), |_| String::new()))
        }
        "filter_problem" => {
            json!(TopicFilter::new(text(given))
                .map_or_else(|error| error.to_string(), |_| String::new()))
        }
        "is_live_only" => json!(topic(given).is_live_only()),
        "filters" => {
            let filters: Vec<TopicFilter> = list(&given[0]).iter().map(filter).collect();
            let mut trie = TopicTrie::new();
            for (value, filter) in filters.iter().enumerate() {
                trie.insert(filter, value);
            }
            let found = |trie: &TopicTrie<usize>| -> Vec<Vec<usize>> {
                list(&given[1])
                    .iter()
                    .map(|value| {
                        let mut found: Vec<usize> =
                            trie.matches(&topic(value)).into_iter().copied().collect();
                        found.sort_unstable();
                        found
                    })
                    .collect()
            };
            let all = found(&trie);
            let alone: Vec<Vec<usize>> = list(&given[1])
                .iter()
                .map(|value| {
                    let topic = topic(value);
                    (0..filters.len())
                        .filter(|i| filters[*i].matches(&topic))
                        .collect()
                })
                .collect();
            let removed: Vec<bool> = list(&given[2])
                .iter()
                .map(|pair| {
                    let value = usize::try_from(number(&pair[1])).expect("an index");
                    trie.remove(&filter(&pair[0]), &value)
                })
                .collect();
            json!([all, alone, removed, trie.len(), found(&trie)])
        }
        "holds" => json!(read::<Predicate>(&given[0]).holds(&given[1])),
        "hops_of" => json!(read::<Event>(given).hops()),
        "caused_by" => json!(read::<Event>(&given[0])
            .cause(
                topic(&given[1]),
                text(&given[2]),
                given[3].clone(),
                read(&given[4])
            )
            .ok()),
        _ => panic!("no such function: {name}"),
    }
}

fn budget(budget: &daemon::UpdateTimeoutBudget) -> Value {
    json!([
        budget.download_ms,
        budget.download_attempts,
        budget.prepare_rpc_ms,
        budget.prepare_ms,
        budget.prepared_expiry_ms,
        budget.worker_stop_ms,
        budget.worker_stop_extension_ms,
        budget.predecessor_exit_ms,
        budget.activate_ms,
        budget.boot_ms,
        budget.restore_per_session_ms,
        budget.restore_overall_ms
    ])
}

fn update_paths(given: &Value) -> Value {
    let agent_dir = Path::new(text(&given[0]));
    let socket_dir = daemon::socket_update_dir(agent_dir, text(&given[1]));
    let prepared = daemon::update_prepared_dir(&socket_dir, &read(&given[2]));
    json!([
        daemon::update_restarts_dir(agent_dir),
        socket_dir,
        daemon::update_intent_path(&socket_dir),
        daemon::update_status_path(&socket_dir),
        prepared,
        daemon::update_roster_path(&prepared),
        daemon::update_marker_path(&prepared),
        daemon::legacy_update_restarts_dir(agent_dir),
        daemon::legacy_update_restart_status(agent_dir),
    ])
}

fn daemon_answer(name: &str, given: &Value) -> Value {
    match name {
        "replay_since" => {
            let resume: Option<daemon::DaemonResumeCursor> = read(&given[0]);
            json!(daemon::replay_info(
                resume.as_ref(),
                number(&given[1]),
                text(&given[2])
            ))
        }
        "is_mutating" => json!(daemon::is_daemon_mutating_command(text(given))),
        "ends_a_run" => json!(daemon::is_update_drain_command(text(given))),
        "reads_history" => json!(read::<daemon::TranscriptPage>(given).reads_history()),
        "command_name" => json!(read::<daemon::DaemonCommand>(given).type_name()),
        "decode_delta" => {
            let mut decoder = message_delta::MessageDeltaDecoder::new();
            list(given)
                .iter()
                .map(|envelope| {
                    let mut envelope = envelope.clone();
                    let outcome = match decoder.decode(&mut envelope) {
                        message_delta::DeltaDecodeOutcome::Passthrough => "passed",
                        message_delta::DeltaDecodeOutcome::Restored => "restored",
                        message_delta::DeltaDecodeOutcome::Desynchronized => "outOfStep",
                    };
                    json!([outcome, envelope])
                })
                .collect()
        }
        "roster" => json!([
            agent_roster::classify_summary_value(given, false),
            agent_roster::classify_summary_value(given, true),
            agent_roster::roster_agent_id_for_summary(given),
            agent_roster::session_activity_detail(
                given,
                &agent_roster::SessionActivityOptions {
                    heartbeat_label: "heart".to_owned(),
                    idle_label: "none".to_owned(),
                }
            ),
            agent_roster::slim_roster_summary(given.clone()),
        ]),
        "marker_expiry" => json!(format!(
            "{:?}",
            daemon::prepared_marker_expiry(text(&given[0]), text(&given[1]))
        )
        .to_lowercase()),
        "update_budget" => {
            let set: BTreeMap<String, String> = read(given);
            budget(&daemon::UpdateTimeoutBudget::from_overrides(|key| {
                set.get(key).cloned()
            }))
        }
        "update_paths" => update_paths(given),
        "update_successors" => {
            // In whatever order: by name.
            let successors = json!(read::<daemon::UpdateState>(given).successors());
            let mut names: Vec<String> = read(&successors);
            names.sort();
            json!(names)
        }
        "launch_env" => {
            json!(launch_env::collect_launch_env(read::<
                BTreeMap<String, String>,
            >(given)))
        }
        _ => panic!("no such function: {name}"),
    }
}

fn frames_answer(name: &str, given: &Value) -> Value {
    let limits = framing::PrivateFrameLimits {
        max_header_bytes: usize::try_from(number(&given[0])).expect("a size"),
        max_payload_bytes: usize::try_from(number(&given[1])).expect("a size"),
    };
    match name {
        "frame" => {
            match framing::encode_private_frame(&given[2], &unhex(text(&given[3])), limits) {
                Ok(bytes) => json!([hex(&bytes)]),
                Err(error) => json!(error.to_string()),
            }
        }
        "push" => {
            let mut decoder = framing::PrivateFrameDecoder::new(limits);
            let mut told = Vec::new();
            for chunk in list(&given[2]) {
                match decoder.push(&unhex(text(chunk))) {
                    Ok(frames) => told.push(
                        frames
                            .iter()
                            .map(|frame| json!([frame.header, hex(&frame.payload)]))
                            .collect(),
                    ),
                    Err(error) => {
                        // What follows is the parser's own account of the JSON.
                        let problem = error.to_string();
                        let words = problem.split(" JSON: ").next().unwrap_or_default();
                        told.push(json!(words));
                        return json!(told);
                    }
                }
            }
            told.push(json!(decoder
                .finish()
                .map_or_else(|error| error.to_string(), |()| String::new())));
            json!(told)
        }
        _ => panic!("no such function: {name}"),
    }
}

/// Runs one of a package's functions on what it was given.
type Answer = fn(&str, &Value) -> Value;

fn main() {
    let packages: [(&str, Answer); 8] = [
        ("ai", ai_answer),
        ("control", control_answer),
        ("commands", commands_answer),
        ("incident", incident_answer),
        ("session", session_answer),
        ("events", events_answer),
        ("daemon", daemon_answer),
        ("frames", frames_answer),
    ];
    for (package, answer) in packages {
        let path = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../odin")
            .join(package)
            .join("testdata/calls.json");
        let given: Map<String, Value> =
            serde_json::from_slice(&std::fs::read(&path).expect("the calls are there"))
                .expect("the calls are JSON");
        let functions: Vec<String> = given
            .iter()
            .map(|(name, calls)| {
                let calls: Vec<String> = list(calls)
                    .iter()
                    .map(|call| {
                        let given = &call["given"];
                        format!(
                            "    {}",
                            json!({"given": given, "answer": answer(name, given)})
                        )
                    })
                    .collect();
                format!("  {}: [\n{}\n  ]", json!(name), calls.join(",\n"))
            })
            .collect();
        std::fs::write(&path, format!("{{\n{}\n}}\n", functions.join(",\n")))
            .expect("the recording is written");
    }
}
