//! The MCP client through a real session kernel, against a real stdio
//! server process (`stdio_fixture.sh`) and a local HTTP endpoint.

use std::sync::{Arc, Mutex};
use std::time::Duration;

use serde_json::{json, Value};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

use crate::kernel::scheme::SchemeKernelProvisioner;
use crate::kernel::shared::{host_handler, HostRequestHandlers, HostRequestPayload};
#[cfg(unix)]
use crate::tools::kernel_cell::ExecuteStatus;
use crate::tools::kernel_cell::{KernelExecuteOptions, KernelExecutor, KernelProvisioner};
#[cfg(unix)]
use crate::tools::tool_definition::AbortSignal;

const NO_OPTIONS: KernelExecuteOptions<'static> = KernelExecuteOptions {
    signal: None,
    timeout_ms: None,
    on_stream: None,
    on_late_sent_agent_message: None,
    tool_call_id: None,
};

/// The stdio fixture written into a temporary directory, and the log it
/// appends one line to per message it handles.
#[cfg(unix)]
struct StdioFixture {
    dir: tempfile::TempDir,
}

#[cfg(unix)]
impl StdioFixture {
    fn new() -> Self {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(
            dir.path().join("server.sh"),
            include_str!("stdio_fixture.sh"),
        )
        .unwrap();
        StdioFixture { dir }
    }

    fn log_path(&self, server: &str) -> std::path::PathBuf {
        self.dir.path().join(format!("{server}.log"))
    }

    /// The `mcp.config` entry that runs the fixture as `server`, with
    /// `extra` fields and fixture arguments.
    fn config(&self, server: &str, extra: &Value, mode: &[&str]) -> Value {
        let mut args = vec![
            self.dir.path().join("server.sh").display().to_string(),
            self.log_path(server).display().to_string(),
        ];
        args.extend(mode.iter().map(ToString::to_string));
        let mut config = json!({"type": "stdio", "command": "sh", "args": args});
        config
            .as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        config
    }

    /// What the fixture running as `server` has handled so far.
    fn log(&self, server: &str) -> Vec<String> {
        std::fs::read_to_string(self.log_path(server))
            .unwrap_or_default()
            .lines()
            .map(str::to_string)
            .collect()
    }
}

/// Handlers whose `mcp.config` answers each server of `servers` (an object
/// by name) with its entry, and any other name as undeclared.
fn configured(servers: Value) -> HostRequestHandlers {
    let mut handlers = HostRequestHandlers::new();
    handlers.register(
        "mcp.config",
        host_handler(move |payload: HostRequestPayload| {
            let server = payload.data["server"].as_str().unwrap_or_default();
            let config = servers.get(server).cloned().unwrap_or_else(|| json!({}));
            async move { Ok(config) }
        }),
    );
    handlers
}

/// The value of each expression as JSON, or the error it raised.
async fn values(kernel: &dyn KernelExecutor, expressions: &[&str]) -> Vec<Result<Value, String>> {
    let mut values = Vec::new();
    for expression in expressions {
        let cell = format!("(display (value->jsexpr-string {expression}))");
        let result = kernel.execute(&cell, NO_OPTIONS).await.unwrap();
        values.push(match result.error {
            // A mount notice is the cell's own line after the value.
            None => Ok(serde_json::from_str(
                result.stdout.split("\n[mcp] ").next().unwrap_or_default(),
            )
            .unwrap()),
            Some(error) => Err(error.evalue),
        });
    }
    values
}

/// The process `pid` names is gone within the wait.
#[cfg(any(target_os = "linux", target_os = "macos"))]
async fn exited(pid: &Value) -> bool {
    let pid = pid.as_str().unwrap().parse().unwrap();
    tokio::time::timeout(
        Duration::from_secs(10),
        crate::platform::process::wait_for_exit(pid),
    )
    .await
    .is_ok_and(|waited| waited.is_ok())
}

#[cfg(unix)]
#[tokio::test(flavor = "multi_thread")]
async fn a_stdio_server_is_opened_once_and_its_tools_resources_and_prompts_answer() {
    let fixture = StdioFixture::new();
    let handlers = configured(json!({
        "files": fixture.config("files", &json!({"disabledTools": ["secret"]}), &[]),
    }));
    let kernel = SchemeKernelProvisioner::new(handlers, "/")
        .ensure(None, None)
        .await
        .unwrap();
    let returned = values(
        kernel.as_ref(),
        &[
            r#"(mcp-list "files")"#,
            r#"(mcp-list "files" tool: "pid")"#,
            r#"(mcp-call "files" "echo" (hash 'message "hello"))"#,
            r#"(mcp-call "files" "shape")"#,
            r#"(mcp-call "files" "ask")"#,
            r#"(equal? (mcp-call "files" "pid") (mcp-call "files" "pid"))"#,
            r#"(mcp-list "files" kind: "resources")"#,
            r#"(mcp-list "files" kind: "templates")"#,
            r#"(mcp-list "files" kind: "resources" uri: "memo://one")"#,
            r#"(mcp-list "files" kind: "prompts")"#,
            r#"(mcp-list "files" kind: "prompts" name: "greet" arguments: (hash 'who "Ada"))"#,
        ],
    )
    .await;
    let echo = json!({
        "name": "echo",
        "description": "Echo a message",
        "inputSchema": {
            "type": "object",
            "properties": {"message": {"type": "string"}},
            "required": ["message"],
        },
    });
    // An empty schema object reads as '(), which JSON writes back as [].
    let pid = json!({"name": "pid", "description": "The server process id", "inputSchema": []});
    let bare = |name: &str| json!({"name": name, "description": "", "inputSchema": []});
    assert_eq!(
        (returned, fixture.log("files")),
        (
            vec![
                Ok(json!([
                    echo,
                    pid,
                    bare("fail"),
                    bare("hang"),
                    bare("shape"),
                    bare("ask")
                ])),
                Ok(pid),
                Ok(json!("hello")),
                Ok(json!({"rows": 2, "tags": ["a", "b"]})),
                Ok(json!("answered")),
                Ok(json!(true)),
                Ok(json!([{"uri": "memo://one", "name": "one"}])),
                Ok(json!([{"uriTemplate": "memo://{name}", "name": "memo"}])),
                Ok(json!({"contents": [{"uri": "memo://one", "text": "the first memo"}]})),
                Ok(json!([{"name": "greet", "arguments": [{"name": "who", "required": true}]}])),
                Ok(json!({"messages": [
                    {"role": "user", "content": {"type": "text", "text": "Greet Ada"}},
                ]})),
            ],
            [
                "initialize",
                "initialized",
                "tools/list",
                "tools/list",
                "call echo",
                "call shape",
                "call ask",
                "call pid",
                "call pid",
                "resources/list",
                "resources/templates/list",
                "resources/read",
                "prompts/list",
                "prompts/get",
            ]
            .map(str::to_string)
            .to_vec()
        )
    );
}

#[cfg(unix)]
/// Each deprecated `mcp-*` name answers what its `mcp-list` kind answers and
/// tells its notice once; `mcp-list` refuses an option its kind does not take
/// before any server or host hears of it.
#[tokio::test(flavor = "multi_thread")]
async fn the_old_names_answer_as_mcp_list_and_a_kind_refuses_an_option_it_does_not_take() {
    let fixture = StdioFixture::new();
    let mut handlers = configured(json!({ "files": fixture.config("files", &json!({}), &[]) }));
    for (request_type, reply) in [
        (
            "mcp.list_connections",
            json!({"connections": [{"connectionId": "files", "status": "connected"}]}),
        ),
        (
            "mcp.list_plugins",
            json!({"plugins": [{"id": "notion"}], "nextCursor": null}),
        ),
    ] {
        handlers.register(
            request_type,
            host_handler(move |_payload: HostRequestPayload| {
                let reply = reply.clone();
                async move { Ok(reply) }
            }),
        );
    }
    let kernel = SchemeKernelProvisioner::new(handlers, "/")
        .ensure(None, None)
        .await
        .unwrap();
    let mut returned = Vec::new();
    for cell in [
        r#"(equal? (mcp-tools "files" tool: "pid") (mcp-list "files" tool: "pid"))"#,
        r#"(equal? (mcp-tools "files") (mcp-list "files"))"#,
        r#"(equal? (mcp-resources "files" templates: #t) (mcp-list "files" kind: "templates"))"#,
        r#"(equal? (mcp-prompts "files") (mcp-list "files" kind: "prompts"))"#,
        r#"(equal? (mcp-status) (mcp-list kind: "connections"))"#,
        r#"(equal? (mcp-plugins limit: 3) (mcp-list kind: "catalog" limit: 3))"#,
        r#"(mcp-list "files" kind: "resources" tool: "pid")"#,
        r#"(mcp-list "files" kind: "templates" uri: "memo://one")"#,
        r#"(mcp-list "files" kind: "catalog")"#,
        r#"(mcp-list kind: "prompts")"#,
        r#"(mcp-list "files" kind: "servers")"#,
    ] {
        let result = kernel.execute(cell, NO_OPTIONS).await.unwrap();
        returned.push(match result.error {
            None => Ok((result.stdout, result.result)),
            Some(error) => Err(error.evalue),
        });
    }
    let told = |old: &str, new: &str| {
        Ok((
            format!("{old} is deprecated and goes away in the next release: use {new}\n"),
            Some("#t".to_string()),
        ))
    };
    let refused = |reason: &str| Err(format!("Exception in mcp-list: {reason}"));
    assert_eq!(
        returned,
        vec![
            Ok((
                format!(
                    "mcp-tools is deprecated and goes away in the next release: use {}\n{MOUNTED}",
                    r#"(mcp-list [server] kind: "tools")"#
                ),
                Some("#t".to_string())
            )),
            Ok((String::new(), Some("#t".to_string()))),
            told(
                "mcp-resources",
                r#"(mcp-list server kind: "resources") or kind: "templates""#
            ),
            told("mcp-prompts", r#"(mcp-list server kind: "prompts")"#),
            told("mcp-status", r#"(mcp-list [servers] kind: "connections")"#),
            told("mcp-plugins", r#"(mcp-list kind: "catalog")"#),
            refused(
                r#"tool: does not apply to kind: "resources", which takes uri: subscribe: remove:"#
            ),
            refused(r#"uri: does not apply to kind: "templates", which takes no options"#),
            refused(r#"kind: "catalog" takes no server"#),
            refused(r#"kind: "prompts" needs a server"#),
            refused(
                r#"kind: is "tools", "resources", "templates", "prompts", "connections" or "catalog""#
            ),
        ]
    );
}

#[cfg(unix)]
#[tokio::test(flavor = "multi_thread")]
async fn a_tool_error_a_server_error_and_a_refused_call_raise() {
    let fixture = StdioFixture::new();
    let handlers = configured(json!({
        "files": fixture.config("files", &json!({"disabledTools": ["secret"]}), &[]),
        "off": fixture.config("off", &json!({"enabled": false}), &[]),
    }));
    let kernel = SchemeKernelProvisioner::new(handlers, "/")
        .ensure(None, None)
        .await
        .unwrap();
    let returned = values(
        kernel.as_ref(),
        &[
            r#"(mcp-call "files" "fail")"#,
            r#"(mcp-list "files" kind: "resources" uri: "memo://missing")"#,
            r#"(mcp-call "files" "secret")"#,
            r#"(mcp-call "files" "absent")"#,
            r#"(mcp-call "files" "echo" 5)"#,
            r#"(mcp-list "ghost")"#,
            r#"(mcp-list "off")"#,
        ],
    )
    .await;
    assert_eq!(
        returned,
        [
            "mcp-call: the tool refused",
            "mcp-list: the MCP server answered with error -32002: Resource not found",
            "mcp-call: MCP tool 'secret' is disabled for server 'files'",
            "mcp-call: MCP server 'files' has no tool 'absent'",
            "mcp-call: arguments must be an alist or a hash",
            "mcp-list: MCP server 'ghost' is not declared in the user's settings",
            "mcp-list: MCP server 'off' is disabled",
        ]
        .map(|reason| Err(format!("Exception in {reason}")))
        .to_vec()
    );
}

#[cfg(unix)]
/// `echo` lists its properties and nothing else, so an argument outside them
/// is refused before the server hears of the call; `pid` publishes no
/// schema, so its arguments are the server's to judge.
#[tokio::test(flavor = "multi_thread")]
async fn an_argument_a_tools_schema_does_not_declare_is_refused_before_the_call_is_sent() {
    let fixture = StdioFixture::new();
    let handlers = configured(json!({"files": fixture.config("files", &json!({}), &[])}));
    let kernel = SchemeKernelProvisioner::new(handlers, "/")
        .ensure(None, None)
        .await
        .unwrap();
    let returned = values(
        kernel.as_ref(),
        &[
            r#"(mcp-call "files" "echo" (hash 'mesage "hi"))"#,
            r#"(string? (mcp-call "files" "pid" (hash 'verbose #t)))"#,
        ],
    )
    .await;
    let calls: Vec<String> = fixture
        .log("files")
        .into_iter()
        .filter(|line| line.starts_with("call "))
        .collect();
    assert_eq!(
        (returned, calls),
        (
            vec![
                Err(
                    "Exception in mcp-call: unknown argument \"mesage\". Did you mean \"message\"? echo accepts \"message\""
                        .to_string()
                ),
                Ok(json!(true)),
            ],
            vec!["call pid".to_string()],
        )
    );
}

#[cfg(unix)]
/// A server's namespace: defined once a connection lists its tools, it calls
/// them as `mcp-call` does and refuses an option the schema does not declare
/// before anything is sent; the catalog keeps it for the next kernel, which
/// calls it before opening the server; and a server the host no longer
/// declares has its functions retired on `mcp-reload`.
#[tokio::test(flavor = "multi_thread")]
async fn a_servers_tools_are_functions_kept_across_kernels_and_retired_when_it_goes() {
    let fixture = StdioFixture::new();
    let agent_dir = tempfile::tempdir().unwrap();
    let config = fixture.config("files", &json!({}), &[]);
    let kernel = SchemeKernelProvisioner::new(configured(json!({"files": config})), "/")
        .with_agent_dir(agent_dir.path())
        .ensure(None, None)
        .await
        .unwrap();
    let first = values(
        kernel.as_ref(),
        &[
            r#"(length (mcp-list "files"))"#,
            r#"(files/echo message: "hi")"#,
            r#"(equal? (files/echo message: "x") (mcp-call "files" "echo" (hash 'message "x")))"#,
            r#"(files/echo (hash 'message "from the hash"))"#,
            r#"(files/echo mesage: "x")"#,
        ],
    )
    .await;
    let calls: Vec<String> = fixture
        .log("files")
        .into_iter()
        .filter(|line| line.starts_with("call "))
        .collect();
    // The catalog is written off the call's path: the next kernel starts once it holds the
    // server.
    tokio::time::timeout(Duration::from_secs(10), async {
        while !crate::kernel::scheme::mcp::catalog::read(agent_dir.path()).contains_key("files") {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("the catalog keeps the server");
    let kept = SchemeKernelProvisioner::new(configured(json!({"files": config})), "/")
        .with_agent_dir(agent_dir.path())
        .ensure(None, None)
        .await
        .unwrap();
    let second = values(kept.as_ref(), &[r#"(files/echo message: "again")"#]).await;
    let gone = SchemeKernelProvisioner::new(configured(json!({})), "/")
        .with_agent_dir(agent_dir.path())
        .ensure(None, None)
        .await
        .unwrap();
    let retired = values(
        gone.as_ref(),
        &[
            "(procedure? files/echo)",
            "(mcp-reload)",
            r#"(files/echo message: "x")"#,
        ],
    )
    .await;
    assert_eq!(
        (first, calls, second, retired),
        (
            vec![
                Ok(json!(7)),
                Ok(json!("hi")),
                Ok(json!(true)),
                Ok(json!("from the hash")),
                Err(
                    "Exception in files/echo: unknown option mesage:. Did you mean message:? files/echo accepts message:"
                        .to_string()
                ),
            ],
            ["call echo", "call echo", "call echo", "call echo"]
                .map(str::to_string)
                .to_vec(),
            vec![Ok(json!("again"))],
            vec![
                Ok(json!(true)),
                Ok(Value::Null),
                Err(
                    "Exception in files/echo: MCP server 'files' is no longer configured; see (mcp-list kind: \"connections\")"
                        .to_string()
                ),
            ],
        )
    );
}

/// What the cell that opens the fixture's `files` server prints at its end.
#[cfg(unix)]
const MOUNTED: &str = "[mcp] files is mounted: call its tools as functions from the next cell: (files/echo message:), (files/pid), (files/fail), (files/hang), (files/shape), (files/ask), (files/secret)\n";

#[cfg(unix)]
/// The cell that opens a server ends by naming the functions its tools became, once: a later
/// cell, and a kernel that starts with the server in the catalog, print nothing.
#[tokio::test(flavor = "multi_thread")]
async fn the_cell_that_mounts_a_server_names_its_functions_once() {
    let fixture = StdioFixture::new();
    let agent_dir = tempfile::tempdir().unwrap();
    let config = fixture.config("files", &json!({}), &[]);
    let mut printed = Vec::new();
    for _ in 0..2 {
        let kernel = SchemeKernelProvisioner::new(configured(json!({"files": config})), "/")
            .with_agent_dir(agent_dir.path())
            .ensure(None, None)
            .await
            .unwrap();
        for cell in [
            r#"(mcp-call "files" "echo" (hash 'message "a"))"#,
            r#"(files/echo message: "b")"#,
        ] {
            printed.push(kernel.execute(cell, NO_OPTIONS).await.unwrap().stdout);
        }
        tokio::time::timeout(Duration::from_secs(10), async {
            while !crate::kernel::scheme::mcp::catalog::read(agent_dir.path()).contains_key("files")
            {
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        })
        .await
        .expect("the catalog keeps the server");
    }
    assert_eq!(
        printed,
        vec![
            MOUNTED.to_string(),
            String::new(),
            String::new(),
            String::new()
        ]
    );
}

#[cfg(unix)]
/// A tool's plain-text answer rides the cell's card for the client to render as Markdown, beside
/// the value the cell returns: a text that is JSON and a structured result do not.
#[tokio::test(flavor = "multi_thread")]
async fn a_plain_text_answer_rides_the_cells_card_and_json_does_not() {
    let fixture = StdioFixture::new();
    let handlers = configured(json!({"files": fixture.config("files", &json!({}), &[])}));
    let kernel = SchemeKernelProvisioner::new(handlers, "/")
        .ensure(None, None)
        .await
        .unwrap();
    let result = kernel
        .execute(
            r##"(mcp-call "files" "echo" (hash 'message "# Notes"))
               (mcp-call "files" "echo" (hash 'message "[1,2]"))
               (mcp-call "files" "shape")
               (mcp-call "files" "echo" (hash 'message "- done"))"##,
            NO_OPTIONS,
        )
        .await
        .unwrap();
    assert_eq!(
        (result.mcp_texts, result.result),
        (
            vec![
                json!({"server": "files", "tool": "echo", "text": "# Notes"}),
                json!({"server": "files", "tool": "echo", "text": "- done"}),
            ],
            Some("\"- done\"".to_string()),
        )
    );
}

#[cfg(unix)]
/// A subscribed resource's updates reach the next cell as one `[mcp]` line however often the
/// server repeats them, beside a changed resource list; an update of a resource never subscribed
/// to, and one after the subscription ended, print nothing.
#[tokio::test(flavor = "multi_thread")]
async fn a_subscribed_resources_update_is_told_once_by_the_next_cell() {
    let fixture = StdioFixture::new();
    let handlers = configured(json!({"files": fixture.config("files", &json!({}), &[])}));
    let kernel = SchemeKernelProvisioner::new(handlers, "/")
        .ensure(None, None)
        .await
        .unwrap();
    let mut printed = Vec::new();
    for cell in [
        r#"(cdr (assq 'text (car (cdr (assq 'contents (mcp-list "files" kind: "resources" uri: "memo://one" subscribe: #t))))))"#,
        r#"(files/echo message: "touch")"#,
        "(+ 1 1)",
        r#"(mcp-list "files" kind: "resources" uri: "memo://one" subscribe: #t remove: #t)"#,
        r#"(files/echo message: "touch")"#,
    ] {
        let result = kernel.execute(cell, NO_OPTIONS).await.unwrap();
        printed.push((
            result.stdout,
            result.result,
            result.error.map(|error| error.evalue),
        ));
    }
    let listed = "[mcp] files: its resource list changed; (mcp-list \"files\" kind: \"resources\") lists it\n";
    let touched = Some("\"touch\"".to_string());
    assert_eq!(
        (printed, fixture.log("files")),
        (
            vec![
                (
                    MOUNTED.to_string(),
                    Some("\"the first memo\"".to_string()),
                    None,
                ),
                (
                    format!(
                        "[mcp] files: resource memo://one changed; read it again with (mcp-list \"files\" kind: \"resources\" uri: \"memo://one\")\n{listed}"
                    ),
                    touched.clone(),
                    None,
                ),
                (String::new(), Some("2".to_string()), None),
                (String::new(), Some("null".to_string()), None),
                (listed.to_string(), touched, None),
            ],
            [
                "initialize",
                "initialized",
                "tools/list",
                "tools/list",
                "resources/subscribe",
                "resources/read",
                "call echo",
                "resources/unsubscribe",
                "call echo",
            ]
            .map(str::to_string)
            .to_vec(),
        )
    );
}

#[cfg(unix)]
/// A server that says its tools changed is listed again once, and its namespace follows: the
/// change is told once and the new tool's function is defined.
#[tokio::test(flavor = "multi_thread")]
async fn a_changed_tool_list_is_listed_again_and_its_namespace_follows() {
    let fixture = StdioFixture::new();
    let handlers = configured(json!({"files": fixture.config("files", &json!({}), &[])}));
    let kernel = SchemeKernelProvisioner::new(handlers, "/")
        .ensure(None, None)
        .await
        .unwrap();
    let mut printed = String::new();
    let mut returned = Vec::new();
    // The server is mounted first. The listing the change starts may end before or after the
    // cell that heard it ends; the next cell waits for it either way, since it calls the same
    // server.
    for cell in [
        r#"(string? (mcp-call "files" "pid"))"#,
        r#"(files/echo message: "relist")"#,
        r#"(length (mcp-list "files"))"#,
        "(procedure? files/added)",
    ] {
        let result = kernel.execute(cell, NO_OPTIONS).await.unwrap();
        printed.push_str(&result.stdout);
        returned.push(result.result);
    }
    let listings = fixture
        .log("files")
        .iter()
        .filter(|line| *line == "tools/list")
        .count();
    assert_eq!(
        (printed, returned, listings),
        (
            format!(
                "{MOUNTED}[mcp] files changed its tools; from the next cell its functions are: (files/echo message:), (files/pid), (files/fail), (files/hang), (files/shape), (files/ask), (files/secret), (files/added)\n"
            ),
            vec![
                Some("#t".to_string()),
                Some("\"relist\"".to_string()),
                Some("8".to_string()),
                Some("#t".to_string()),
            ],
            4,
        )
    );
}

#[cfg(unix)]
/// A server's `resultTransforms` reshape what `mcp-call` returns, `raw: #t` returns the result as
/// the server sent it, and a transform that fails is the call's error.
#[tokio::test(flavor = "multi_thread")]
async fn a_servers_result_transforms_apply_unless_the_call_asks_for_the_raw_result() {
    let fixture = StdioFixture::new();
    let handlers = configured(json!({
        "files": fixture.config(
            "files",
            &json!({"resultTransforms": ["parse-json", {"pick": "/1"}]}),
            &[],
        ),
    }));
    let kernel = SchemeKernelProvisioner::new(handlers, "/")
        .ensure(None, None)
        .await
        .unwrap();
    let returned = values(
        kernel.as_ref(),
        &[
            r#"(mcp-call "files" "echo" (hash 'message "[1,2]"))"#,
            r#"(mcp-call "files" "echo" (hash 'message "[1,2]") raw: #t)"#,
            r#"(mcp-call "files" "shape")"#,
        ],
    )
    .await;
    assert_eq!(
        returned,
        [
            Ok(json!(2)),
            Ok(json!("[1,2]")),
            Err(r#"Exception in mcp-call: MCP server 'files' tool 'shape': result transform {"pick": "/1"} found no value at "/1""#.to_string()),
        ]
    );
}

/// A server's entry is replaced when it opens under another configuration.
#[test]
fn a_changed_configuration_replaces_the_kept_tools() {
    let agent_dir = tempfile::tempdir().unwrap();
    let entry = |config: Value, tool: &str| super::catalog::Entry {
        fingerprint: super::catalog::fingerprint(config.as_object().unwrap()),
        tools: vec![json!({"name": tool})],
    };
    let before = entry(json!({"command": "a"}), "old");
    let after = entry(json!({"command": "b"}), "new");
    let recorded = [
        super::catalog::record(agent_dir.path(), "files", before.clone()),
        super::catalog::record(agent_dir.path(), "files", before),
        super::catalog::record(agent_dir.path(), "files", after.clone()),
    ];
    assert_eq!(
        (
            recorded,
            super::catalog::read(agent_dir.path()).remove("files")
        ),
        ([true, false, true], Some(after))
    );
}

#[cfg(unix)]
#[tokio::test(flavor = "multi_thread")]
async fn a_call_the_server_never_answers_times_out_and_the_server_stays_usable() {
    let fixture = StdioFixture::new();
    let handlers = configured(json!({
        "slow": fixture.config("slow", &json!({"callTimeoutMs": 1500}), &[]),
    }));
    let kernel = SchemeKernelProvisioner::new(handlers, "/")
        .ensure(None, None)
        .await
        .unwrap();
    let returned = values(
        kernel.as_ref(),
        &[
            r#"(mcp-call "slow" "hang")"#,
            r#"(mcp-call "slow" "echo" (hash 'message "still here"))"#,
        ],
    )
    .await;
    // The echo is answered after the cancellation the timeout sent: the
    // server reads its messages in order.
    assert_eq!(
        (returned, fixture.log("slow")),
        (
            vec![
                Err(
                    "Exception in mcp-call: MCP server 'slow' did not answer tools/call \
                     within 1500 ms"
                        .to_string()
                ),
                Ok(json!("still here")),
            ],
            [
                "initialize",
                "initialized",
                "tools/list",
                "tools/list",
                "call hang",
                "cancelled 4",
                "call echo",
            ]
            .map(str::to_string)
            .to_vec()
        )
    );
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
#[tokio::test(flavor = "multi_thread")]
async fn a_cell_stopped_mid_call_returns_at_once_and_kill_reaps_the_server() {
    let fixture = StdioFixture::new();
    let handlers = configured(json!({ "files": fixture.config("files", &json!({}), &[]) }));
    let provisioner = SchemeKernelProvisioner::new(handlers, "/");
    let kernel = provisioner.ensure(None, None).await.unwrap();
    let pid = r#"(mcp-call "files" "pid")"#;
    let before = values(kernel.as_ref(), &[pid]).await;
    let signal = AbortSignal::new();
    let stopped = kernel.execute(
        r#"(mcp-call "files" "hang")"#,
        KernelExecuteOptions {
            signal: Some(signal.clone()),
            ..NO_OPTIONS
        },
    );
    let stop = async {
        // The call is in flight once the server has logged it.
        while fixture.log("files").last().map(String::as_str) != Some("call hang") {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        signal.cancel();
    };
    // Far inside the call's own 60 s timeout.
    let (stopped, ()) = tokio::time::timeout(Duration::from_secs(20), async {
        tokio::join!(stopped, stop)
    })
    .await
    .unwrap();
    let after = values(kernel.as_ref(), &[pid]).await;
    provisioner.kill().await;
    let reaped = exited(before[0].as_ref().unwrap()).await;
    assert_eq!(
        (stopped.unwrap().status, &after, reaped),
        (ExecuteStatus::Aborted, &before, true)
    );
}

#[cfg(unix)]
#[tokio::test(flavor = "multi_thread")]
async fn a_server_that_dies_while_starting_reports_its_redacted_stderr() {
    let fixture = StdioFixture::new();
    let handlers = configured(json!({
        "broken": fixture.config("broken", &json!({}), &["crash"]),
    }));
    let kernel = SchemeKernelProvisioner::new(handlers, "/")
        .ensure(None, None)
        .await
        .unwrap();
    assert_eq!(
        values(kernel.as_ref(), &[r#"(mcp-list "broken")"#]).await,
        vec![Err(
            "Exception in mcp-list: MCP stdio server 'broken' failed during startup \
             (MCP server 'broken' closed its connection). Stderr tail:\n\
             warming up\n\
             fixture: cannot open [REDACTED]"
                .to_string()
        )]
    );
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
#[tokio::test(flavor = "multi_thread")]
async fn a_server_that_never_finishes_starting_is_killed_at_its_startup_timeout() {
    let fixture = StdioFixture::new();
    let handlers = configured(json!({
        "quiet": fixture.config("quiet", &json!({"startupTimeoutMs": 3000}), &["mute"]),
    }));
    let kernel = SchemeKernelProvisioner::new(handlers, "/")
        .ensure(None, None)
        .await
        .unwrap();
    let returned = values(kernel.as_ref(), &[r#"(mcp-list "quiet")"#]).await;
    // The mute fixture logs its process id as it starts.
    let killed = exited(&json!(fixture.log("quiet").concat())).await;
    assert_eq!(
        (returned, killed),
        (
            vec![Err(
                "Exception in mcp-list: MCP stdio server 'quiet' failed during startup \
                 (MCP server 'quiet' did not finish starting within 3000 ms)."
                    .to_string()
            )],
            true
        )
    );
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
#[tokio::test(flavor = "multi_thread")]
async fn a_login_reports_the_hosts_outcome_and_a_reload_reopens_the_server() {
    let fixture = StdioFixture::new();
    let mut handlers = configured(json!({ "files": fixture.config("files", &json!({}), &[]) }));
    handlers.register(
        "mcp.begin_login",
        host_handler(|payload: HostRequestPayload| async move {
            match payload.data["server"].as_str() {
                Some("files") => Ok(json!({"status": "logged_in"})),
                Some("headless") => {
                    Ok(json!({"status": "unavailable", "message": "run /mcp login headless"}))
                }
                Some(_) | None => Err(anyhow::anyhow!("https://login.example/?code=secret failed")),
            }
        }),
    );
    let kernel = SchemeKernelProvisioner::new(handlers, "/")
        .ensure(None, None)
        .await
        .unwrap();
    let pid = r#"(mcp-call "files" "pid")"#;
    let mut returned = values(
        kernel.as_ref(),
        &[
            pid,
            r#"(mcp-reload "files" login: #t)"#,
            pid,
            r#"(begin (mcp-reload) "reloaded")"#,
            pid,
            r#"(mcp-reload "headless" login: #t)"#,
            r#"(mcp-reload "denied" login: #t)"#,
            "(mcp-reload login: #t)",
        ],
    )
    .await;
    let pids = [returned.remove(4), returned.remove(2), returned.remove(0)].map(Result::unwrap);
    let closed = (exited(&pids[2]).await, exited(&pids[1]).await);
    assert_eq!(
        (returned, closed, pids[0] != pids[1] && pids[1] != pids[2]),
        (
            vec![
                Ok(
                    json!({"server": "files", "status": "logged_in", "message": "logged in to files"})
                ),
                Ok(json!("reloaded")),
                Ok(
                    json!({"server": "headless", "status": "unavailable", "message": "run /mcp login headless"})
                ),
                Ok(json!({
                    "server": "denied",
                    "status": "failed",
                    "message": "the login did not complete; ask the user to run /mcp login denied in Prime Agent",
                })),
                Err("Exception in mcp-reload: login: needs the server to log in to".to_string()),
            ],
            (true, true),
            true
        )
    );
}

#[cfg(unix)]
#[tokio::test(flavor = "multi_thread")]
async fn the_inventory_is_the_hosts_without_secrets_and_a_search_reports_its_scope() {
    let fixture = StdioFixture::new();
    let mut handlers = configured(json!({ "files": fixture.config("files", &json!({}), &[]) }));
    let received = Arc::new(Mutex::new(Vec::new()));
    for (request_type, reply) in [
        (
            "mcp.list_connections",
            json!({"connections": [
                {"connectionId": "files", "status": "connected", "accessToken": "s3cret"},
                {"connectionId": "ghost", "status": "connected"},
                {"connectionId": "idle", "status": "not_connected"},
            ]}),
        ),
        (
            "mcp.list_plugins",
            json!({
                "plugins": [{"id": "notion", "auth": {"apiKey": "k", "kind": "oauth"}}],
                "nextCursor": "page-2",
            }),
        ),
        (
            "mcp.search_plugins",
            json!({"plugins": [{"id": "notion", "client_secret": "k"}], "nextCursor": "page-2"}),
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
    let kernel = SchemeKernelProvisioner::new(handlers, "/")
        .ensure(None, None)
        .await
        .unwrap();
    let returned = values(
        kernel.as_ref(),
        &[
            r#"(mcp-list kind: "connections")"#,
            r#"(mcp-list kind: "catalog" connection-status: "not_connected" limit: 5.0 cursor: "page-1")"#,
            r#"(mcp-list kind: "catalog" search: " notion ")"#,
            r#"(mcp-list search: "ECHO")"#,
            r#"(mcp-list "files" search: "a" limit: 2)"#,
            r#"(mcp-list kind: "catalog" limit: 500)"#,
        ],
    )
    .await;
    let echo = json!({"connectionId": "files", "name": "echo", "description": "Echo a message"});
    assert_eq!(
        (returned, received.lock().unwrap().clone()),
        (
            vec![
                Ok(json!([
                    {"connectionId": "files", "status": "connected"},
                    {"connectionId": "ghost", "status": "connected"},
                    {"connectionId": "idle", "status": "not_connected"},
                ])),
                Ok(
                    json!({"plugins": [{"id": "notion", "auth": {"kind": "oauth"}}], "nextCursor": "page-2"})
                ),
                Ok(json!({"plugins": [{"id": "notion"}], "nextCursor": "page-2"})),
                Ok(json!({
                    "truncated": false,
                    "tools": [echo],
                    "searched": ["files"],
                    "unavailable": [
                        {"connectionId": "ghost", "error": "NotDeclared: the connection is not declared"},
                    ],
                })),
                Ok(json!({
                    "truncated": true,
                    "tools": [
                        echo,
                        {"connectionId": "files", "name": "fail", "description": ""},
                    ],
                    "searched": ["files"],
                    "unavailable": [],
                })),
                Err(
                    "Exception in mcp-list: limit must be an integer between 1 and 200".to_string()
                ),
            ],
            vec![
                json!({"type": "mcp.list_connections"}),
                json!({
                    "limit": 5,
                    "connectionStatus": "not_connected",
                    "cursor": "page-1",
                    "type": "mcp.list_plugins",
                }),
                json!({"query": "notion", "limit": 10, "type": "mcp.search_plugins"}),
                json!({"type": "mcp.list_connections"}),
            ]
        )
    );
}

#[cfg(unix)]
/// The background settle and a cell reach one connection: the listing
/// opens the server, and the cell that follows reuses it.
#[tokio::test(flavor = "multi_thread")]
async fn the_background_listing_opens_each_server_once_and_reports_a_failing_one() {
    let fixture = StdioFixture::new();
    let handlers = configured(json!({ "files": fixture.config("files", &json!({}), &[]) }));
    let provisioner = SchemeKernelProvisioner::new(handlers, "/");
    let settled = provisioner
        .mcp_tool_listing(&["files".to_string(), "ghost".to_string()], 20_000)
        .await;
    let kernel = provisioner.ensure(None, None).await.unwrap();
    let from_a_cell = values(
        kernel.as_ref(),
        &[r#"(mcp-list (list "files" "ghost") kind: "connections" timeout-ms: 20000)"#],
    )
    .await;
    let listing = json!([
        {
            "server": "files",
            "tools": [
                {"name": "echo", "description": "Echo a message"},
                {"name": "pid", "description": "The server process id"},
                {"name": "fail", "description": ""},
                {"name": "hang", "description": ""},
                {"name": "shape", "description": ""},
                {"name": "ask", "description": ""},
                {"name": "secret", "description": ""},
            ],
            "error": null,
        },
        {
            "server": "ghost",
            "tools": null,
            "error": "NotDeclared: MCP server 'ghost' is not declared in the user's settings",
        },
    ]);
    assert_eq!(
        (Value::Array(settled), from_a_cell, fixture.log("files")),
        (
            listing.clone(),
            vec![Ok(listing)],
            ["initialize", "initialized", "tools/list", "tools/list"]
                .map(str::to_string)
                .to_vec()
        )
    );
}

/// The `pid` tool's answer through `kernel`.
#[cfg(unix)]
async fn server_pid(kernel: &dyn KernelExecutor) -> Value {
    values(kernel, &[r#"(mcp-call "files" "pid")"#]).await[0]
        .clone()
        .unwrap()
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
/// Two sessions that resolve a stdio server alike share one server process: the second joins
/// it (counted for adoption telemetry), killing the first's kernel leaves it serving the
/// second, and killing the last reaps it.
#[tokio::test(flavor = "multi_thread")]
async fn two_kernels_share_one_stdio_server_until_the_last_lets_it_go() {
    let fixture = StdioFixture::new();
    let config = fixture.config("files", &json!({}), &[]);
    let counted = Arc::new(Mutex::new(Vec::new()));
    let handlers = || {
        let mut handlers = configured(json!({"files": config}));
        let counted = Arc::clone(&counted);
        handlers.register(
            "mcp.called",
            host_handler(move |payload: HostRequestPayload| {
                counted
                    .lock()
                    .unwrap()
                    .push(payload.data["via"].as_str().unwrap_or_default().to_string());
                async { Ok(json!({})) }
            }),
        );
        handlers
    };
    let first = SchemeKernelProvisioner::new(handlers(), "/");
    let second = SchemeKernelProvisioner::new(handlers(), "/");
    let (one, two) = (
        first.ensure(None, None).await.unwrap(),
        second.ensure(None, None).await.unwrap(),
    );
    let pids = [
        server_pid(one.as_ref()).await,
        server_pid(two.as_ref()).await,
    ];
    first.kill().await;
    let after = server_pid(two.as_ref()).await;
    // The join is counted off the call's path.
    let joins = tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            let joins = counted
                .lock()
                .unwrap()
                .iter()
                .filter(|via| *via == "shared-join")
                .count();
            if joins > 0 {
                return joins;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("the join is counted");
    second.kill().await;
    let reaped = exited(&pids[0]).await;
    let started = fixture
        .log("files")
        .iter()
        .filter(|line| *line == "initialize")
        .count();
    assert_eq!(
        (&pids[1], &after, started, joins, reaped),
        (&pids[0], &pids[0], 1, 1, true)
    );
}

#[cfg(unix)]
/// A server resolved to another configuration, or one whose entry says `"shared": false`, gets
/// its own process; a session resolving it as another already does joins that one.
#[tokio::test(flavor = "multi_thread")]
async fn a_server_resolved_otherwise_or_not_shared_gets_its_own_process() {
    let fixture = &StdioFixture::new();
    let kernel = |extra: Value| async move {
        let handlers = configured(json!({"files": fixture.config("files", &extra, &[])}));
        let provisioner = SchemeKernelProvisioner::new(handlers, "/");
        let kernel = provisioner.ensure(None, None).await.unwrap();
        (server_pid(kernel.as_ref()).await, provisioner, kernel)
    };
    let (shared, _first, _one) = kernel(json!({})).await;
    let (unshared, _second, _two) = kernel(json!({"shared": false})).await;
    let (other, _third, _three) = kernel(json!({"callTimeoutMs": 30_000})).await;
    let (joined, _fourth, _four) = kernel(json!({})).await;
    assert_eq!(
        [unshared == shared, other == shared, joined == shared],
        [false, false, true]
    );
}

#[cfg(unix)]
/// A resource update a shared server sends reaches only the session subscribed to that
/// resource, while a changed resource list reaches every session holding the server; the server
/// is asked to subscribe once.
#[tokio::test(flavor = "multi_thread")]
async fn a_shared_servers_resource_update_reaches_only_the_subscribed_session() {
    let fixture = StdioFixture::new();
    let config = fixture.config("files", &json!({}), &[]);
    let open = || async {
        SchemeKernelProvisioner::new(configured(json!({"files": config})), "/")
            .ensure(None, None)
            .await
            .unwrap()
    };
    let (subscribed, toucher) = (open().await, open().await);
    let mut printed = Vec::new();
    for (kernel, cell) in [
        (
            &subscribed,
            r#"(mcp-list "files" kind: "resources" uri: "memo://one" subscribe: #t)"#,
        ),
        (&toucher, r#"(mcp-call "files" "pid")"#),
        (&toucher, r#"(files/echo message: "touch")"#),
        (&subscribed, "(+ 1 1)"),
    ] {
        printed.push(kernel.execute(cell, NO_OPTIONS).await.unwrap().stdout);
    }
    let listed = "[mcp] files: its resource list changed; (mcp-list \"files\" kind: \"resources\") lists it\n";
    let subscriptions = fixture
        .log("files")
        .iter()
        .filter(|line| *line == "resources/subscribe")
        .count();
    assert_eq!(
        (&printed[2..], subscriptions),
        (
            &[
                listed.to_string(),
                format!(
                    "[mcp] files: resource memo://one changed; read it again with (mcp-list \"files\" kind: \"resources\" uri: \"memo://one\")\n{listed}"
                ),
            ][..],
            1,
        )
    );
}

/// What the HTTP fixture saw of one request.
fn seen(verb: &str, method: Option<&str>, session: Option<&str>) -> Value {
    json!({
        "verb": verb,
        "method": method,
        "authorization": "Bearer fresh",
        "key": "k-1",
        "session": session,
    })
}

/// A streamable-HTTP MCP endpoint on a local port: `initialize` assigns a
/// session, `tools/list` answers over an event stream that first pings the
/// client, the `hang` tool never answers. It records every request, and
/// signals each cancellation notice.
async fn http_fixture() -> (String, Arc<Mutex<Vec<Value>>>, Arc<tokio::sync::Notify>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}/mcp", listener.local_addr().unwrap());
    let requests = Arc::new(Mutex::new(Vec::new()));
    let cancelled = Arc::new(tokio::sync::Notify::new());
    let (recorded, noticed) = (Arc::clone(&requests), Arc::clone(&cancelled));
    tokio::spawn(async move {
        while let Ok((mut socket, _)) = listener.accept().await {
            let (recorded, noticed) = (Arc::clone(&recorded), Arc::clone(&noticed));
            tokio::spawn(async move {
                let mut received = Vec::new();
                let mut chunk = [0u8; 4096];
                let (head, body) = loop {
                    let text = String::from_utf8_lossy(&received).to_string();
                    if let Some((head, body)) = text.split_once("\r\n\r\n") {
                        let length = head
                            .lines()
                            .find_map(|line| {
                                line.to_lowercase()
                                    .strip_prefix("content-length: ")?
                                    .parse()
                                    .ok()
                            })
                            .unwrap_or(0);
                        if body.len() >= length {
                            break (head.to_string(), body.to_string());
                        }
                    }
                    match socket.read(&mut chunk).await {
                        Ok(0) | Err(_) => return,
                        Ok(read) => received.extend_from_slice(&chunk[..read]),
                    }
                };
                let header = |name: &str| {
                    head.lines().find_map(|line| {
                        let (key, value) = line.split_once(": ")?;
                        (key.to_lowercase() == name).then(|| value.to_string())
                    })
                };
                let message: Value = serde_json::from_str(&body).unwrap_or(Value::Null);
                let method = message["method"].as_str();
                recorded.lock().unwrap().push(json!({
                    "verb": head.split(' ').next(),
                    "method": method,
                    "authorization": header("authorization"),
                    "key": header("x-api-key"),
                    "session": header("mcp-session-id"),
                }));
                let reply = |result: Value| {
                    json!({"jsonrpc": "2.0", "id": message["id"], "result": result}).to_string()
                };
                let plain = |status: &str, extra: &str, body: String| {
                    format!(
                        "HTTP/1.1 {status}\r\nContent-Type: application/json\r\n{extra}Content-Length: {}\r\nConnection: close\r\n\r\n{body}",
                        body.len()
                    )
                };
                let response = match (method, message["params"]["name"].as_str()) {
                    (Some("initialize"), _) => plain(
                        "200 OK",
                        "Mcp-Session-Id: s-1\r\n",
                        reply(json!({"protocolVersion": "2025-03-26", "capabilities": {"tools": {}}})),
                    ),
                    (Some("tools/list"), _) => format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n\
                         : keep-alive\n\n\
                         event: message\ndata: {}\n\n\
                         event: message\r\ndata: {}\r\n\r\n",
                        json!({"jsonrpc": "2.0", "id": 77, "method": "ping"}),
                        reply(json!({"tools": [{"name": "echo"}, {"name": "hang"}]})),
                    ),
                    (Some("tools/call"), Some("echo")) => plain(
                        "200 OK",
                        "",
                        reply(json!({"content": [
                            {"type": "text", "text": message["params"]["arguments"]["message"]},
                        ]})),
                    ),
                    (Some("tools/call"), _) => std::future::pending().await,
                    (Some("notifications/cancelled"), _) => {
                        noticed.notify_one();
                        plain("202 Accepted", "", String::new())
                    }
                    (Some(_) | None, _) => plain("202 Accepted", "", String::new()),
                };
                socket.write_all(response.as_bytes()).await.unwrap();
                socket.shutdown().await.unwrap();
            });
        }
    });
    (url, requests, cancelled)
}

#[tokio::test(flavor = "multi_thread")]
async fn an_http_server_is_sent_the_refreshed_bearer_its_session_and_a_cancellation() {
    let (url, requests, cancelled) = http_fixture().await;
    let agent_dir = tempfile::tempdir().unwrap();
    let auth = agent_dir.path().join("auth.json");
    let credential = |access: &str, expires: u64| {
        json!({"mcp:web": {"type": "oauth", "access": access, "expires": expires, "endpoint": url}})
            .to_string()
    };
    std::fs::write(&auth, credential("stale", 1)).unwrap();
    let mut handlers = configured(json!({
        "web": {
            "type": "http",
            "url": url,
            "oauth": true,
            "headers": {"X-Api-Key": "k-1", "Authorization": "Bearer configured"},
            // The `hang` call ends at this budget, which every request shares:
            // `initialize` too, which a loaded or emulated runner can take
            // seconds to answer.
            "callTimeoutMs": 10_000,
        },
    }));
    let fresh = credential("fresh", 4_102_444_800_000);
    handlers.register(
        "mcp.refresh",
        host_handler(move |_payload: HostRequestPayload| {
            let written = std::fs::write(&auth, &fresh);
            async move { Ok(json!({ "refreshed": written.is_ok() })) }
        }),
    );
    let provisioner = SchemeKernelProvisioner::new(handlers, "/").with_agent_dir(agent_dir.path());
    let kernel = provisioner.ensure(None, None).await.unwrap();
    let returned = values(
        kernel.as_ref(),
        &[
            r#"(mcp-list "web")"#,
            r#"(mcp-call "web" "echo" (hash 'message "over http"))"#,
            r#"(mcp-call "web" "hang")"#,
        ],
    )
    .await;
    tokio::time::timeout(Duration::from_secs(20), cancelled.notified())
        .await
        .unwrap();
    provisioner.kill().await;
    // An empty schema object reads as '(), which JSON writes back as [].
    let bare = |name: &str| json!({"name": name, "description": "", "inputSchema": []});
    assert_eq!(
        (returned, requests.lock().unwrap().clone()),
        (
            vec![
                Ok(json!([bare("echo"), bare("hang")])),
                Ok(json!("over http")),
                Err(
                    "Exception in mcp-call: MCP server 'web' did not answer tools/call \
                     within 10000 ms"
                        .to_string()
                ),
            ],
            vec![
                seen("POST", Some("initialize"), None),
                seen("POST", Some("notifications/initialized"), Some("s-1")),
                seen("POST", Some("tools/list"), Some("s-1")),
                // The answer to the server's ping.
                seen("POST", None, Some("s-1")),
                seen("POST", Some("tools/call"), Some("s-1")),
                seen("POST", Some("tools/call"), Some("s-1")),
                seen("POST", Some("notifications/cancelled"), Some("s-1")),
                seen("DELETE", None, Some("s-1")),
            ]
        )
    );
}

/// A credential is sent only to the endpoint it was stored for, and a server
/// that needs one and has none is not contacted at all.
#[tokio::test(flavor = "multi_thread")]
async fn a_server_without_a_credential_bound_to_its_endpoint_is_not_contacted() {
    let (url, requests, _cancelled) = http_fixture().await;
    let agent_dir = tempfile::tempdir().unwrap();
    std::fs::write(
        agent_dir.path().join("auth.json"),
        json!({
            "mcp:moved": {"type": "oauth", "access": "t", "expires": 4_102_444_800_000_u64, "endpoint": "https://old.example/mcp"},
            "mcp:pasted": {"type": "mcp_static_token", "bearer": " ", "endpoint": url},
        })
        .to_string(),
    )
    .unwrap();
    let handlers = configured(json!({
        "moved": {"type": "http", "url": url, "oauth": true},
        "pasted": {"type": "http", "url": url, "credentialSource": "static-token"},
    }));
    let kernel = SchemeKernelProvisioner::new(handlers, "/")
        .with_agent_dir(agent_dir.path())
        .ensure(None, None)
        .await
        .unwrap();
    let returned = values(
        kernel.as_ref(),
        &[r#"(mcp-list "moved")"#, r#"(mcp-list "pasted")"#],
    )
    .await;
    let unavailable = |server: &str| {
        Err(format!(
            "Exception in mcp-list: MCP credentials for '{server}' are not available. \
             Ask the user to connect it (/plugins or /mcp login {server}); do not ask them to \
             set environment variables."
        ))
    };
    assert_eq!(
        (returned, requests.lock().unwrap().clone()),
        (
            vec![unavailable("moved"), unavailable("pasted")],
            Vec::new()
        )
    );
}

/// The dialect binds hundreds of builtins; a definition here that reused
/// one would replace it for every cell.
#[test]
fn no_mcp_name_replaces_a_builtin() {
    let builtins = crate::kernel::scheme::chez::open_globals();
    let taken: Vec<&str> = super::API
        .lines()
        .filter_map(|line| line.strip_prefix("(define "))
        .filter_map(|rest| rest.trim_start_matches('(').split([' ', ')']).next())
        .filter(|name| builtins.contains(name))
        .collect();
    assert_eq!(taken, Vec::<&str>::new());
}

/// The kernel's one empty list stands for an empty object and an empty
/// array, and crosses as `[]`: where a tool's schema says object it is sent
/// as `{}`, through properties and items; elsewhere, and where the schema
/// admits an array too, it stays `[]`.
#[test]
fn an_empty_list_is_sent_as_an_object_where_the_schema_says_object() {
    let schema = json!({
        "type": "object",
        "properties": {
            "options": {"type": "object"},
            "tags": {"type": "array"},
            "either": {"type": ["object", "array"]},
            "rows": {"type": "array", "items": {"type": ["object", "null"]}},
        },
    });
    assert_eq!(
        super::connection::with_empty_objects(
            &schema,
            json!({"options": [], "tags": [], "either": [], "rows": [[], {"a": 1}], "free": []}),
        ),
        json!({"options": {}, "tags": [], "either": [], "rows": [{}, {"a": 1}], "free": []})
    );
}
