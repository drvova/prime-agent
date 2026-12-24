//! The faux-script verification seam (`PRIME_AGENT_FAUX_SCRIPT`): the
//! script env parse, one per-child response queue per spawned child, the
//! scripted engine build, and the response-step parser. Never set by the
//! product.

use pa_core::session_engine::provider_adapter::{
    json_round_trip, switchable_stream_fn, ProviderTarget,
};

use crate::print_runtime::{
    ChildLane, HeadlessEmbedding, HeadlessEmbeddingFields, HeadlessEngine, ProviderTargetSlot,
    RunOptions,
};

/// The parsed `PRIME_AGENT_FAUX_SCRIPT` (the whole-process verification
/// seam; never set by the product): `None` on a live run, an error when
/// the script does not parse.
pub(crate) fn faux_script_env() -> Result<Option<serde_json::Value>, String> {
    script_env("PRIME_AGENT_FAUX_SCRIPT")
}

/// The script in the environment variable `name`: the JSON itself, or (as
/// the interactive and ACP harnesses give it to the supervisor) the path of
/// a file holding it, as the supervisor hands its worker one. `None` when
/// it is unset, an error when it does not parse.
pub(crate) fn script_env(name: &str) -> Result<Option<serde_json::Value>, String> {
    let Some(script) = std::env::var_os(name) else {
        return Ok(None);
    };
    match serde_json::from_str(&script.to_string_lossy()) {
        Ok(script) => Ok(Some(script)),
        // Not JSON itself: the path of a file that holds it.
        Err(error) => std::fs::read_to_string(&script)
            .ok()
            .and_then(|content| serde_json::from_str(&content).ok())
            .map(Some)
            .ok_or_else(|| format!("invalid {name}: {error}")),
    }
}

/// A runtime daemon session's own faux lane (`faux-<session id>`): its
/// registration and the transcript it last built on.
struct SessionLane {
    transcript: Option<std::path::PathBuf>,
    registration: pa_ai::faux::FauxProviderRegistration,
}

/// Every runtime daemon session's lane, by session id (the provider registry
/// they live in is process-global too).
static SESSION_LANES: std::sync::LazyLock<
    std::sync::Mutex<std::collections::HashMap<String, SessionLane>>,
> = std::sync::LazyLock::new(std::sync::Mutex::default);

/// The per-child faux queue: its own registered provider (keyed by the
/// child id, so siblings never share a response lane) and its steps.
pub(crate) struct FauxChildQueue {
    pub child_id: String,
    pub steps: Vec<pa_ai::faux::FauxResponseStep>,
    pub repeat_last: bool,
}

/// The faux-script engine: identical session assembly, scripted provider.
/// A spawned child in a scripted run registers its OWN provider (keyed by
/// the child id) with the queue under `children.<spawn name>`, so
/// multi-child runs stay deterministic (the registry is process-global).
pub(crate) async fn build_faux_engine_with(
    options: &RunOptions,
    script: &serde_json::Value,
    session_manager: Option<pa_core::session::manager::SessionManager>,
    // The execution mode label carries through the real path only.
    _execution_mode: &str,
    embedding: &HeadlessEmbedding,
) -> Result<HeadlessEngine, String> {
    let config = &options.config;
    // Response entries: a plain string answers with fixed text; `{"systemPrompt":
    // true}` answers with the request's system prompt; other objects go through the
    // shared faux-script parser.
    let response_steps = faux_response_steps(
        script
            .get("responses")
            .and_then(serde_json::Value::as_array)
            .ok_or_else(|| "PRIME_AGENT_FAUX_SCRIPT requires a responses array".to_string())?,
    )?;
    #[cfg(debug_assertions)]
    let response_steps = panic_on(script, response_steps);
    // A `reasoning` model makes the harness script thinking-capable turns so
    // thinking-level resolution can be verified without the network.
    let reasoning = script
        .get("reasoning")
        .and_then(serde_json::Value::as_bool)
        .unwrap_or(false);
    // The script pins the context window: threshold/overflow verifiers size it to the probe they
    // run.
    let context_window = script
        .get("contextWindow")
        .and_then(serde_json::Value::as_u64)
        .unwrap_or(100_000);
    // The stable faux identity (`api: "faux"`, `provider: "faux"`): fixtures can declare
    // faux-provider models in models.json. A spawned child gets its own api
    // lane so its queue never interleaves with its parent's.
    let (api, child_queue, session_lane) = match embedding {
        HeadlessEmbedding::Child { overrides, .. } => match &overrides.lane {
            ChildLane::Faux(queue) => (format!("faux-{}", queue.child_id), Some(queue), None),
            ChildLane::Real(_) => {
                return Err("a real-provider child builds through the headless builder".to_string());
            }
        },
        HeadlessEmbedding::Root { faux_lane, .. } => ("faux".to_string(), None, faux_lane.as_ref()),
        HeadlessEmbedding::Rpc => ("faux".to_string(), None, None),
    };
    let register = |api: String, (provider, id): (&str, &str)| {
        pa_ai::faux::register_faux_provider(pa_ai::faux::RegisterFauxProviderOptions {
            api: Some(api),
            provider: Some(provider.to_string()),
            models: Some(vec![pa_ai::faux::FauxModelDefinition {
                id: id.to_string(),
                name: Some("Faux Model".to_string()),
                reasoning: Some(reasoning),
                input: Some(vec![pa_types::ai::ModelInput::Text]),
                cost: None,
                context_window: Some(context_window),
                max_tokens: Some(4_096),
            }]),
            // A paced script (`tokensPerSecond`) keeps a turn running long
            // enough for a harness to act on it mid-stream.
            tokens_per_second: script
                .get("tokensPerSecond")
                .and_then(serde_json::Value::as_f64),
            ..Default::default()
        })
    };
    let script_queue = |registration: &pa_ai::faux::FauxProviderRegistration| {
        registration.set_responses(response_steps.clone());
        registration.set_repeat_last_response(
            script
                .get("repeatLastResponse")
                .and_then(serde_json::Value::as_bool)
                .unwrap_or(false),
        );
    };
    let registration = register(api, ("faux", "faux-1"));
    if let Some(queue) = child_queue {
        registration.set_responses(queue.steps.clone());
        registration.set_repeat_last_response(queue.repeat_last);
    } else {
        script_queue(&registration);
    }
    // A runtime daemon session answers from a queue of its own, as each
    // session of the supervisor does from its own worker's: the shared
    // `faux` lane above stays for a model a `models.json` names on it.
    let model = match session_lane {
        Some(session) => {
            let transcript = session_manager
                .as_ref()
                .and_then(pa_core::session::manager::SessionManager::get_session_file)
                .map(std::path::Path::to_path_buf);
            let mut lanes = SESSION_LANES
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            match lanes.get_mut(session) {
                // The session goes on in another transcript (a fork, an import): its
                // queue goes on with it, as the old worker's spans the replacements it
                // runs. A build on the same transcript (a crash's rebuild, a revival, a
                // stopped session opened again) starts the queue afresh, as a new
                // worker's does.
                Some(lane) if lane.transcript != transcript => {
                    lane.transcript = transcript;
                    lane.registration.get_model()
                }
                _ => {
                    // It presents the model the script names (`provider`, `modelId`), as
                    // each supervisor worker's scripted model does.
                    let text = |key: &str, default: &'static str| {
                        script
                            .get(key)
                            .and_then(serde_json::Value::as_str)
                            .unwrap_or(default)
                            .to_string()
                    };
                    let identity = (text("provider", "faux"), text("modelId", "faux-1"));
                    let own = register(format!("faux-{session}"), (&identity.0, &identity.1));
                    script_queue(&own);
                    let model = own.get_model();
                    lanes.insert(
                        session.clone(),
                        SessionLane {
                            transcript,
                            registration: own,
                        },
                    );
                    model
                }
            }
        }
        None => registration.get_model(),
    };
    let thinking_level = match embedding {
        HeadlessEmbedding::Child { overrides, .. } => {
            Some(pa_core::session_engine::provider_adapter::map_thinking_level(overrides.thinking))
        }
        HeadlessEmbedding::Root { .. } | HeadlessEmbedding::Rpc => {
            Some(super::resolve_thinking_level(config, &model))
        }
    };
    let agent_model = json_round_trip(&model).ok_or("model conversion failed")?;
    let provider_target: ProviderTargetSlot =
        std::sync::Arc::new(std::sync::RwLock::new(Some(ProviderTarget {
            api_key: None,
            model: model.clone(),
            service_tier: None,
            headers: None,
            admission_credential: None,
        })));
    let stream_fn = switchable_stream_fn(std::sync::Arc::clone(&provider_target));
    // The faux path shares the session-manager wiring with the real provider
    // path so binary-level tests can verify persistence without the network.
    let HeadlessEmbeddingFields {
        rlm_subagent_host,
        extra_host_handlers,
        rlm_depth,
        bash_wake,
        rpc_bash_wake,
        kernel_notice_sink,
        on_late_sent_agent_message,
        call_policy,
        cron_store,
        interaction,
    } = super::headless_embedding_fields(embedding);
    let isolation = match embedding {
        super::HeadlessEmbedding::Child { overrides, .. } => overrides.isolation,
        super::HeadlessEmbedding::Root { .. } | super::HeadlessEmbedding::Rpc => {
            pa_core::session_engine::engine::ContextIsolation::Shared
        }
    };
    let engine = pa_core::session_engine::engine::create_session_with(
        pa_core::session_engine::engine::SessionEngineConfig {
            on_late_sent_agent_message,
            cron_store,
            // The semantic-edge ledger as on the real path (no product telemetry, though).
            semantic_edges: session_manager
                .as_ref()
                .map(|manager| super::semantic_edge_identity(embedding, manager)),
            steering_mode: None,
            follow_up_mode: None,
            telemetry: None,
            cwd: config.cwd.clone(),
            agent_dir: config.agent_dir.clone(),
            mcp_manager: None,
            model: Some(agent_model),
            thinking_level,
            stream_fn: Some(stream_fn),
            tools: super::builtin_tools(&config.cwd),
            custom_system_prompt: config.system_prompt.clone(),
            prompt_guidelines: config.append_system_prompt.clone(),
            generic_mcp_servers: vec![],
            allow_recursion: None,
            session_manager,
            extra_host_handlers,
            conversation_log_path: None,
            // The resources the launch names, as on the real path (the
            // runtime daemon's ACP sessions forward `--skill` and
            // `--prompt-template`).
            additional_skill_paths: config
                .skills
                .iter()
                .map(|path| path.display().to_string())
                .collect(),
            additional_prompt_paths: config
                .prompt_templates
                .iter()
                .map(|path| path.display().to_string())
                .collect(),
            extra_builtin_skill_overrides: vec![],
            rlm_subagent_host,
            rlm_usage_store: None,
            progress_note_emit: None,
            interaction,
            rlm_depth,
            daemonless: true,
            model_info: Some(model.clone()),
            // A Rust-only verification harness: no background kernel boot in tests.
            prewarm_kernel: None,
            // The background-bash wake pair, the same seam the real
            // provider path wires (the scripted e2es drive the wake).
            bash_notice_wake: Some(std::sync::Arc::clone(&bash_wake)),
            kernel_notice_sink,
            call_policy,
            on_background_work_settled: Some(bash_wake),
            queued_goal_context_purge: None,
            queued_steering_probe: None,
            should_stop_after_turn: None,
            image_model_router: None,
        },
        isolation,
    )
    .await
    .map_err(|error| format!("{error:#}"))?;
    Ok(HeadlessEngine {
        engine,
        model,
        api_key: None,
        provider_target,
        rpc_bash_wake,
    })
}

/// One scripted response entry: a plain string answers with fixed text;
/// `{"systemPrompt": true}` answers with the request's system prompt;
/// other objects go through the shared faux-script parser.
pub(crate) fn faux_response_steps(
    entries: &[serde_json::Value],
) -> Result<Vec<pa_ai::faux::FauxResponseStep>, String> {
    entries
        .iter()
        .map(|entry| match entry {
            serde_json::Value::String(text) => Ok(pa_ai::faux::FauxResponseStep::Message(
                pa_ai::faux::faux_assistant_text_message(
                    text,
                    pa_ai::faux::FauxAssistantMessageOptions::default(),
                ),
            )),
            serde_json::Value::Object(map)
                if map.get("systemPrompt").and_then(serde_json::Value::as_bool) == Some(true) =>
            {
                Ok(pa_ai::faux::FauxResponseStep::Factory(std::sync::Arc::new(
                    |context, _options, _call, _model| {
                        Ok(pa_ai::faux::faux_assistant_text_message(
                            context.system_prompt.as_deref().unwrap_or_default(),
                            pa_ai::faux::FauxAssistantMessageOptions::default(),
                        ))
                    },
                )))
            }
            serde_json::Value::Object(_) => {
                pa_ai::faux::script::parse_faux_script(&serde_json::json!({
                    "responses": [entry]
                }))
                .map(|parsed| {
                    let mut steps = parsed.responses.into_iter();
                    let first = steps
                        .next()
                        .expect("an object entry parses into one response step");
                    debug_assert!(steps.next().is_none());
                    first
                })
            }
            _ => Ok(pa_ai::faux::FauxResponseStep::Message(
                pa_ai::faux::faux_assistant_text_message(
                    "",
                    pa_ai::faux::FauxAssistantMessageOptions::default(),
                ),
            )),
        })
        .collect()
}

/// The faux script's `panicOn` seam (debug builds only, as on the old
/// daemon's scripted engine): with `{"panicOn": {"message": "crash now",
/// "panic": "boom"}}`, the model request whose last user message is
/// `message` panics with `panic` where the provider answers it (a task on
/// the session's runtime), so the crash tests can crash a session's turn.
/// Every other request is answered by its step's message (a delayed step's
/// without its delay).
#[cfg(debug_assertions)]
fn panic_on(
    script: &serde_json::Value,
    steps: Vec<pa_ai::faux::FauxResponseStep>,
) -> Vec<pa_ai::faux::FauxResponseStep> {
    use pa_ai::faux::FauxResponseStep;
    let Some(fault) = script.get("panicOn") else {
        return steps;
    };
    let message = fault["message"].as_str().unwrap_or_default().to_string();
    let panic = fault["panic"]
        .as_str()
        .unwrap_or("scripted panic")
        .to_string();
    steps
        .into_iter()
        .map(|step| {
            let (message, panic) = (message.clone(), panic.clone());
            FauxResponseStep::Factory(std::sync::Arc::new(move |context, options, call, model| {
                let last_user = context.messages.iter().rev().find_map(|turn| {
                    let turn = serde_json::to_value(turn).ok()?;
                    (turn["role"] == "user").then(|| match &turn["content"] {
                        serde_json::Value::String(text) => text.clone(),
                        blocks => blocks
                            .as_array()
                            .into_iter()
                            .flatten()
                            .filter_map(|block| block["text"].as_str())
                            .collect::<String>(),
                    })
                });
                #[expect(
                    clippy::manual_assert,
                    reason = "the seam panics with the script's text alone, which an assertion would wrap"
                )]
                if last_user.as_deref() == Some(message.as_str()) {
                    panic!("{panic}");
                }
                match &step {
                    FauxResponseStep::Message(answer)
                    | FauxResponseStep::Delayed {
                        message: answer, ..
                    } => Ok(answer.clone()),
                    FauxResponseStep::Factory(factory) => factory(context, options, call, model),
                }
            }))
        })
        .collect()
}
