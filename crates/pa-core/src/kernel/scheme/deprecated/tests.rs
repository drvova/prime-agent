//! Deprecated aliases through a real session kernel: each sends what its
//! replacement sends and tells its notice once per kernel.

use std::sync::{Arc, Mutex};

use serde_json::{json, Value};

use crate::kernel::scheme::engine::on_each_engine;
use crate::kernel::scheme::{SchemeEngine, SchemeKernelProvisioner};
use crate::kernel::shared::{host_handler, HostRequestHandlers, HostRequestPayload};
use crate::tools::kernel_cell::{KernelExecuteOptions, KernelExecutor, KernelProvisioner};

/// What each cell printed, or the error it raised.
async fn printed(kernel: &dyn KernelExecutor, cells: &[&str]) -> Vec<Result<String, String>> {
    let mut printed = Vec::new();
    for cell in cells {
        let result = kernel
            .execute(
                cell,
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
        printed.push(match result.error {
            None => Ok(result.stdout),
            Some(error) => Err(error.evalue),
        });
    }
    printed
}

/// The line an alias prints the first time a kernel calls it.
fn notice(old: &str, new: &str) -> String {
    format!("{old} is deprecated and goes away in the next release: use {new}\n")
}

/// A kernel whose `web.capture` and `web.extract` record what reaches them.
async fn recording(engine: SchemeEngine) -> (Box<dyn KernelExecutor>, Arc<Mutex<Vec<Value>>>) {
    let received = Arc::new(Mutex::new(Vec::new()));
    let mut handlers = HostRequestHandlers::new();
    for request_type in ["web.capture", "web.extract"] {
        let received = Arc::clone(&received);
        handlers.register(
            request_type,
            host_handler(move |payload: HostRequestPayload| {
                received.lock().unwrap().push(payload.data);
                async { Ok(json!({})) }
            }),
        );
    }
    let kernel = SchemeKernelProvisioner::new_on(engine, handlers, "/")
        .ensure(None, None)
        .await
        .unwrap();
    (kernel, received)
}

on_each_engine! {
/// `web-pdf`, `web-screenshot`, `web-capture` and `web-extract` send exactly
/// what the `web-read #:save` and `web-read #:select` calls they stand for
/// send, and each prints its notice the first time only.
async fn an_alias_sends_what_its_replacement_sends_and_tells_its_notice_once(engine) {
    let (kernel, received) = recording(engine, ).await;
    let returned = printed(
        kernel.as_ref(),
        &[
            r#"(web-pdf "https://example.org/" "a.pdf" #:background #t #:timeout 5)"#,
            r#"(web-pdf "https://example.org/" "a.pdf" #:background #t #:timeout 5)"#,
            r#"(web-read "https://example.org/" #:save "a.pdf" #:format "pdf" #:background #t #:timeout 5)"#,
            r#"(web-screenshot "https://example.org/" "a.png" #:full-page #t)"#,
            r#"(web-read "https://example.org/" #:save "a.png" #:full-page #t)"#,
            r#"(web-capture "https://example.org/" "a.png" #:viewport (list 800 600) #:cookies #f)"#,
            r#"(web-capture "https://example.org/" "a.png" #:viewport (list 800 600) #:cookies #f)"#,
            r#"(web-read "https://example.org/" #:save "a.png" #:format 'png #:viewport (list 800 600) #:cookies #f)"#,
            r#"(web-extract "<h1>x</h1>" (hash 'heading "h1") #:cookies #f)"#,
            r#"(web-read "<h1>x</h1>" #:select (hash 'heading "h1") #:cookies #f)"#,
        ],
    )
    .await;
    let received = received.lock().unwrap().clone();
    let told = |old: &str, new: &str| Ok(notice(old, new));
    assert_eq!(
        (returned, received.clone()),
        (
            vec![
                told("web-pdf", r#"(web-read source #:save path #:format "pdf")"#),
                Ok(String::new()),
                Ok(String::new()),
                told(
                    "web-screenshot",
                    r#"(web-read source #:save path #:format "png")"#
                ),
                Ok(String::new()),
                told("web-capture", "(web-read source #:save path #:format)"),
                Ok(String::new()),
                Ok(String::new()),
                told("web-extract", "(web-read source #:select selectors)"),
                Ok(String::new()),
            ],
            [2, 2, 2, 4, 4, 7, 7, 7, 9, 9]
                .map(|replacement| received[replacement].clone())
                .to_vec(),
        )
    );
}
}

on_each_engine! {
/// `web-read #:save` refuses a reading option, a reading format and an
/// option its file format does not take, `web-read` without it the capture's
/// options and formats, and `web-capture` keeps its own refusals, each
/// before the host hears of the call.
async fn an_option_the_format_or_reading_does_not_take_is_refused(engine) {
    let (kernel, received) = recording(engine, ).await;
    let returned = printed(
        kernel.as_ref(),
        &[
            r#"(web-read "https://example.org/" #:save "a.png" #:landscape #t)"#,
            r#"(web-read "https://example.org/" #:save "a.pdf" #:format 'pdf #:full-page #t)"#,
            r#"(web-read "https://example.org/" #:save "a.png" #:format 'text)"#,
            r#"(web-read "https://example.org/" #:save "a.png" #:section "intro")"#,
            r#"(web-read "https://example.org/" #:save "a.png" #:select (hash 'h "h1"))"#,
            r#"(web-read "https://example.org/" #:format "pdf")"#,
            r#"(web-read "https://example.org/" #:full-page #t)"#,
            r#"(web-read "https://example.org/" #:cookies #f)"#,
            r#"(web-read "https://example.org/" #:render #t)"#,
            r#"(web-read "https://example.org/" #:select (hash 'h "h1") #:max-chars 10)"#,
            r#"(web-capture "https://example.org/" "a.gif" #:format "gif")"#,
        ],
    )
    .await;
    assert_eq!(
        (returned, received.lock().unwrap().clone()),
        (
            [
                r#"web-read: #:landscape does not apply to #:format "png""#,
                r#"web-read: #:full-page does not apply to #:format "pdf""#,
                r#"web-read: #:format with #:save is "png" or "pdf"; the read formats apply without it"#,
                "web-read: #:section does not apply with #:save",
                "web-read: #:select does not apply with #:save",
                r#"web-read: #:format "pdf" applies with #:save only"#,
                "web-read: #:full-page applies with #:save only",
                "web-read: #:cookies applies with #:select or #:save only",
                "web-read: #:render applies with #:select only",
                "web-read: #:max-chars does not apply with #:select",
                r#"web-capture: #:format is "png" or "pdf""#,
            ]
            .map(|reason| Err(format!("Error: Generic: {reason}")))
            .to_vec(),
            Vec::<Value>::new(),
        )
    );
}
}

on_each_engine! {
/// `notify` sends the ping `agent-send #:to 'user` sends and returns whether
/// a user saw it, and prints its notice the first time.
async fn the_notify_alias_sends_what_agent_send_to_the_user_sends(engine) {
    let received = Arc::new(Mutex::new(Vec::new()));
    let mut handlers = HostRequestHandlers::new();
    let recorder = Arc::clone(&received);
    handlers.register(
        "notify.send",
        host_handler(move |payload: HostRequestPayload| {
            recorder.lock().unwrap().push(payload.data);
            async { Ok(json!({"delivered": true})) }
        }),
    );
    let kernel = SchemeKernelProvisioner::new_on(engine, handlers, "/")
        .ensure(None, None)
        .await
        .unwrap();
    let returned = printed(
        kernel.as_ref(),
        &[
            r#"(display (equal? (notify "done" #:level "warning") (agent-send "done" #:to 'user #:level "warning")))"#,
            r#"(display (notify "done" #:level "warning"))"#,
        ],
    )
    .await;
    let received = received.lock().unwrap().clone();
    assert_eq!(
        (returned, received),
        (
            vec![
                Ok(format!(
                    "{}#true",
                    notice("notify", "(agent-send message #:to 'user #:level)")
                )),
                Ok("#true".to_string()),
            ],
            vec![json!({"type": "notify.send", "message": "done", "level": "warning"}); 3],
        )
    );
}
}

on_each_engine! {
/// The todo, refinement and `better` functions their getter-setter forms
/// replaced send what those forms send (`better-evidence` its own request,
/// which `output-read` on the round's handle stands for), and the factory's
/// dry-run aliases answer what `factory-run #:check` answers; each prints its
/// notice the first time.
async fn a_getter_setter_alias_sends_what_its_replacement_sends(engine) {
    let received = Arc::new(Mutex::new(Vec::new()));
    let mut handlers = HostRequestHandlers::new();
    for request_type in [
        "todo.get",
        "todo.set",
        "refine.status",
        "refine.run",
        "better.checks",
        "better.evidence",
    ] {
        let received = Arc::clone(&received);
        handlers.register(
            request_type,
            host_handler(move |payload: HostRequestPayload| {
                received.lock().unwrap().push(payload.data);
                async { Ok(json!({})) }
            }),
        );
    }
    let kernel = SchemeKernelProvisioner::new_on(engine, handlers, "/")
        .ensure(None, None)
        .await
        .unwrap();
    let dag = r#"(hash 'nodes (list (hash 'id "b" 'subagent "w" 'depends_on (list "a")) (hash 'id "a" 'subagent "w")))"#;
    let returned = printed(
        kernel.as_ref(),
        &[
            r#"(begin (todo-get) (display ""))"#,
            r#"(begin (todo) (display ""))"#,
            r#"(begin (todo-set (list "ship")) (display ""))"#,
            r#"(begin (todo (list "ship")) (display ""))"#,
            r#"(begin (refine-status) (display ""))"#,
            r#"(begin (refine #:status #t) (display ""))"#,
            r#"(begin (refine-run "the loop" #:global #t) (display ""))"#,
            r#"(begin (refine "the loop" #:global #t) (display ""))"#,
            r#"(begin (better-checks) (display ""))"#,
            r#"(begin (better #:status #t) (display ""))"#,
            r#"(begin (better-evidence "out:0123456789") (display ""))"#,
            &format!(r#"(display (equal? (factory-validate {dag}) (factory-run {dag} #:check "errors")))"#),
            &format!(
                r#"(display (equal? (factory-canonicalize {dag}) (factory-run {dag} #:check "canonical")))"#
            ),
        ],
    )
    .await;
    let received = received.lock().unwrap().clone();
    let told = |old: &str, new: &str| Ok(notice(old, new));
    assert_eq!(
        (
            returned,
            [0, 2, 4, 6, 8]
                .map(|alias| received[alias].clone())
                .to_vec(),
            received[10].clone(),
        ),
        (
            vec![
                told("todo-get", "(todo)"),
                Ok(String::new()),
                told("todo-set", "(todo items #:merge)"),
                Ok(String::new()),
                told("refine-status", "(refine #:status #t)"),
                Ok(String::new()),
                told("refine-run", "(refine [instructions] #:global #:plan-only)"),
                Ok(String::new()),
                told("better-checks", "(better #:status #t)"),
                Ok(String::new()),
                told(
                    "better-evidence",
                    "(output-read handle) on the out:<id> handle a check round's notice names"
                ),
                Ok(format!(
                    "{}#true",
                    notice("factory-validate", r#"(factory-run spec #:check "errors")"#)
                )),
                Ok(format!(
                    "{}#true",
                    notice(
                        "factory-canonicalize",
                        r#"(factory-run spec #:check "canonical")"#
                    )
                )),
            ],
            [1, 3, 5, 7, 9]
                .map(|replacement| received[replacement].clone())
                .to_vec(),
            json!({"type": "better.evidence", "handle": "out:0123456789"}),
        )
    );
}
}

on_each_engine! {
/// `history-search`, `output-grep`, `checkpoint-create` and `checkpoint-list`
/// send what the `history-read #:search`, `output-read #:grep` and
/// `checkpoint` calls they stand for send and return what those return; each
/// prints its notice the first time.
async fn a_folded_read_or_checkpoint_alias_sends_what_its_replacement_sends(engine) {
    let received = Arc::new(Mutex::new(Vec::new()));
    let mut handlers = HostRequestHandlers::new();
    for (request_type, reply) in [
        (
            "rlm.session.search",
            json!({"hits": [{"session_id": "s9"}]}),
        ),
        ("ctx.grep", json!({"state": "stored", "text": "1:beta\n"})),
        ("checkpoint.create", json!({"checkpoint": {"id": "cp-1"}})),
        ("checkpoint.list", json!({"checkpoints": [{"id": "cp-1"}]})),
    ] {
        let received = Arc::clone(&received);
        handlers.register(
            request_type,
            host_handler(move |payload: HostRequestPayload| {
                received.lock().unwrap().push(payload.data);
                let reply = reply.clone();
                async move { Ok(reply) }
            }),
        );
    }
    let kernel = SchemeKernelProvisioner::new_on(engine, handlers, "/")
        .ensure(None, None)
        .await
        .unwrap();
    let returned = printed(
        kernel.as_ref(),
        &[
            r#"(display (equal? (history-search "parser bug" #:limit 3) (history-read #:search "parser bug" #:limit 3)))"#,
            r#"(display (equal? (output-grep "out:0123456789" "^beta" #:context 0) (output-read "out:0123456789" #:grep "^beta" #:context 0)))"#,
            r#"(display (equal? (checkpoint-create "before") (checkpoint "before")))"#,
            "(display (equal? (checkpoint-list) (checkpoint #:list #t)))",
        ],
    )
    .await;
    let received = received.lock().unwrap().clone();
    let told = |old: &str, new: &str| Ok(format!("{}#true", notice(old, new)));
    assert_eq!(
        (
            returned,
            [0, 2, 4, 6].map(|alias| received[alias].clone()).to_vec(),
        ),
        (
            vec![
                told("history-search", "(history-read #:search query #:limit)"),
                told(
                    "output-grep",
                    "(output-read handle #:grep pattern #:context #:max-matches)"
                ),
                told("checkpoint-create", "(checkpoint [label])"),
                told("checkpoint-list", "(checkpoint #:list #t)"),
            ],
            [1, 3, 5, 7]
                .map(|replacement| received[replacement].clone())
                .to_vec(),
        )
    );
}
}

on_each_engine! {
/// The goal functions `goal` replaced, and the cell, model and effort
/// functions `session-info` replaced, send what their replacements send (the
/// cell id is the same one), and each prints its notice the first time.
async fn a_goal_or_session_info_alias_sends_what_its_replacement_sends(engine) {
    let received = Arc::new(Mutex::new(Vec::new()));
    let mut handlers = HostRequestHandlers::new();
    for (request_type, reply) in [
        ("goal.get", json!({})),
        ("goal.create", json!({})),
        ("goal.complete", json!({})),
        ("rlm.find_models", json!({"models": []})),
        ("model.set_effort", json!({"thinkingLevel": "low"})),
    ] {
        let received = Arc::clone(&received);
        handlers.register(
            request_type,
            host_handler(move |payload: HostRequestPayload| {
                received.lock().unwrap().push(payload.data);
                let reply = reply.clone();
                async move { Ok(reply) }
            }),
        );
    }
    let kernel = SchemeKernelProvisioner::new_on(engine, handlers, "/")
        .ensure(None, None)
        .await
        .unwrap();
    let returned = printed(
        kernel.as_ref(),
        &[
            r#"(begin (goal-get) (display ""))"#,
            r#"(begin (goal) (display ""))"#,
            r#"(begin (goal-create "ship it" #:token-budget 500 #:check "make check") (display ""))"#,
            r#"(begin (goal "ship it" #:token-budget 500 #:check "make check") (display ""))"#,
            r#"(begin (goal-complete) (display ""))"#,
            r#"(begin (goal #:complete #t) (display ""))"#,
            r#"(begin (rlm-find-models "claude" #:limit 3) (display ""))"#,
            r#"(begin (session-info "models" #:query "claude" #:limit 3) (display ""))"#,
            r#"(display (model-set-effort "low"))"#,
            r#"(display (session-info "effort" "low"))"#,
            r#"(display (equal? (cell-id) (session-info "cell")))"#,
        ],
    )
    .await;
    let received = received.lock().unwrap().clone();
    assert_eq!(
        (
            returned,
            [0, 2, 4, 6, 8]
                .map(|alias| received[alias].clone())
                .to_vec(),
        ),
        (
            vec![
                Ok(notice("goal-get", "(goal)")),
                Ok(String::new()),
                Ok(notice(
                    "goal-create",
                    "(goal objective #:token-budget #:check #:verify #:max-cost-usd)"
                )),
                Ok(String::new()),
                Ok(notice("goal-complete", "(goal #:complete #t)")),
                Ok(String::new()),
                Ok(notice(
                    "rlm-find-models",
                    r#"(session-info "models" #:query #:limit)"#
                )),
                Ok(String::new()),
                Ok(format!(
                    "{}low",
                    notice("model-set-effort", r#"(session-info "effort" level)"#)
                )),
                Ok("low".to_string()),
                Ok(format!(
                    "{}#true",
                    notice("cell-id", r#"(session-info "cell")"#)
                )),
            ],
            [1, 3, 5, 7, 9]
                .map(|replacement| received[replacement].clone())
                .to_vec(),
        )
    );
}
}

on_each_engine! {
/// `checkpoint-restore` and `rlm-rename` send what `(checkpoint #:restore
/// id)` and `(session-info "name" new-name #:session-id)` send (the restore's
/// question id aside, which is fresh per call) and return what those return;
/// each prints its notice the first time.
async fn a_restore_or_rename_alias_sends_what_its_replacement_sends(engine) {
    let received = Arc::new(Mutex::new(Vec::new()));
    let mut handlers = HostRequestHandlers::new();
    for (request_type, reply) in [
        (
            "checkpoint.restore",
            json!({"status": "restored", "restored": 2}),
        ),
        ("rlm.rename", json!({"name": "beta"})),
    ] {
        let received = Arc::clone(&received);
        handlers.register(
            request_type,
            host_handler(move |payload: HostRequestPayload| {
                let mut data = payload.data;
                if let Some(fields) = data.as_object_mut() {
                    fields.remove("question_id");
                }
                received.lock().unwrap().push(data);
                let reply = reply.clone();
                async move { Ok(reply) }
            }),
        );
    }
    let kernel = SchemeKernelProvisioner::new_on(engine, handlers, "/")
        .ensure(None, None)
        .await
        .unwrap();
    let returned = printed(
        kernel.as_ref(),
        &[
            r#"(display (equal? (checkpoint-restore "cp-1") (checkpoint #:restore "cp-1")))"#,
            r#"(display (equal? (rlm-rename "beta" #:session-id "s2") (session-info "name" "beta" #:session-id "s2")))"#,
            r#"(display (equal? (rlm-rename "beta") (session-info "name" "beta")))"#,
        ],
    )
    .await;
    let received = received.lock().unwrap().clone();
    assert_eq!(
        (
            returned,
            [0, 2, 4].map(|alias| received[alias].clone()).to_vec(),
        ),
        (
            vec![
                Ok(format!(
                    "{}#true",
                    notice("checkpoint-restore", "(checkpoint #:restore id)")
                )),
                Ok(format!(
                    "{}#true",
                    notice(
                        "rlm-rename",
                        r#"(session-info "name" new-name #:session-id)"#
                    )
                )),
                Ok("#true".to_string()),
            ],
            [1, 3, 5]
                .map(|replacement| received[replacement].clone())
                .to_vec(),
        )
    );
}
}

on_each_engine! {
/// `rlm-progress-note` sends the note `agent-send #:to "parent" #:progress #t`
/// sends and returns its reply, and prints its notice the first time.
async fn the_progress_note_alias_sends_what_agent_send_progress_sends(engine) {
    let received = Arc::new(Mutex::new(Vec::new()));
    let mut handlers = HostRequestHandlers::new();
    let recorder = Arc::clone(&received);
    handlers.register(
        "rlm.progress.note",
        host_handler(move |payload: HostRequestPayload| {
            recorder.lock().unwrap().push(payload.data);
            async { Ok(json!({"accepted": true})) }
        }),
    );
    let kernel = SchemeKernelProvisioner::new_on(engine, handlers, "/")
        .ensure(None, None)
        .await
        .unwrap();
    let returned = printed(
        kernel.as_ref(),
        &[
            r#"(display (equal? (rlm-progress-note "half done") (agent-send "half done" #:to "parent" #:progress #t)))"#,
            r#"(begin (rlm-progress-note "half done") (display ""))"#,
        ],
    )
    .await;
    let received = received.lock().unwrap().clone();
    assert_eq!(
        (returned, received),
        (
            vec![
                Ok(format!(
                    "{}#true",
                    notice(
                        "rlm-progress-note",
                        r#"(agent-send message #:to "parent" #:progress #t)"#
                    )
                )),
                Ok(String::new()),
            ],
            vec![json!({"type": "rlm.progress.note", "message": "half done"}); 3],
        )
    );
}
}

on_each_engine! {
/// `event-subscribe`, `event-unsubscribe` and `event-wait` send what the
/// `event-define` and `job-wait #:kind "message"` calls they
/// stand for send and return what those return; each prints its notice the
/// first time.
async fn a_subscription_or_message_wait_alias_sends_what_its_replacement_sends(engine) {
    let received = Arc::new(Mutex::new(Vec::new()));
    let mut handlers = HostRequestHandlers::new();
    for (request_type, reply) in [
        ("event.subscribe", json!({"id": "sub-1", "source": "tick"})),
        ("event.unsubscribe", json!({"id": "sub-1"})),
        ("agent_message.wait", json!({"outcome": "timeout"})),
    ] {
        let received = Arc::clone(&received);
        handlers.register(
            request_type,
            host_handler(move |payload: HostRequestPayload| {
                received.lock().unwrap().push(payload.data);
                let reply = reply.clone();
                async move { Ok(reply) }
            }),
        );
    }
    let kernel = SchemeKernelProvisioner::new_on(engine, handlers, "/")
        .ensure(None, None)
        .await
        .unwrap();
    let returned = printed(
        kernel.as_ref(),
        &[
            r#"(display (equal? (event-subscribe "tick" "Check." #:filter (hash 'env "prod") #:delivery-mode "steer" #:label "ci") (event-define "tick" #:kind "subscription" #:prompt "Check." #:filter (hash 'env "prod") #:delivery-mode "steer" #:label "ci")))"#,
            r#"(display (equal? (event-unsubscribe (hash 'id "sub-1")) (event-define (hash 'id "sub-1") #:kind "subscription" #:remove #t)))"#,
            r#"(display (equal? (event-wait #:timeout-ms 500 #:sender "beta" #:sender-role "sibling") (job-wait #:kind "message" #:timeout-ms 500 #:sender "beta" #:sender-role "sibling")))"#,
        ],
    )
    .await;
    let received = received.lock().unwrap().clone();
    let told = |old: &str, new: &str| Ok(format!("{}#true", notice(old, new)));
    assert_eq!(
        (
            returned,
            [0, 2, 4].map(|alias| received[alias].clone()).to_vec(),
        ),
        (
            vec![
                told(
                    "event-subscribe",
                    r#"(event-define source #:kind "subscription" #:prompt #:filter #:delivery-mode #:label)"#
                ),
                told(
                    "event-unsubscribe",
                    r#"(event-define id #:kind "subscription" #:remove #t)"#
                ),
                told(
                    "event-wait",
                    r#"(job-wait #:kind "message" #:timeout-ms #:sender #:sender-role)"#
                ),
            ],
            [1, 3, 5]
                .map(|replacement| received[replacement].clone())
                .to_vec(),
        )
    );
}
}

on_each_engine! {
/// `mcp-login`, `factory-check` and `event-remove` send what the
/// `mcp-reload #:login`, `factory-run #:check` and `event-define #:remove`
/// calls they stand for send and return what those return; each prints its
/// notice the first time only.
async fn a_login_check_or_removal_alias_sends_what_its_replacement_sends(engine) {
    let received = Arc::new(Mutex::new(Vec::new()));
    let mut handlers = HostRequestHandlers::new();
    for (request_type, reply) in [
        (
            "mcp.begin_login",
            json!({"status": "unavailable", "message": "run /mcp login files"}),
        ),
        (
            "event.remove_source",
            json!({"removed": true, "subscriptionsRemoved": 1}),
        ),
    ] {
        let received = Arc::clone(&received);
        handlers.register(
            request_type,
            host_handler(move |payload: HostRequestPayload| {
                received.lock().unwrap().push(payload.data);
                let reply = reply.clone();
                async move { Ok(reply) }
            }),
        );
    }
    let kernel = SchemeKernelProvisioner::new_on(engine, handlers, "/")
        .ensure(None, None)
        .await
        .unwrap();
    let dag = r#"(hash 'nodes (list (hash 'id "b" 'subagent "w" 'depends_on (list "a")) (hash 'id "a" 'subagent "w")))"#;
    let returned = printed(
        kernel.as_ref(),
        &[
            r#"(display (equal? (mcp-login "files") (mcp-reload "files" #:login #t)))"#,
            &format!(
                r#"(display (equal? (factory-check {dag} #:as "canonical") (factory-run {dag} #:check "canonical")))"#
            ),
            r#"(display (equal? (event-remove "tick") (event-define "tick" #:remove #t)))"#,
            &format!(
                r#"(display (and (equal? (mcp-login "files") (mcp-reload "files" #:login #t)) (equal? (factory-check {dag}) (factory-run {dag} #:check "errors")) (equal? (event-remove "tick" #:kind "source") (event-define "tick" #:remove #t))))"#
            ),
        ],
    )
    .await;
    let received = received.lock().unwrap().clone();
    let told = |old: &str, new: &str| Ok(format!("{}#true", notice(old, new)));
    assert_eq!(
        (returned, received),
        (
            vec![
                told("mcp-login", "(mcp-reload server #:login #t)"),
                told(
                    "factory-check",
                    r#"(factory-run spec #:check "errors"|"canonical"|"compiled"|"order")"#
                ),
                told("event-remove", "(event-define name #:kind #:remove #t)"),
                Ok("#true".to_string()),
            ],
            [
                json!({"type": "mcp.begin_login", "server": "files"}),
                json!({"type": "mcp.begin_login", "server": "files"}),
                json!({"type": "event.remove_source", "name": "tick"}),
                json!({"type": "event.remove_source", "name": "tick"}),
                json!({"type": "mcp.begin_login", "server": "files"}),
                json!({"type": "mcp.begin_login", "server": "files"}),
                json!({"type": "event.remove_source", "name": "tick"}),
                json!({"type": "event.remove_source", "name": "tick"}),
            ]
            .to_vec(),
        )
    );
}
}

on_each_engine! {
/// `wait-until` waits as `job-wait #:until` does, its `#:timeout` seconds
/// read as `#:timeout-ms`, and `rlm-reload` sends what `(session-info
/// "reload")` sends and returns its report; each prints its notice the first
/// time.
async fn a_condition_wait_or_reload_alias_does_what_its_replacement_does(engine) {
    let received = Arc::new(Mutex::new(Vec::new()));
    let mut handlers = HostRequestHandlers::new();
    let recorder = Arc::clone(&received);
    handlers.register(
        "rlm.reload",
        host_handler(move |payload: HostRequestPayload| {
            recorder.lock().unwrap().push(payload.data);
            async { Ok(json!({"skillsAdded": ["lint"], "skills": 4})) }
        }),
    );
    let kernel = SchemeKernelProvisioner::new_on(engine, handlers, "/")
        .ensure(None, None)
        .await
        .unwrap();
    let waited =
        "waiting up to 0.3 s for the flag\nthe flag: timed out after 0.3 s\n(timed_out #false)";
    let returned = printed(
        kernel.as_ref(),
        &[
            r#"(let ([w (wait-until (lambda () #f) #:timeout 0.3 #:every 0.1 #:label "the flag")]) (display (list (hash-ref w 'status) (hash-ref w 'value))))"#,
            r#"(let ([w (job-wait #:until (lambda () #f) #:timeout-ms 300 #:every 0.1 #:label "the flag")]) (display (list (hash-ref w 'status) (hash-ref w 'value))))"#,
            r#"(display (equal? (rlm-reload) (session-info "reload")))"#,
        ],
    )
    .await;
    assert_eq!(
        (returned, received.lock().unwrap().clone()),
        (
            vec![
                Ok(format!(
                    "{}{waited}",
                    notice(
                        "wait-until",
                        "(job-wait #:until check #:timeout-ms #:every #:label)"
                    )
                )),
                Ok(waited.to_string()),
                Ok(format!(
                    "{}#true",
                    notice("rlm-reload", r#"(session-info "reload")"#)
                )),
            ],
            vec![json!({"type": "rlm.reload"}); 2],
        )
    );
}
}

on_each_engine! {
/// `bash` and the `fs-*` tools still take their options as one hash: the
/// first such call of each function in a kernel prints the deprecation
/// notice naming its keyword form, later calls and keyword calls print
/// nothing, and a call that passes both a hash and keywords is refused.
async fn an_options_hash_tells_its_notice_once_per_function_and_cannot_join_keywords(engine) {
    let dir = tempfile::tempdir().unwrap();
    let kernel = SchemeKernelProvisioner::new_on(engine, HostRequestHandlers::new(), dir.path())
        .ensure(None, None)
        .await
        .unwrap();
    let returned = printed(
        kernel.as_ref(),
        &[
            r#"(begin (fs-find (hash 'glob "*.none" 'hidden #t)) (display ""))"#,
            r#"(begin (fs-find (hash 'glob "*.none")) (display ""))"#,
            r#"(begin (fs-find #:glob "*.none") (display ""))"#,
            r#"(begin (bash "true" (hash 'timeout-ms 5000)) (display ""))"#,
            r#"(begin (bash "true" #:timeout-ms 5000) (display ""))"#,
            r#"(fs-read "a.txt" (hash 'start 1) #:end 2)"#,
            r#"(fs-read "a.txt" "1")"#,
        ],
    )
    .await;
    assert_eq!(
        returned,
        vec![
            Ok(notice(
                "fs-find's options hash",
                "(fs-find #:glob value #:hidden value)"
            )),
            Ok(String::new()),
            Ok(String::new()),
            Ok(notice(
                "bash's options hash",
                "(bash command #:timeout-ms value)"
            )),
            Ok(String::new()),
            Err(
                "Error: Generic: fs-read: options are given both as a hash and as keywords: \
                 pass them all as keywords, (fs-read path #:end value #:start value)"
                    .to_string()
            ),
            Err(
                "Error: Generic: fs-read: its options are keywords, not a positional \
                 argument: (fs-read path #:option value)"
                    .to_string()
            ),
        ]
    );
}
}
