//! `bash` and its jobs with real processes, through a session's kernel.
#![cfg(target_os = "linux")]

use std::path::Path;
use std::time::{Duration, Instant};

use serde_json::{json, Value};
use tokio::sync::mpsc::{unbounded_channel, UnboundedReceiver};

use super::{summary, SCHEME};
use crate::kernel::cell_window::{CellWindow, CellWindowConfig};
use crate::kernel::error_context::ErrorContext;
use crate::kernel::scheme::{SchemeKernelOptions, SchemeKernelProvisioner};
use crate::kernel::shared::{
    host_handler, HostRequestHandlers, HostRequestPayload, KernelBashCommands, KernelBashWaits,
};
use crate::kernel::spill::{SpillLookup, SpillStore, StoredSpill};
use crate::platform::KernelShell;
use crate::tools::kernel_cell::{
    ExecuteResult, KernelExecuteOptions, KernelExecutor, KernelProvisioner,
};

/// A behaviour both shells share is tested on each of them: a shell
/// process per command, and the built-in shell.
macro_rules! on_each_shell {
    ($(#[$doc:meta])* async fn $name:ident($shell:ident) $body:block) => {
        mod $name {
            use super::*;

            $(#[$doc])*
            async fn checked($shell: KernelShell) $body

            #[tokio::test(flavor = "multi_thread")]
            async fn on_a_shell_process() {
                checked(KernelShell::System).await;
            }

            #[tokio::test(flavor = "multi_thread")]
            async fn on_the_built_in_shell() {
                checked(KernelShell::BuiltIn).await;
            }
        }
    };
    ($(#[$doc:meta])* fn $name:ident($shell:ident) $body:block) => {
        mod $name {
            use super::*;

            $(#[$doc])*
            fn checked($shell: KernelShell) $body

            #[test]
            fn on_a_shell_process() {
                checked(KernelShell::System);
            }

            #[test]
            fn on_the_built_in_shell() {
                checked(KernelShell::BuiltIn);
            }
        }
    };
}

/// How long any one step may take before its test fails instead of hanging.
pub(super) const STEP: Duration = Duration::from_secs(60);

/// Handlers answering each request type with its reply, and every request
/// they receive, as it arrives.
pub(super) fn recording(
    replies: &[(&str, Value)],
) -> (HostRequestHandlers, UnboundedReceiver<(String, Value)>) {
    let (sent, received) = unbounded_channel();
    let mut handlers = HostRequestHandlers::new();
    for (request_type, reply) in replies {
        let (sent, name, reply) = (sent.clone(), (*request_type).to_string(), reply.clone());
        handlers.register(
            *request_type,
            host_handler(move |payload: HostRequestPayload| {
                // A test that has ended no longer listens.
                let _ = sent.send((name.clone(), payload.data));
                let reply = reply.clone();
                async move { Ok(reply) }
            }),
        );
    }
    (handlers, received)
}

/// The next request the handlers received.
pub(super) async fn next(received: &mut UnboundedReceiver<(String, Value)>) -> (String, Value) {
    tokio::time::timeout(STEP, received.recv())
        .await
        .unwrap()
        .unwrap()
}

/// Run one cell. `limit` is the call's own time limit: a cell without a yield
/// window is stopped at it, and a session with one reads it as the window.
async fn run_within(
    kernel: &dyn KernelExecutor,
    code: &str,
    limit: Option<Duration>,
) -> ExecuteResult {
    kernel
        .execute(
            code,
            KernelExecuteOptions {
                signal: None,
                timeout_ms: limit.map(|limit| limit.as_millis() as u64),
                on_stream: None,
                on_late_sent_agent_message: None,
                tool_call_id: None,
            },
        )
        .await
        .unwrap()
}

async fn run(kernel: &dyn KernelExecutor, code: &str) -> ExecuteResult {
    run_within(kernel, code, Some(STEP)).await
}

/// A cell's value as the kernel prints it, or the error it raised.
pub(super) async fn value(kernel: &dyn KernelExecutor, code: &str) -> String {
    let result = run(kernel, code).await;
    result
        .result
        .or(result.error.map(|error| error.evalue))
        .unwrap_or_default()
}

/// The numbers in a cell's printed value, in order.
fn numbers(printed: &str) -> Vec<u32> {
    printed
        .split(|letter: char| !letter.is_ascii_digit())
        .filter_map(|number| number.parse().ok())
        .collect()
}

/// The process `pid` names is gone within the wait.
pub(super) async fn exited(pid: u32) -> bool {
    tokio::time::timeout(STEP, crate::platform::process::wait_for_exit(pid))
        .await
        .is_ok_and(|waited| waited.is_ok())
}

/// A pipe a command and its test meet on: reading it returns once the other
/// side has written and closed it.
pub(super) fn pipe_in(dir: &Path, name: &str) -> std::path::PathBuf {
    let path = dir.join(name);
    nix::unistd::mkfifo(&path, nix::sys::stat::Mode::S_IRWXU).unwrap();
    path
}

pub(super) async fn read(pipe: &Path) -> String {
    tokio::time::timeout(STEP, tokio::fs::read_to_string(pipe))
        .await
        .unwrap()
        .unwrap()
}

async fn write(pipe: &Path, text: &str) {
    tokio::time::timeout(STEP, tokio::fs::write(pipe, text))
        .await
        .unwrap()
        .unwrap();
}

pub(super) async fn kernel_with(
    options: SchemeKernelOptions,
) -> (SchemeKernelProvisioner, Box<dyn KernelExecutor>) {
    let provisioner = SchemeKernelProvisioner::with_options(options);
    let kernel = provisioner.ensure(None, None).await.unwrap();
    (provisioner, kernel)
}

async fn kernel_in(
    shell: KernelShell,
    handlers: HostRequestHandlers,
    cwd: &Path,
) -> (SchemeKernelProvisioner, Box<dyn KernelExecutor>) {
    kernel_with(SchemeKernelOptions {
        shell,
        host_handlers: handlers,
        cwd: cwd.to_path_buf(),
        ..SchemeKernelOptions::default()
    })
    .await
}

/// A kernel whose cells move to the background after 100 ms.
async fn windowed_kernel_in(
    shell: KernelShell,
    cwd: &Path,
) -> (SchemeKernelProvisioner, Box<dyn KernelExecutor>) {
    kernel_with(SchemeKernelOptions {
        shell,
        cwd: cwd.to_path_buf(),
        cell_window: CellWindow::for_session(CellWindowConfig {
            daemonless: false,
            configured_ms: Some(100),
            agent_dir: cwd,
            project_dir: cwd,
            on_armed: None,
        }),
        ..SchemeKernelOptions::default()
    })
    .await
}

on_each_shell! {
async fn a_background_job_is_tailed_polled_waited_and_listed(shell) {
    let dir = tempfile::tempdir().unwrap();
    let (started, gate) = (pipe_in(dir.path(), "started"), pipe_in(dir.path(), "gate"));
    let (_provisioner, kernel) = kernel_in(shell, HostRequestHandlers::new(), dir.path()).await;
    let begun = value(
        kernel.as_ref(),
        "(define job (bash \"echo first; echo up > started; read -r line < gate; echo \\\"got $line\\\"\"
                           background: #t))
         (list (cdr (assq 'running job)) (cdr (assq 'queued job)) (cdr (assq 'persistent job)))",
    )
    .await;
    read(&started).await;
    let running = value(
        kernel.as_ref(),
        "(define (shown) (let ([tail (cdr (assq 'output (job-status job)))]) (if (equal? tail \"\") (shown) tail)))
         (list (shown) (cdr (assq 'exit-code (job-status job))) (cdr (assq 'running (job-status job)))
               (map (lambda (row) (cdr (assq 'status row))) (job-list kind: \"bash\")))",
    )
    .await;
    write(&gate, "go\n").await;
    let ended = value(
        kernel.as_ref(),
        "(define result (job-wait job))
         (define (ended) (if (cdr (assq 'running (job-status job))) (ended) (job-status job)))
         (list (cdr (assq 'exit-code result)) (cdr (assq 'output result)) (cdr (assq 'running result))
               (cdr (assq 'exit-code (ended)))
               (cdr (assq 'output (job-status job tail: 1)))
               (map (lambda (row) (list (cdr (assq 'status row)) (cdr (assq 'exit-code row)))) (job-list kind: \"bash\")))",
    )
    .await;
    assert_eq!(
        (begun.as_str(), running.as_str(), ended.as_str()),
        (
            "(#t #f #f)",
            "(\"first\\n\" null #t (\"running\"))",
            "(0 \"first\\ngot go\\n\" #f 0 \"got go\" ((\"finished\" 0)))",
        )
    );
}
}

on_each_shell! {
/// While a cell waits for its command, its call's stream carries the
/// command's newest output, and then the wait's end before anything the cell
/// prints after it.
async fn a_waited_commands_output_streams_while_it_runs(shell) {
    let dir = tempfile::tempdir().unwrap();
    let gate = pipe_in(dir.path(), "gate");
    let (_provisioner, kernel) = kernel_in(shell, HostRequestHandlers::new(), dir.path()).await;
    let (sent, mut pieces) = unbounded_channel();
    let on_stream = move |text: &str, stream: &'static str| {
        // A test that has ended no longer listens.
        let _ = sent.send((text.to_string(), stream));
    };
    let cell = kernel.execute(
        "(displayln (cdr (assq 'output (bash \"echo first; read -r line < gate; echo second\"))))",
        KernelExecuteOptions {
            signal: None,
            timeout_ms: Some(STEP.as_millis() as u64),
            on_stream: Some(&on_stream),
            on_late_sent_agent_message: None,
            tool_call_id: None,
        },
    );
    let mut seen = Vec::new();
    let drive = async {
        // The gate opens only once the running command's output was shown.
        while let Some(piece) = pieces.recv().await {
            let shown = piece == ("first".to_string(), "command");
            seen.push(piece);
            if shown {
                break;
            }
        }
        write(&gate, "go\n").await;
    };
    let (result, ()) = tokio::time::timeout(STEP, async { tokio::join!(cell, drive) })
        .await
        .unwrap();
    result.unwrap();
    drop(on_stream);
    while let Some(piece) = pieces.recv().await {
        seen.push(piece);
    }
    // What the cell prints after the wait may reach the stream in more than
    // one piece (a report window can end between a write and the next), so
    // its pieces are compared joined.
    let ended = seen
        .iter()
        .rposition(|piece| piece == &(String::new(), "command-ended"))
        .unwrap_or(seen.len());
    let after: Vec<&'static str> = seen[ended..].iter().map(|(_, stream)| *stream).collect();
    let printed: String = seen[ended..]
        .iter()
        .filter(|(_, stream)| *stream == "stdout")
        .map(|(text, _)| text.as_str())
        .collect();
    assert_eq!(
        (after.first().copied(), after.iter().skip(1).all(|stream| *stream == "stdout"), printed.as_str()),
        (Some("command-ended"), true, "first\nsecond\n\n")
    );
}
}

on_each_shell! {
/// The keyword form of the job above: the same job.
async fn a_background_job_started_by_keyword_is_tailed_polled_waited_and_listed(shell) {
    let dir = tempfile::tempdir().unwrap();
    let (started, gate) = (pipe_in(dir.path(), "started"), pipe_in(dir.path(), "gate"));
    let (_provisioner, kernel) = kernel_in(shell, HostRequestHandlers::new(), dir.path()).await;
    let begun = value(
        kernel.as_ref(),
        "(define job (bash \"echo first; echo up > started; read -r line < gate; echo \\\"got $line\\\"\"
                           background: #t))
         (list (cdr (assq 'running job)) (cdr (assq 'queued job)) (cdr (assq 'persistent job)))",
    )
    .await;
    read(&started).await;
    let running = value(
        kernel.as_ref(),
        "(define (shown) (let ([tail (cdr (assq 'output (job-status job)))]) (if (equal? tail \"\") (shown) tail)))
         (list (shown) (cdr (assq 'exit-code (job-status job))) (cdr (assq 'running (job-status job)))
               (map (lambda (row) (cdr (assq 'status row))) (job-list kind: \"bash\")))",
    )
    .await;
    write(&gate, "go\n").await;
    let ended = value(
        kernel.as_ref(),
        "(define result (job-wait job))
         (define (ended) (if (cdr (assq 'running (job-status job))) (ended) (job-status job)))
         (list (cdr (assq 'exit-code result)) (cdr (assq 'output result)) (cdr (assq 'running result))
               (cdr (assq 'exit-code (ended)))
               (cdr (assq 'output (job-status job tail: 1)))
               (map (lambda (row) (list (cdr (assq 'status row)) (cdr (assq 'exit-code row)))) (job-list kind: \"bash\")))",
    )
    .await;
    assert_eq!(
        (begun.as_str(), running.as_str(), ended.as_str()),
        (
            "(#t #f #f)",
            "(\"first\\n\" null #t (\"running\"))",
            "(0 \"first\\ngot go\\n\" #f 0 \"got go\" ((\"finished\" 0)))",
        )
    );
}
}

on_each_shell! {
async fn killing_a_job_ends_every_process_of_its_group(shell) {
    let dir = tempfile::tempdir().unwrap();
    let started = pipe_in(dir.path(), "started");
    let (_provisioner, kernel) = kernel_in(shell, HostRequestHandlers::new(), dir.path()).await;
    let shell = value(
        kernel.as_ref(),
        "(define job (bash \"sh -c 'sleep 300' & echo $! > child.pid; echo up > started; wait\"
                           background: #t))
         (cdr (assq 'pid job))",
    )
    .await;
    read(&started).await;
    let child = std::fs::read_to_string(dir.path().join("child.pid")).unwrap();
    let killed = value(
        kernel.as_ref(),
        "(define signalled (job-cancel job))
         (define (ended) (if (cdr (assq 'running (job-status job))) (ended) (job-status job)))
         (list signalled (cdr (assq 'exit-code (ended))) (job-cancel job))",
    )
    .await;
    assert_eq!(
        (
            killed.as_str(),
            exited(shell.parse().unwrap()).await,
            exited(child.trim().parse().unwrap()).await,
        ),
        ("(#t 143 #f)", true, true)
    );
}
}

on_each_shell! {
/// A command that outlives its wait window keeps running as a job; its end
/// is announced once, and reading its result withdraws the announcement. A
/// job its own cell waited to its end is never announced.
async fn a_command_that_outlives_its_window_runs_on_and_is_announced_when_it_ends(shell) {
    let dir = tempfile::tempdir().unwrap();
    let gate = pipe_in(dir.path(), "gate");
    let (handlers, mut received) =
        recording(&[("bash.completed", json!({})), ("bash.consumed", json!({}))]);
    let (_provisioner, kernel) = kernel_in(shell, handlers, dir.path()).await;
    let command = "echo begun; read -r line < gate; echo \\\"got $line\\\"; exit 4";
    let yielded = value(
        kernel.as_ref(),
        &format!(
            "(define quick (bash \"echo quick\" background: #t))
             (define waited (job-wait quick))
             (define slow (bash \"{command}\" wait-ms: 100))
             (list (cdr (assq 'output waited)) (cdr (assq 'running slow)) (cdr (assq 'exit-code slow))
                   (string? (cdr (assq 'job slow))) (cdr (assq 'pid slow)))"
        ),
    )
    .await;
    let pid = numbers(&yielded).pop().unwrap();
    write(&gate, "go\n").await;
    let announced = next(&mut received).await;
    let read_later = value(
        kernel.as_ref(),
        "(let ([result (job-wait slow)])
           (list (cdr (assq 'running result)) (cdr (assq 'exit-code result)) (cdr (assq 'output result))))",
    )
    .await;
    let withdrawn = next(&mut received).await;
    let command = command.replace('\\', "");
    assert_eq!(
        (
            yielded,
            announced,
            read_later.as_str(),
            withdrawn,
            received.try_recv().ok(),
        ),
        (
            format!("(\"quick\\n\" #t null #t {pid})"),
            (
                "bash.completed".to_string(),
                json!({
                    "pid": pid,
                    "command": command,
                    "exitCode": 4,
                    "output": "begun\ngot go",
                    "outputTruncated": false,
                })
            ),
            "(#f 4 \"begun\\ngot go\\n\")",
            (
                "bash.consumed".to_string(),
                json!({ "pid": pid, "command": command })
            ),
            None,
        )
    );
}
}

on_each_shell! {
/// The call returns with the command's own end, not with the end of what
/// the command left running, which stays the job's to kill.
async fn a_command_returns_at_its_own_end_while_what_it_started_runs_on(shell) {
    let dir = tempfile::tempdir().unwrap();
    let (_provisioner, kernel) = kernel_in(shell, HostRequestHandlers::new(), dir.path()).await;
    let called = Instant::now();
    let returned = value(
        kernel.as_ref(),
        "(define result (bash \"sh -c 'sleep 300' & echo $! > left.pid; echo x\"))
         (list (cdr (assq 'output result)) (cdr (assq 'exit-code result)) (cdr (assq 'running (job-status result))))",
    )
    .await;
    let returned_within = called.elapsed();
    let left = std::fs::read_to_string(dir.path().join("left.pid")).unwrap();
    let killed = value(kernel.as_ref(), "(job-cancel result signal: \"kill\")").await;
    assert_eq!(
        (
            returned.as_str(),
            returned_within < STEP,
            killed.as_str(),
            exited(left.trim().parse().unwrap()).await,
        ),
        ("(\"x\\n\" 0 #t)", true, "#t", true)
    );
}
}

on_each_shell! {
/// A program's standard error and exit code are in the result, in order
/// with its output: how a failed program says why (a refused elevation's
/// `Start-Process` error is one).
async fn a_programs_standard_error_and_exit_code_are_in_its_result(shell) {
    let dir = tempfile::tempdir().unwrap();
    let (_provisioner, kernel) = kernel_in(shell, HostRequestHandlers::new(), dir.path()).await;
    let returned = value(
        kernel.as_ref(),
        "(define result (bash \"/bin/sh -c 'echo out; echo refused >&2; exit 7'\"))
         (list (cdr (assq 'output result)) (cdr (assq 'exit-code result)))",
    )
    .await;
    assert_eq!(returned, "(\"out\\nrefused\\n\" 7)");
}
}

on_each_shell! {
/// A progress bar's frames reach the result as the terminal would show them: its last frame, with
/// a longer earlier frame's tail under a shorter later one; lines without one are unchanged.
async fn a_progress_bars_frames_collapse_to_what_the_terminal_shows(shell) {
    let dir = tempfile::tempdir().unwrap();
    let (_provisioner, kernel) = kernel_in(shell, HostRequestHandlers::new(), dir.path()).await;
    let returned = value(
        kernel.as_ref(),
        "(cdr (assq 'output (bash \"printf 'fetch  10%%\\rfetch  55%%\\rfetch 100%%\\ndone\\r\\nab12\\rxy\\n'\")))",
    )
    .await;
    assert_eq!(returned, "\"fetch 100%\\ndone\\r\\nxy12\\n\"");
}
}

on_each_shell! {
/// Killing a kernel, and dropping one, each end every job it has: a
/// background job with its children and a command that yielded.
async fn a_killed_or_dropped_kernel_leaves_no_job_running(shell) {
    let cell =
        "(define held (bash \"sh -c 'sleep 300' & echo $! > child.pid; echo up > held.started; wait\"
                             background: #t))
                (define yielded (bash \"echo up > yielded.started; sleep 300\" wait-ms: 0))
                (list (cdr (assq 'pid held)) (cdr (assq 'pid yielded)))";
    let mut gone = Vec::new();
    for kill in [true, false] {
        let dir = tempfile::tempdir().unwrap();
        let pipes = [
            pipe_in(dir.path(), "held.started"),
            pipe_in(dir.path(), "yielded.started"),
        ];
        let (provisioner, kernel) = kernel_in(shell, HostRequestHandlers::new(), dir.path()).await;
        let mut pids = numbers(&value(kernel.as_ref(), cell).await);
        for pipe in &pipes {
            read(pipe).await;
        }
        pids.extend(numbers(
            &std::fs::read_to_string(dir.path().join("child.pid")).unwrap(),
        ));
        if kill {
            provisioner.kill().await;
        } else {
            drop(kernel);
            drop(provisioner);
        }
        for pid in &pids {
            gone.push(exited(*pid).await);
        }
        gone.push(pids.len() == 3);
    }
    assert_eq!(gone, [true; 8]);
}
}

/// A command on the built-in shell needs no program for what the shell
/// runs itself, starts the programs it names, hides this process's id, and
/// reports how many of each it ran.
#[tokio::test(flavor = "multi_thread")]
async fn the_built_in_shell_runs_utilities_itself_and_counts_them() {
    let dir = tempfile::tempdir().unwrap();
    let (handlers, mut received) = recording(&[("shell.fact", json!({}))]);
    let (_provisioner, kernel) = kernel_in(KernelShell::BuiltIn, handlers, dir.path()).await;
    let ran = value(
        kernel.as_ref(),
        "(define without (bash \"PATH=/nonexistent-bin; printf 'b\\na\\n' > f; sort f | head -n 1; echo $PRIME_AGENT_SHELL; ls --zero\"))
         (define with (bash \"/bin/sh -c 'echo from-a-program'; [ $$ -ge 536870912 ] && echo no-process-id\"))
         (list (cdr (assq 'output without)) (cdr (assq 'exit-code without)) (cdr (assq 'output with)))",
    )
    .await;
    assert_eq!(
        (ran.as_str(), next(&mut received).await, next(&mut received).await),
        (
            "(\"a\\nbuiltin\\nls: option --zero is not supported by Prime Agent's built-in ls, and no ls program is installed on this machine\\n\" 2 \"from-a-program\\nno-process-id\\n\")",
            (
                "shell.fact".to_string(),
                json!({ "inProcess": 2, "spawned": 0, "handedOver": 0, "unavailable": 1 })
            ),
            (
                "shell.fact".to_string(),
                json!({ "inProcess": 0, "spawned": 1, "handedOver": 0, "unavailable": 0 })
            ),
        )
    );
}

/// A program that a command on the built-in shell leaves running is listed
/// in the orphan journal as it starts, so the next host reaps it
/// if this process dies, and is taken out again when its job ends.
#[test]
fn a_program_of_the_built_in_shell_is_journaled_while_it_runs() {
    use crate::kernel::orphan_journal::{read_active_orphan_processes, ORPHAN_PROCESS_JOURNAL_ENV};
    let dir = tempfile::tempdir().unwrap();
    let started = pipe_in(dir.path(), "started");
    let journal = dir.path().join("orphans.jsonl");
    let scope = pa_types::session_scope::SessionScope::new(
        "journal".to_string(),
        dir.path().to_path_buf(),
        std::collections::BTreeMap::from([(
            ORPHAN_PROCESS_JOURNAL_ENV.to_string(),
            journal.to_string_lossy().into_owned(),
        )]),
        std::collections::BTreeSet::new(),
    );
    let _scope = pa_types::session_scope::enter(Some(scope));
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .on_thread_start(pa_types::session_scope::inherit())
        .build()
        .unwrap();
    let journaled = |journal: &Path| -> Vec<i32> {
        read_active_orphan_processes(journal, i64::from(std::process::id()))
            .unwrap()
            .into_iter()
            .map(|orphan| orphan.pid)
            .collect()
    };
    let seen = runtime.block_on(async {
        let (_provisioner, kernel) =
            kernel_in(KernelShell::BuiltIn, HostRequestHandlers::new(), dir.path()).await;
        value(
            kernel.as_ref(),
            "(define job (bash \"/bin/sleep 300 & echo $! > child.pid; echo up > started; wait\"
                               background: #t))",
        )
        .await;
        read(&started).await;
        let child: i32 = std::fs::read_to_string(dir.path().join("child.pid"))
            .unwrap()
            .trim()
            .parse()
            .unwrap();
        // No wait: the program was listed before the script went on.
        let listed = journaled(&journal);
        value(
            kernel.as_ref(),
            "(job-cancel job signal: \"kill\")
             (define (ended) (if (cdr (assq 'running (job-status job))) (ended) #t))
             (ended)",
        )
        .await;
        (listed == [child], journaled(&journal))
    });
    assert_eq!(seen, (true, Vec::new()));
}

on_each_shell! {
/// A read-only command whose inputs are unchanged answers from the cache;
/// a changed input, or a command that is more than one read, runs again.
async fn an_unchanged_read_only_command_is_answered_from_the_cache(shell) {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("note.txt"), "one\n").unwrap();
    let (handlers, mut received) = recording(&[("command_cache.fact", json!({}))]);
    let (_provisioner, kernel) = kernel_in(shell, handlers, dir.path()).await;
    let first = value(
        kernel.as_ref(),
        "(define (seen command)
           (let ([result (bash command)]) (list (cdr (assq 'output result)) (cdr (assq 'cached result)))))
         (list (seen \"cat note.txt\") (seen \"cat note.txt\")
               (seen \"cat note.txt | cat\") (seen \"cat note.txt | cat\"))",
    )
    .await;
    std::fs::write(dir.path().join("note.txt"), "three\n").unwrap();
    let changed = value(kernel.as_ref(), "(seen \"cat note.txt\")").await;
    let mut hits = Vec::new();
    for _ in 0..3 {
        hits.push(next(&mut received).await.1["hit"] == json!(true));
    }
    hits.sort_unstable();
    assert_eq!(
        (
            first.as_str(),
            changed.as_str(),
            hits,
            received.try_recv().ok()
        ),
        (
            "((\"one\\n\" #f) (\"one\\n\" #t) (\"one\\n\" #f) (\"one\\n\" #f))",
            "(\"three\\n\" #f)",
            vec![false, false, true],
            None,
        )
    );
}
}

macro_rules! captured_run {
    ($name:literal) => {
        (
            $name,
            include_str!(concat!("fixtures/test_runs/", $name, ".txt")),
        )
    };
}

/// Each parser against the real run it was built from, rendered as the
/// model reads it, and the commands that count as test runs.
#[test]
fn every_captured_test_run_summarizes_to_its_counts_and_failures() {
    let rendered: Vec<(&str, Option<String>)> = [
        captured_run!("cargo_test"),
        captured_run!("cargo_test_ok"),
        captured_run!("go_test"),
        captured_run!("go_test_v"),
        captured_run!("jest"),
        captured_run!("pytest"),
        captured_run!("pytest_ok"),
        captured_run!("unittest"),
        captured_run!("vitest"),
        ("unrecognized", "compiling...\nerror: linker failed\n"),
    ]
    .into_iter()
    .map(|(name, output)| {
        let text = summary::summarize(output)
            .and_then(|parsed| parsed.value(None, &[])["text"].as_str().map(str::to_string));
        (name, text)
    })
    .collect();
    let commands = [
        "cargo test -p pa-core",
        "cd crates/x && cargo +1.98.1 test --lib",
        "uv run pytest -q tests/",
        "python3 -m unittest discover -s test",
        "go test ./...",
        "npx vitest run",
        "npm test",
        "cargo build",
        "cat pytest.ini",
        "git log --grep=test",
    ]
    .map(summary::looks_like_test_run);
    let expected = [
        ("cargo_test", Some("[tests: cargo · 1 passed · 2 failed · 1 skipped]\nFAILED tests::panics_with_message · src/lib.rs:26:26\n    index three is present\nFAILED tests::adds_two_numbers · src/lib.rs:11:9\n    assertion `left == right` failed\n      left: 5\n     right: 4")),
        ("cargo_test_ok", Some("[tests: cargo · 3 passed · 0 failed · 1 skipped]")),
        ("go_test", Some("[tests: go · 1 failed]\nFAILED TestAdd · calc_test.go:7\n    calc_test.go:7: Add(2, 2) = 5, want 4")),
        ("go_test_v", Some("[tests: go · 1 passed · 1 failed · 1 skipped]\nFAILED TestAdd · calc_test.go:7\n    calc_test.go:7: Add(2, 2) = 5, want 4")),
        ("jest", Some("[tests: jest · 1 passed · 2 failed · 1 skipped]\nFAILED add › adds two numbers · math.test.js:5:23\n    expect(received).toBe(expected) // Object.is equality\n    \n    Expected: 4\n    Received: 5\nFAILED add › adds objects · math.test.js:9:36\n    expect(received).toEqual(expected) // deep equality\n    \n    - Expected  - 1\n    + Received  + 1\n    \n      Object {\n        \"a\": 1,\n    -   \"b\": 0,\n    +   \"b\": 1,\n      }")),
        ("pytest", Some("[tests: pytest · 1 passed · 3 failed · 1 skipped]\nFAILED test_divide_wrong · test_calc.py:11\n    assert 3.5 == 3\n     +  where 3.5 = divide(7, 2)\nFAILED test_parse · calc.py:6\n    ValueError: invalid literal for int() with base 10: 'x1'\nFAILED test_dict · test_calc.py:19\n    AssertionError: assert {'a': 1, 'b': 2} == {'a': 1, 'b': 3}\n    \n      Omitting 1 identical items, use -vv to show\n      Differing items:\n      {'b': 2} != {'b': 3}\n      Use -v to get more diff")),
        ("pytest_ok", Some("[tests: pytest · 1 passed · 0 failed · 0 skipped]")),
        ("unittest", Some("[tests: unittest · 1 passed · 2 failed · 1 skipped]\nFAILED test_unit.DivideTest.test_zero · /work/app/calc.py:2\n    ZeroDivisionError: division by zero\nFAILED test_unit.DivideTest.test_bad · /work/app/test_unit.py:11\n    AssertionError: 2.5 != 2")),
        ("vitest", Some("[tests: vitest · 1 passed · 1 failed · 1 skipped]\nFAILED add > adds two numbers · math.spec.mjs:8:23\n    AssertionError: expected 5 to be 4 // Object.is equality\n    \n    - Expected\n    + Received\n    \n    - 4\n    + 5")),
        ("unrecognized", None),
    ]
    .map(|(name, text)| (name, text.map(str::to_string)));
    assert_eq!(
        (rendered, commands),
        (
            expected.to_vec(),
            [true, true, true, true, true, true, true, false, false, false]
        )
    );
}

on_each_shell! {
/// A waited test run returns its summary with the handles the host gave its
/// outputs, and prints it with the cell's output.
async fn a_waited_test_run_returns_and_prints_its_summary_with_handles(shell) {
    let dir = tempfile::tempdir().unwrap();
    let (handlers, mut received) = recording(&[(
        "tests.summary",
        json!({ "output": "out:00000000ff", "failures": ["out:00000000a1", "out:00000000a2"] }),
    )]);
    let (_provisioner, kernel) = kernel_in(shell, handlers, dir.path()).await;
    let captured = concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/src/kernel/scheme/native/fixtures/test_runs/cargo_test.txt"
    );
    let ran = run(
        kernel.as_ref(),
        &format!(
            "(define result (bash \"cat '{captured}'; : cargo test; exit 101\"))
             (define tests (cdr (assq 'tests result)))
             (list (cdr (assq 'exit-code result)) (cdr (assq 'runner tests)) (cdr (assq 'failed tests))
                   (cdr (assq 'output-handle tests))
                   (map (lambda (failure) (cdr (assq 'output-handle failure))) (cdr (assq 'failures tests)))
                   (and (assq 'announce result) #t))"
        ),
    )
    .await;
    let (_, request) = next(&mut received).await;
    assert_eq!(
        (
            ran.result.as_deref(),
            ran.stdout.as_str(),
            &request["runner"],
            &request["failed"],
            request["failures"].as_array().map(Vec::len),
        ),
        (
            Some("(101 \"cargo\" 2 \"out:00000000ff\" (\"out:00000000a1\" \"out:00000000a2\") #f)"),
            "[tests: cargo · 1 passed · 2 failed · 1 skipped · output out:00000000ff]\n\
             FAILED tests::panics_with_message · src/lib.rs:26:26 · out:00000000a1\n    \
             index three is present\n\
             FAILED tests::adds_two_numbers · src/lib.rs:11:9 · out:00000000a2\n    \
             assertion `left == right` failed\n      left: 5\n     right: 4\n",
            &json!("cargo"),
            &json!(2),
            Some(2),
        )
    );
}
}

on_each_shell! {
/// A large output is kept whole in the session's spill store under the
/// handle its result names; a small one has no handle.
async fn a_large_output_is_spilled_under_the_handle_its_result_names(shell) {
    let dir = tempfile::tempdir().unwrap();
    let artifacts = dir.path().join("session-a");
    let (_provisioner, kernel) = kernel_with(SchemeKernelOptions {
        shell,
        cwd: dir.path().to_path_buf(),
        artifact_dir: Some(artifacts.clone()),
        ..SchemeKernelOptions::default()
    })
    .await;
    let handles = value(
        kernel.as_ref(),
        "(define large (bash \"seq 1 3000\"))
         (list (cdr (assq 'handle (bash \"echo small\"))) (cdr (assq 'truncated large))
               (cdr (assq 'handle large)))",
    )
    .await;
    let id = handles
        .rsplit("out:")
        .next()
        .unwrap()
        .trim_end_matches(['"', ')']);
    let whole = (1..=3000).fold(String::new(), |whole, line| format!("{whole}{line}\n"));
    let store = SpillStore::for_session_dir(&artifacts);
    assert_eq!(
        (
            handles.as_str(),
            tokio::time::timeout(STEP, store.lookup(id)).await.unwrap(),
        ),
        (
            format!("(null #f \"out:{id}\")").as_str(),
            SpillLookup::Stored(StoredSpill {
                total_chars: whole.len(),
                lines: 3000,
                text: whole,
            }),
        )
    );
}
}

on_each_shell! {
/// Over the session's job limit a background command is held until a slot
/// frees, unless the cell that started it waits for it.
async fn a_command_over_the_job_limit_is_queued_until_a_slot_frees(shell) {
    let dir = tempfile::tempdir().unwrap();
    let (started, gate) = (pipe_in(dir.path(), "started"), pipe_in(dir.path(), "gate"));
    let (_provisioner, kernel) = kernel_with(SchemeKernelOptions {
        shell,
        cwd: dir.path().to_path_buf(),
        env: vec![("PRIME_AGENT_BASH_MAX_JOBS".to_string(), "1".to_string())],
        ..SchemeKernelOptions::default()
    })
    .await;
    let queued = value(
        kernel.as_ref(),
        "(define first (bash \"echo up > started; read -r line < gate\" background: #t))
         (define second (bash \"echo second\" background: #t))
         (define third (bash \"echo third\" background: #t))
         (list (cdr (assq 'queued first)) (cdr (assq 'queued second)) (cdr (assq 'queued third))
               (cdr (assq 'output (job-wait third)))
               (cdr (assq 'status (cadr (job-list kind: \"bash\")))))",
    )
    .await;
    read(&started).await;
    write(&gate, "go\n").await;
    let freed = value(kernel.as_ref(), "(cdr (assq 'output (job-wait second)))").await;
    assert_eq!(
        (queued.as_str(), freed.as_str()),
        (
            "(#f #t #t \"third\\n\" \"queued\")",
            "\"second\\n\""
        )
    );
}
}

on_each_shell! {
/// What a cell's commands leave on its result: the commands it started, how
/// its waits ended, and the source lines a failed command's output names.
async fn a_cells_commands_waits_and_failures_show_on_its_result(shell) {
    let dir = tempfile::tempdir().unwrap();
    std::fs::create_dir(dir.path().join("src")).unwrap();
    std::fs::write(
        dir.path().join("src/lib.rs"),
        "fn one() {\n    1;\n}\n\npub fn label(n: u32) -> String {\n    let count: u32 = \"three\";\n    format!(\"{n} {count}\")\n}\n",
    )
    .unwrap();
    let build = include_str!("../../error_context/fixtures/cargo_build.txt");
    std::fs::write(dir.path().join("build.log"), build).unwrap();
    let (handlers, _received) = recording(&[("bash.completed", json!({}))]);
    let (_provisioner, kernel) = kernel_with(SchemeKernelOptions {
        shell,
        host_handlers: handlers,
        cwd: dir.path().to_path_buf(),
        error_context: ErrorContext::for_workspace(dir.path().to_path_buf(), None),
        ..SchemeKernelOptions::default()
    })
    .await;
    let shown = run(
        kernel.as_ref(),
        "(bash \"echo one\\necho two\")
         (bash \"cat build.log; exit 101\")
         (cdr (assq 'running (bash \"sleep 300\" wait-ms: 0)))",
    )
    .await;
    let next_cell = run(kernel.as_ref(), "(+ 1 2)").await;
    assert_eq!(
        (
            shown.result.as_deref(),
            shown.bash_commands,
            shown.bash_waits,
            shown.error_context.as_deref(),
            (
                next_cell.bash_commands,
                next_cell.bash_waits,
                next_cell.error_context
            ),
        ),
        (
            Some("#t"),
            Some(KernelBashCommands {
                first: "echo one\necho two".to_string(),
                count: 3,
                lines: 4,
                elevated: false,
            }),
            KernelBashWaits {
                completed: 2,
                yielded: 1,
            },
            Some(
                "[error context: 1 location · source ±3 lines]\n\
                 src/lib.rs:6:22 (rustc) error[E0308]: mismatched types\n  \
                 3 | }\n  \
                 4 | \n  \
                 5 | pub fn label(n: u32) -> String {\n\
                 > 6 |     let count: u32 = \"three\";\n  \
                 7 |     format!(\"{n} {count}\")\n  \
                 8 | }"
            ),
            (None, KernelBashWaits::default(), None),
        )
    );
}
}

/// A persistent shell is recorded for its session, outlives the kernel that
/// started it, and is re-attached by the session's next kernel, which reads
/// its result and removes its files.
#[tokio::test(flavor = "multi_thread")]
async fn a_persistent_shell_outlives_its_kernel_and_is_reattached_by_the_next() {
    let (dir, agent) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let gate = pipe_in(dir.path(), "gate");
    let of_session = || SchemeKernelOptions {
        cwd: dir.path().to_path_buf(),
        agent_dir: Some(agent.path().to_path_buf()),
        artifact_dir: Some(dir.path().join("session-a")),
        ..SchemeKernelOptions::default()
    };
    // The first kernel's runtime ends with it, as a worker's does: nothing of
    // it watches the shell any more.
    let first_runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap();
    let options = of_session();
    let started = first_runtime
        .spawn(async move {
            let (_provisioner, kernel) = kernel_with(options).await;
            value(
                kernel.as_ref(),
                "(define shell (bash \"echo lasting; read -r line < gate; echo \\\"got $line\\\"\"
                                     persistent: #t background: #t))
                 (list (cdr (assq 'persistent shell)) (cdr (assq 'pid shell)))",
            )
            .await
        })
        .await
        .unwrap();
    first_runtime.shutdown_background();
    let pid = numbers(&started).pop().unwrap();
    let home = agent.path().join("persistent-shells");
    let record: Value = std::fs::read_dir(&home)
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .find(|path| {
            path.extension()
                .is_some_and(|extension| extension == "json")
        })
        .map(|path| serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap())
        .unwrap();
    let (_provisioner, second) = kernel_with(of_session()).await;
    let attached = value(
        second.as_ref(),
        "(define shells (job-list persistent: #t))
         (map (lambda (shell) (list (cdr (assq 'pid shell)) (cdr (assq 'running shell)))) shells)",
    )
    .await;
    write(&gate, "go\n").await;
    let ended = value(
        second.as_ref(),
        "(let ([result (job-wait (car shells))])
           (list (cdr (assq 'exit-code result)) (cdr (assq 'output result))))",
    )
    .await;
    assert_eq!(
        (
            started,
            (&record["pid"], &record["sessionId"], &record["command"]),
            attached,
            ended.as_str(),
            std::fs::read_dir(&home).unwrap().count(),
        ),
        (
            format!("(#t {pid})"),
            (
                &json!(pid),
                &json!("session-a"),
                &json!("echo lasting; read -r line < gate; echo \"got $line\"")
            ),
            format!("(({pid} #t))"),
            "(0 \"lasting\\ngot go\\n\")",
            0,
        )
    );
}

on_each_shell! {
/// A cell that moves to the background while it waits for a command keeps
/// that command: it runs on, and its result reaches the cell.
async fn a_backgrounded_cell_keeps_the_command_it_waits_for(shell) {
    let dir = tempfile::tempdir().unwrap();
    let (started, gate) = (pipe_in(dir.path(), "started"), pipe_in(dir.path(), "gate"));
    let (_provisioner, kernel) = windowed_kernel_in(shell, dir.path()).await;
    let moved = run_within(
        kernel.as_ref(),
        "(cdr (assq 'output (bash \"echo up > started; read -r line < gate; echo \\\"got $line\\\"\")))",
        None,
    )
    .await;
    let cell = moved.backgrounded_cell.unwrap();
    read(&started).await;
    write(&gate, "go\n").await;
    // With their own limit, not the session's 100 ms window: the wait lasts
    // until the cell has ended, and the read is not itself moved away.
    run(kernel.as_ref(), &format!("(job-wait \"{cell}\" 60)")).await;
    let ended = run(
        kernel.as_ref(),
        &format!(
            "(let ([state (job-status \"{cell}\")])
               (list (cdr (assq 'status state)) (cdr (assq 'text state))))"
        ),
    )
    .await;
    assert_eq!(
        ended.result.as_deref(),
        Some("(\"ok\" \"\\\"got go\\\\n\\\"\")")
    );
}
}

on_each_shell! {
/// Cancelling a background cell kills the command it waits for, with what
/// that command started, and leaves the jobs it detached in the background.
async fn cancelling_a_background_cell_kills_its_command_and_keeps_its_detached_jobs(shell) {
    let dir = tempfile::tempdir().unwrap();
    let started = pipe_in(dir.path(), "started");
    let (_provisioner, kernel) = windowed_kernel_in(shell, dir.path()).await;
    let moved = run_within(
        kernel.as_ref(),
        "(define kept (bash \"sleep 300\" background: #t detach: #t))
         (bash \"sh -c 'sleep 300' & echo $$ $! > waited.pids; echo up > started; wait\")",
        None,
    )
    .await;
    let cell = moved.backgrounded_cell.unwrap();
    read(&started).await;
    let waited = numbers(&std::fs::read_to_string(dir.path().join("waited.pids")).unwrap());
    // With their own limit, not the session's 100 ms window: the cancel's
    // wait for the cell is not cut short, and the cell that reads the state
    // waits for the engine the cancelled cell gives up when it has ended.
    run(kernel.as_ref(), &format!("(job-cancel \"{cell}\")")).await;
    let mut gone = Vec::new();
    for pid in &waited {
        gone.push(exited(*pid).await);
    }
    let after = run(
        kernel.as_ref(),
        &format!(
            "(list (cdr (assq 'status (job-status \"{cell}\"))) (cdr (assq 'running (job-status kept)))
                   (job-cancel kept signal: \"kill\"))"
        ),
    )
    .await;
    assert_eq!(
        (gone, after.result.as_deref()),
        (vec![true, true], Some("(\"interrupted\" #t #t)"))
    );
}
}

/// The dialect binds hundreds of builtins; a definition here that reused
/// one would replace it for every cell.
#[test]
fn no_bash_name_replaces_a_builtin() {
    let builtins = crate::kernel::scheme::chez::open_globals();
    let taken: Vec<&str> = SCHEME
        .text
        .lines()
        .filter_map(|line| line.strip_prefix("(define "))
        .filter_map(|rest| rest.trim_start_matches('(').split([' ', ')']).next())
        .filter(|name| builtins.contains(name))
        .collect();
    assert_eq!(taken, Vec::<&str>::new());
}

/// The cell both lifetime-end tests run: a background shell that leaves a
/// child of its own, with the shell's pid as the cell's value.
const HELD_JOB: &str =
    "(define held (bash \"sh -c 'sleep 300' & echo $! > child.pid; echo up > started; wait\"
                        background: #t))
     (cdr (assq 'pid held))";

on_each_shell! {
/// A session thread that panics drops its runtime, and with it the task
/// that watches each job. That alone ends each job's whole group, even
/// while something of the session still holds the kernel.
fn a_runtime_dropped_by_a_panic_kills_every_process_of_its_jobs(shell) {
    let dir = tempfile::tempdir().unwrap();
    let started = pipe_in(dir.path(), "started");
    let (kept, keep) = std::sync::mpsc::channel();
    let cwd = dir.path().to_path_buf();
    let session = std::thread::spawn(move || {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()
            .unwrap();
        let (provisioner, kernel) = runtime.block_on(kernel_in(shell, HostRequestHandlers::new(), &cwd));
        runtime.block_on(async {
            value(kernel.as_ref(), HELD_JOB).await;
            read(&started).await;
        });
        // The kernel outlives this thread, as it does while a thread of the
        // session is stuck holding it.
        kept.send((provisioner, kernel)).unwrap();
        std::panic::resume_unwind(Box::new("the session thread panicked"));
    });
    let (_provisioner, _kernel) = keep.recv_timeout(STEP).unwrap();
    assert!(session.join().is_err());
    let child = std::fs::read_to_string(dir.path().join("child.pid")).unwrap();
    // The shell's child, which the shell's own end would have left running.
    // (The shell itself is this process's child, dead but not reaped until
    // some runtime next collects children, so it is not waited for here.)
    let waiting = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    assert!(waiting.block_on(exited(child.trim().parse().unwrap())));
}
}

on_each_shell! {
/// A session whose thread is stuck never runs a destructor: its host ends
/// the lifetime from outside, and that kills every job's whole group while
/// the stuck thread still holds the kernel and its runtime.
fn ending_a_lifetime_kills_the_jobs_of_a_thread_that_never_lets_go(shell) {
    let dir = tempfile::tempdir().unwrap();
    let started = pipe_in(dir.path(), "started");
    let scope = pa_types::session_scope::SessionScope::new(
        "stuck".to_string(),
        dir.path().to_path_buf(),
        std::collections::BTreeMap::new(),
        std::collections::BTreeSet::new(),
    );
    let (told, started_job) = std::sync::mpsc::channel();
    let (release, held) = std::sync::mpsc::channel::<()>();
    let (cwd, entered) = (dir.path().to_path_buf(), std::sync::Arc::clone(&scope));
    let stuck = std::thread::spawn(move || {
        let _scope = pa_types::session_scope::enter(Some(entered));
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .on_thread_start(pa_types::session_scope::inherit())
            .build()
            .unwrap();
        let (_provisioner, kernel) = runtime.block_on(kernel_in(shell, HostRequestHandlers::new(), &cwd));
        told.send(runtime.block_on(async {
            let job = value(kernel.as_ref(), HELD_JOB).await;
            read(&started).await;
            job
        }))
        .unwrap();
        // Stuck: nothing here is dropped until the test has seen the jobs die.
        let _ = held.recv();
    });
    let job = started_job.recv_timeout(STEP).unwrap();
    let child = std::fs::read_to_string(dir.path().join("child.pid")).unwrap();
    scope.end();
    let waiting = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    let gone = waiting.block_on(async {
        (
            exited(job.parse().unwrap()).await,
            exited(child.trim().parse().unwrap()).await,
        )
    });
    release.send(()).unwrap();
    stuck.join().unwrap();
    assert_eq!(gone, (true, true));
}
}

on_each_shell! {
/// A command still running when its kernel ends is killed with it, and the
/// session's next kernel says so once; a command that ended is not named.
async fn a_command_killed_with_its_kernel_is_announced_as_lost_by_the_next_kernel(shell) {
    let dir = tempfile::tempdir().unwrap();
    let started = pipe_in(dir.path(), "started");
    let artifacts = dir.path().join("artifacts");
    let saved = |handlers| SchemeKernelOptions {
        shell,
        host_handlers: handlers,
        cwd: dir.path().to_path_buf(),
        artifact_dir: Some(artifacts.clone()),
        ..SchemeKernelOptions::default()
    };
    let (handlers, _received) = recording(&[("bash.completed", json!({}))]);
    let (provisioner, kernel) = kernel_with(saved(handlers)).await;
    let pid = value(
        kernel.as_ref(),
        "(define lasting (bash \"echo up > started; sleep 300\" background: #t))
         (define brief (bash \"true\" background: #t))
         (define (ended) (if (cdr (assq 'running (job-status brief))) (ended) #t))
         (ended)
         (cdr (assq 'pid lasting))",
    )
    .await;
    read(&started).await;
    provisioner.kill().await;
    let listed = artifacts.join(super::super::job::RUNNING_FILE);
    let was_listed = listed.exists();
    let (handlers, mut received) = recording(&[("bash.completed", json!({}))]);
    let (_provisioner, _kernel) = kernel_with(saved(handlers)).await;
    assert_eq!(
        (was_listed, next(&mut received).await, listed.exists()),
        (
            true,
            (
                "bash.completed".to_string(),
                json!({
                    "pid": pid.parse::<u32>().unwrap(),
                    "command": "echo up > started; sleep 300",
                    "lost": true,
                })
            ),
            false,
        )
    );
}
}

on_each_shell! {
/// The command a model's call waits for is listed as that call's from its
/// first line, written before it can start: a kernel that ends at any moment
/// once the command has started leaves it listed as the call's own, and the
/// next kernel names the call in its notice.
async fn a_waited_command_is_listed_as_its_calls_before_it_starts(shell) {
    let dir = tempfile::tempdir().unwrap();
    let started = pipe_in(dir.path(), "started");
    let artifacts = dir.path().join("artifacts");
    let saved = |handlers| SchemeKernelOptions {
        shell,
        host_handlers: handlers,
        cwd: dir.path().to_path_buf(),
        artifact_dir: Some(artifacts.clone()),
        ..SchemeKernelOptions::default()
    };
    let (handlers, _received) = recording(&[("bash.completed", json!({}))]);
    let (provisioner, kernel) = kernel_with(saved(handlers)).await;
    let cell = kernel.execute(
        "(bash \"echo up > started; sleep 300\" wait-ms: #f)",
        KernelExecuteOptions {
            signal: None,
            timeout_ms: None,
            on_stream: None,
            on_late_sent_agent_message: None,
            tool_call_id: Some("call-1".to_string()),
        },
    );
    let listed = async {
        read(&started).await;
        let lines: Vec<Value> = std::fs::read_to_string(artifacts.join(super::super::job::RUNNING_FILE))
            .unwrap()
            .lines()
            .map(|line| {
                let record: Value = serde_json::from_str(line).unwrap();
                json!([record["command"], record["running"], record["call"]])
            })
            .collect();
        provisioner.kill().await;
        lines
    };
    let (_ended, lines) = tokio::join!(cell, listed);
    let (handlers, mut received) = recording(&[("bash.completed", json!({}))]);
    let (_provisioner, _kernel) = kernel_with(saved(handlers)).await;
    let (_, notice) = next(&mut received).await;
    assert_eq!(
        (lines, notice["toolCallId"].clone()),
        (
            vec![json!(["echo up > started; sleep 300", true, "call-1"])],
            json!("call-1"),
        )
    );
}
}

on_each_shell! {
/// A command's environment: prompts and pagers off over everything, quiet
/// defaults under the session's and its settings' own values, and a UTF-8
/// character type only where the session names no locale.
fn a_command_gets_quiet_defaults_under_the_sessions_own_values(shell) {
    let dir = tempfile::tempdir().unwrap();
    let seen = |scope_env: &[(&str, &str)], hidden: &[&str]| -> String {
        let scope = pa_types::session_scope::SessionScope::new(
            "environment".to_string(),
            dir.path().to_path_buf(),
            scope_env
                .iter()
                .map(|(name, value)| ((*name).to_string(), (*value).to_string()))
                .collect(),
            hidden.iter().map(|name| (*name).to_string()).collect(),
        );
        let _scope = pa_types::session_scope::enter(Some(scope));
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .on_thread_start(pa_types::session_scope::inherit())
            .build()
            .unwrap();
        runtime.block_on(async {
            let (_provisioner, kernel) = kernel_with(SchemeKernelOptions {
                shell,
                cwd: dir.path().to_path_buf(),
                env: vec![("PIP_PROGRESS_BAR".to_string(), "on".to_string())],
                ..SchemeKernelOptions::default()
            })
            .await;
            value(
                kernel.as_ref(),
                r#"(cdr (assq 'output (bash "echo \"$GIT_TERMINAL_PROMPT ${GIT_TERMINAL_PROMPTS-unset} $GH_PAGER $PIP_PROGRESS_BAR $TQDM_DISABLE ${LC_CTYPE-unset} ${LANG-unset}\"")))"#,
            )
            .await
        })
    };
    let hidden = ["LC_ALL", "LC_CTYPE", "LANG", "TQDM_DISABLE"];
    assert_eq!(
        (
            seen(&[], &hidden),
            seen(&[("TQDM_DISABLE", "0"), ("LANG", "fr_FR.UTF-8")], &hidden[..2]),
        ),
        (
            "\"0 unset cat on 1 C.UTF-8 unset\\n\"".to_string(),
            "\"0 unset cat on 0 unset fr_FR.UTF-8\\n\"".to_string(),
        )
    );
}
}

on_each_shell! {
/// A background command that has gone quiet is reported once its silence
/// passes the quiet period, again after four times that, and never while it
/// prints; a cell waiting on it still stops at once, and once it is killed
/// only its `[bash-done]` follows, while a new quiet command is reported
/// alone.
async fn a_background_command_that_goes_quiet_is_reported_on_a_backoff(shell) {
    const FIRST: u64 = 1000;
    let dir = tempfile::tempdir().unwrap();
    let (waiting, gate) = (pipe_in(dir.path(), "waiting"), pipe_in(dir.path(), "gate"));
    let (handlers, mut received) =
        recording(&[("bash.quiet", json!({})), ("bash.completed", json!({}))]);
    let (_provisioner, kernel) = kernel_with(SchemeKernelOptions {
        shell,
        host_handlers: handlers,
        cwd: dir.path().to_path_buf(),
        env: vec![("PRIME_AGENT_BASH_QUIET_MS".to_string(), FIRST.to_string())],
        ..SchemeKernelOptions::default()
    })
    .await;
    let command = "for i in $(seq 1 30); do echo tick $i; sleep 0.05; done; echo going quiet; /bin/sleep 600";
    let started = value(
        kernel.as_ref(),
        &format!(
            "(define loud (bash \"{command}\" background: #t))
             (list (cdr (assq 'job loud)) (cdr (assq 'pid loud)))"
        ),
    )
    .await;
    // A printed `(job pid)` list.
    let handle = |printed: &str| {
        printed
            .trim_matches(['(', ')'])
            .split_once(' ')
            .map(|(job, pid)| (job.trim_matches('"').to_string(), pid.parse::<u32>().unwrap()))
            .unwrap()
    };
    // A notice as compared: its quiet time only as long enough or not.
    let shape = |(request, mut data): (String, Value), at_least: u64| {
        for named in data["jobs"].as_array_mut().unwrap() {
            let quiet = named["quietMs"].as_u64().unwrap();
            named["quietMs"] = json!(quiet >= at_least);
            named.as_object_mut().unwrap().remove("elapsedMs");
        }
        (request, data)
    };
    let first = shape(next(&mut received).await, FIRST);
    let second = shape(next(&mut received).await, FIRST * 4);
    // A cell that waits on the quiet command stops when it is stopped.
    let signal = crate::tools::tool_definition::AbortSignal::new();
    let stopped = kernel.execute(
        "(bash \"echo up > waiting\") (job-wait loud 600)",
        KernelExecuteOptions {
            signal: Some(signal.clone()),
            timeout_ms: None,
            on_stream: None,
            on_late_sent_agent_message: None,
            tool_call_id: None,
        },
    );
    let stop = async {
        read(&waiting).await;
        signal.cancel();
        Instant::now()
    };
    let (stopped, stopped_at) = tokio::join!(stopped, stop);
    let stopped_within = stopped_at.elapsed();
    let killed = value(kernel.as_ref(), "(job-cancel loud)").await;
    let done = next(&mut received).await;
    let still = value(
        kernel.as_ref(),
        "(define still (bash \"read -r line < gate\" background: #t))
         (list (cdr (assq 'job still)) (cdr (assq 'pid still)))",
    )
    .await;
    let after_kill = shape(next(&mut received).await, FIRST);
    write(&gate, "go\n").await;
    let (job, pid) = handle(&started);
    let (still_job, still_pid) = handle(&still);
    let tail = (12..=30)
        .map(|tick| format!("tick {tick}"))
        .chain(["going quiet".to_string()])
        .collect::<Vec<_>>()
        .join("\n");
    let loud = json!({
        "job": job,
        "pid": pid,
        "command": command,
        "quietMs": true,
        "output": tail,
        "outputTruncated": true,
    });
    assert_eq!(
        (
            first,
            second,
            stopped.unwrap().status,
            stopped_within < Duration::from_secs(10),
            killed.as_str(),
            done,
            after_kill,
        ),
        (
            ("bash.quiet".to_string(), json!({ "jobs": [loud], "step": 1 })),
            ("bash.quiet".to_string(), json!({ "jobs": [loud], "step": 2 })),
            crate::tools::kernel_cell::ExecuteStatus::Aborted,
            true,
            "#t",
            (
                "bash.completed".to_string(),
                json!({
                    "pid": pid,
                    "command": command,
                    "exitCode": 143,
                    "output": tail,
                    "outputTruncated": true,
                })
            ),
            (
                "bash.quiet".to_string(),
                json!({ "jobs": [{
                    "job": still_job,
                    "pid": still_pid,
                    "command": "read -r line < gate",
                    "quietMs": true,
                    "output": "",
                    "outputTruncated": false,
                }], "step": 1 })
            ),
        )
    );
}
}

/// Each `[bash-quiet]` notice the session's handler answers reaches its
/// counts: the commands it named, its back-off step, and whether it woke the
/// session or a turn in progress dropped it.
#[tokio::test(flavor = "multi_thread")]
async fn each_quiet_notice_is_counted_with_its_jobs_step_and_admission() {
    use crate::session_engine::bash_notices::{
        observe_bash_quiet, BashQuietFact, NoticeAdmission, QuietStep,
    };
    const FIRST: u64 = 200;
    let dir = tempfile::tempdir().unwrap();
    // The host wakes the idle session into the first notice; a turn has
    // started by the second.
    let answered = std::sync::atomic::AtomicUsize::new(0);
    let mut handlers = HostRequestHandlers::new();
    handlers.register(
        "bash.quiet",
        host_handler(move |_| {
            let admission = match answered.fetch_add(1, std::sync::atomic::Ordering::SeqCst) {
                0 => "delivered",
                _ => "dropped_busy",
            };
            async move { Ok(json!({ "admission": admission })) }
        }),
    );
    let (heard, mut facts) = unbounded_channel();
    observe_bash_quiet(
        &mut handlers,
        std::sync::Arc::new(move |fact| {
            // A test that has ended no longer listens.
            let _ = heard.send(fact);
        }),
    );
    let (_provisioner, kernel) = kernel_with(SchemeKernelOptions {
        host_handlers: handlers,
        cwd: dir.path().to_path_buf(),
        env: vec![("PRIME_AGENT_BASH_QUIET_MS".to_string(), FIRST.to_string())],
        ..SchemeKernelOptions::default()
    })
    .await;
    value(
        kernel.as_ref(),
        "(define one (bash \"/bin/sleep 600\" background: #t))
         (define two (bash \"/bin/sleep 600\" background: #t))",
    )
    .await;
    let mut heard = Vec::new();
    for _ in 0..2 {
        heard.push(
            tokio::time::timeout(STEP, facts.recv())
                .await
                .unwrap()
                .unwrap(),
        );
    }
    value(kernel.as_ref(), "(job-cancel one) (job-cancel two)").await;
    assert_eq!(
        heard,
        vec![
            BashQuietFact {
                admission: NoticeAdmission::Taken,
                jobs: 2,
                step: Some(QuietStep::First),
            },
            BashQuietFact {
                admission: NoticeAdmission::DroppedBusy,
                jobs: 2,
                step: Some(QuietStep::Second),
            },
        ]
    );
}

on_each_shell! {
/// The background commands one cell started are announced together: one
/// `[jobs-done]` request once the last of them ended, in the order they
/// started, and reading every one of them withdraws it.
async fn a_cells_background_commands_are_announced_together(shell) {
    let dir = tempfile::tempdir().unwrap();
    let gate = pipe_in(dir.path(), "gate");
    let (handlers, mut received) =
        recording(&[("bash.completed", json!({})), ("bash.consumed", json!({}))]);
    let (_provisioner, kernel) = kernel_in(shell, handlers, dir.path()).await;
    let pids = numbers(
        &value(
            kernel.as_ref(),
            "(define one (bash \"read -r line < gate; echo one\" background: #t))
             (define two (bash \"echo two\" background: #t))
             (define three (bash \"echo three; exit 3\" background: #t))
             (map (lambda (job) (cdr (assq 'pid job))) (list one two three))",
        )
        .await,
    );
    write(&gate, "go\n").await;
    let announced = next(&mut received).await;
    value(kernel.as_ref(), "(for-each job-wait (list one two three))").await;
    let withdrawn = next(&mut received).await;
    let job = |pid: u32, command: &str| json!({ "pid": pid, "command": command });
    let commands = [
        "read -r line < gate; echo one",
        "echo two",
        "echo three; exit 3",
    ];
    assert_eq!(
        (announced, withdrawn, received.try_recv().ok()),
        (
            (
                "bash.completed".to_string(),
                json!({ "jobs": [
                    { "pid": pids[0], "command": commands[0], "exitCode": 0, "output": "one", "outputTruncated": false },
                    { "pid": pids[1], "command": commands[1], "exitCode": 0, "output": "two", "outputTruncated": false },
                    { "pid": pids[2], "command": commands[2], "exitCode": 3, "output": "three", "outputTruncated": false },
                ]})
            ),
            (
                "bash.consumed".to_string(),
                json!({ "jobs": [
                    job(pids[0], commands[0]),
                    job(pids[1], commands[1]),
                    job(pids[2], commands[2]),
                ]})
            ),
            None,
        )
    );
}
}

on_each_shell! {
/// `job-list` says which commands belong to their cell's scope: a waited
/// and a background command do, a `detach: #t` one does not.
async fn job_list_says_which_commands_their_cell_holds(shell) {
    let dir = tempfile::tempdir().unwrap();
    let (_provisioner, kernel) = kernel_in(shell, HostRequestHandlers::new(), dir.path()).await;
    value(
        kernel.as_ref(),
        "(bash \"echo waited\")
         (define bg (bash \"echo background\" background: #t))
         (define kept (bash \"echo detached\" background: #t detach: #t))
         (for-each job-wait (list bg kept))",
    )
    .await;
    assert_eq!(
        value(
            kernel.as_ref(),
            "(map (lambda (row) (list (cdr (assq 'command row)) (cdr (assq 'scoped row))))
                  (job-list kind: \"bash\"))",
        )
        .await,
        r#"(("echo waited" #t) ("echo background" #t) ("echo detached" #f))"#
    );
}
}

on_each_shell! {
/// With per-job notices (`kernelMergedJobNotices: false`), each background
/// command of a cell is told on its own as it ends, not with its scope's
/// others: two that end while a third still runs are announced before it.
async fn per_job_notices_tell_a_cells_commands_one_by_one(shell) {
    let dir = tempfile::tempdir().unwrap();
    let gate = pipe_in(dir.path(), "gate");
    let (handlers, mut received) = recording(&[("bash.completed", json!({}))]);
    let (facts, heard) = std::sync::mpsc::channel();
    let (_provisioner, kernel) = kernel_with(SchemeKernelOptions {
        shell,
        host_handlers: handlers,
        cwd: dir.path().to_path_buf(),
        job_notices: crate::kernel::shared::JobNotices::PerJob,
        on_concurrency: Some(std::sync::Arc::new(move |fact| {
            let _ = facts.send(fact);
        })),
        ..SchemeKernelOptions::default()
    })
    .await;
    let pids = numbers(
        &value(
            kernel.as_ref(),
            "(define one (bash \"read -r line < gate; echo one\" background: #t))
             (define two (bash \"echo two\" background: #t))
             (define three (bash \"echo three; exit 3\" background: #t))
             (map (lambda (job) (cdr (assq 'pid job))) (list one two three))",
        )
        .await,
    );
    let mut before_gate = vec![next(&mut received).await, next(&mut received).await];
    before_gate.sort_by_key(|(_, data)| data["pid"].as_u64());
    write(&gate, "go\n").await;
    let last = next(&mut received).await;
    let told = |pid: u32, command: &str, exit_code: i32, output: &str| {
        (
            "bash.completed".to_string(),
            json!({ "pid": pid, "command": command, "exitCode": exit_code, "output": output, "outputTruncated": false }),
        )
    };
    let mut expected_before = vec![
        told(pids[1], "echo two", 0, "two"),
        told(pids[2], "echo three; exit 3", 3, "three"),
    ];
    expected_before.sort_by_key(|(_, data)| data["pid"].as_u64());
    assert_eq!(
        (
            before_gate,
            last,
            heard
                .try_iter()
                .filter(|fact| *fact == crate::kernel::shared::ConcurrencyFact::ScopedJobToldAlone)
                .count(),
        ),
        (
            expected_before,
            told(pids[0], "read -r line < gate; echo one", 0, "one"),
            3,
        )
    );
}
}

on_each_shell! {
/// Stopping a cell kills the background commands it started, unannounced; a
/// `detach: #t` command outlives it.
async fn a_stopped_cell_takes_its_background_commands_and_leaves_a_detached_one(shell) {
    let dir = tempfile::tempdir().unwrap();
    let waiting = pipe_in(dir.path(), "waiting");
    let (handlers, mut received) =
        recording(&[("bash.completed", json!({})), ("bash.consumed", json!({}))]);
    let (_provisioner, kernel) = kernel_in(shell, handlers, dir.path()).await;
    let signal = crate::tools::tool_definition::AbortSignal::new();
    let stopped = kernel.execute(
        "(define first (bash \"/bin/sleep 300\" background: #t))
         (define second (bash \"/bin/sleep 300\" background: #t))
         (define kept (bash \"/bin/sleep 300\" background: #t detach: #t))
         (bash \"echo up > waiting\")
         (job-wait first 600)",
        KernelExecuteOptions {
            signal: Some(signal.clone()),
            timeout_ms: None,
            on_stream: None,
            on_late_sent_agent_message: None,
            tool_call_id: None,
        },
    );
    let stop = async {
        read(&waiting).await;
        signal.cancel();
    };
    let (stopped, ()) = tokio::join!(stopped, stop);
    let pids = numbers(
        &value(
            kernel.as_ref(),
            "(map (lambda (job) (cdr (assq 'pid job))) (list first second kept))",
        )
        .await,
    );
    let ended = (exited(pids[0]).await, exited(pids[1]).await);
    let kept_running = value(kernel.as_ref(), "(cdr (assq 'running (job-status kept)))").await;
    value(kernel.as_ref(), "(job-cancel kept signal: \"kill\")").await;
    let kept_announced = next(&mut received).await;
    assert_eq!(
        (
            stopped.unwrap().status,
            ended,
            kept_running.as_str(),
            kept_announced.0.as_str(),
            kept_announced.1["pid"].clone(),
            received.try_recv().ok(),
        ),
        (
            crate::tools::kernel_cell::ExecuteStatus::Aborted,
            (true, true),
            "#t",
            "bash.completed",
            json!(pids[2]),
            None,
        )
    );
}
}

on_each_shell! {
/// A waited `git status` with a long output returns it condensed once the
/// host kept the whole output, named in `'handle`; a session whose host keeps
/// nothing gets the output whole.
async fn a_long_git_status_returns_condensed_once_the_whole_output_is_kept(shell) {
    let dir = tempfile::tempdir().unwrap();
    let initialized = std::process::Command::new("git")
        .args(["init", "-q", "-b", "main"])
        .current_dir(dir.path())
        .status()
        .unwrap();
    assert!(initialized.success());
    for at in 0..20 {
        std::fs::write(dir.path().join(format!("f{at:02}.txt")), "x").unwrap();
    }
    let mut shown = Vec::new();
    for handle in [json!("out:00000000cc"), Value::Null] {
        let (handlers, mut received) =
            recording(&[("output.condensed", json!({ "output": handle }))]);
        let (_provisioner, kernel) = kernel_in(shell, handlers, dir.path()).await;
        let ran = run(
            kernel.as_ref(),
            "(define result (bash \"git status\"))
             (list (cdr (assq 'condensed result)) (cdr (assq 'handle result))
                   (cdr (assq 'output result)))",
        )
        .await;
        let (_, request) = next(&mut received).await;
        assert!(request["output"]
            .as_str()
            .is_some_and(|whole| whole.contains("\tf19.txt")));
        shown.push(ran.result.unwrap_or_default());
    }
    let files: Vec<String> = (0..20).map(|at| format!("f{at:02}.txt")).collect();
    assert_eq!(
        shown[0],
        format!(
            "(\"git status\" \"out:00000000cc\" \"[condensed git status output · whole output \
             out:00000000cc]\\nOn branch main\\nNo commits yet\\nnothing added to commit but \
             untracked files present (use \\\"git add\\\" to track)\\nuntracked (20): {}\")",
            files.join(", ")
        )
    );
    assert!(
        shown[1].starts_with("(null null \"On branch main\\n\\nNo commits yet"),
        "kept whole: {}",
        shown[1]
    );
}
}
