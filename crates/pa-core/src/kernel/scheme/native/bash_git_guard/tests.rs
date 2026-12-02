//! The destructive-git guard through a session's kernel, on real
//! repositories in temporary directories.
#![cfg(any(target_os = "linux", target_os = "macos"))]

use std::path::Path;

use serde_json::{json, Value};

use super::super::tests::{kernel_with, next, recording, value, STEP};
use super::{scan, Effect, Found, StashDrop};
use crate::kernel::scheme::{SchemeKernelOptions, SchemeKernelProvisioner};
use crate::platform::KernelShell;
use crate::tools::kernel_cell::{ExecuteResult, KernelExecuteOptions, KernelExecutor};

/// Run git in a test's own repository, with an identity of its own.
fn git(dir: &Path, args: &[&str]) -> String {
    let output = std::process::Command::new("git")
        .args(args)
        .current_dir(dir)
        .env("GIT_AUTHOR_NAME", "Test")
        .env("GIT_AUTHOR_EMAIL", "test@example.invalid")
        .env("GIT_COMMITTER_NAME", "Test")
        .env("GIT_COMMITTER_EMAIL", "test@example.invalid")
        .output()
        .unwrap();
    assert!(output.status.success(), "git {args:?}: {output:?}");
    String::from_utf8(output.stdout).unwrap()
}

/// A repository on `main` with one committed file, `notes.txt`.
fn repository(dir: &Path) {
    git(dir, &["init", "--quiet", "--initial-branch=main"]);
    std::fs::write(dir.join("notes.txt"), "committed\n").unwrap();
    git(dir, &["add", "notes.txt"]);
    git(dir, &["commit", "--quiet", "-m", "first"]);
}

/// A kernel on `shell` in `dir`, and the `git_guard.fact` counts it sends.
async fn guarded_kernel(
    shell: KernelShell,
    dir: &Path,
) -> (
    SchemeKernelProvisioner,
    Box<dyn KernelExecutor>,
    tokio::sync::mpsc::UnboundedReceiver<(String, Value)>,
) {
    let (handlers, received) = recording(&[("git_guard.fact", json!({}))]);
    let (provisioner, kernel) = kernel_with(SchemeKernelOptions {
        shell,
        host_handlers: handlers,
        cwd: dir.to_path_buf(),
        ..SchemeKernelOptions::default()
    })
    .await;
    (provisioner, kernel, received)
}

async fn execute(kernel: &dyn KernelExecutor, code: &str) -> ExecuteResult {
    kernel
        .execute(
            code,
            KernelExecuteOptions {
                signal: None,
                timeout_ms: Some(STEP.as_millis() as u64),
                on_stream: None,
                on_late_sent_agent_message: None,
                tool_call_id: None,
            },
        )
        .await
        .unwrap()
}

/// A hard reset over an uncommitted change is refused before it runs, with
/// what it would lose and how to proceed, and counted; on a clean tree the
/// same command runs.
#[tokio::test(flavor = "multi_thread")]
async fn a_hard_reset_over_uncommitted_changes_is_refused_and_runs_on_a_clean_tree() {
    for shell in [KernelShell::System, KernelShell::BuiltIn] {
        let dir = tempfile::tempdir().unwrap();
        repository(dir.path());
        std::fs::write(dir.path().join("notes.txt"), "uncommitted\n").unwrap();
        let (_provisioner, kernel, mut received) = guarded_kernel(shell, dir.path()).await;
        let refused = value(
            &*kernel,
            r#"(bash "echo ran > ran.txt && git reset --hard")"#,
        )
        .await;
        let kept = std::fs::read_to_string(dir.path().join("notes.txt")).unwrap();
        let fact = next(&mut received).await;
        std::fs::write(dir.path().join("notes.txt"), "committed\n").unwrap();
        let clean = value(
            &*kernel,
            r#"(hash-ref (bash "git reset --hard") 'exit-code)"#,
        )
        .await;
        assert_eq!(
            (
                refused,
                kept,
                dir.path().join("ran.txt").exists(),
                fact,
                clean
            ),
            (
                format!(
                    "Error: Generic: bash: refused `git reset --hard`: it would discard 1 file \
                     with uncommitted changes in {}. Commit or stash them first (git stash push), or pass \
                     #:allow-destructive #t to bash to run it anyway (a snapshot of what it \
                     destroys is saved first)",
                    dir.path().display()
                ),
                "uncommitted\n".to_string(),
                false,
                (
                    "git_guard.fact".to_string(),
                    json!({ "outcome": "refused" })
                ),
                "0".to_string(),
            ),
            "{shell:?}"
        );
    }
}

/// Under `#:allow-destructive` the command runs after the working tree is
/// saved, and the note the cell prints brings the change back.
#[tokio::test(flavor = "multi_thread")]
async fn an_allowed_reset_saves_the_tree_and_prints_how_to_get_it_back() {
    for shell in [KernelShell::System, KernelShell::BuiltIn] {
        let dir = tempfile::tempdir().unwrap();
        repository(dir.path());
        std::fs::write(dir.path().join("notes.txt"), "uncommitted\n").unwrap();
        std::fs::write(dir.path().join("draft.txt"), "untracked\n").unwrap();
        let (_provisioner, kernel, mut received) = guarded_kernel(shell, dir.path()).await;
        let ran = execute(
            &*kernel,
            r#"(hash-ref (bash "git reset --hard && git clean -fdq" #:allow-destructive #t) 'exit-code)"#,
        )
        .await;
        let reset = std::fs::read_to_string(dir.path().join("notes.txt")).unwrap();
        let recover = ran
            .stdout
            .split("bring it back with: ")
            .nth(1)
            .unwrap_or_default()
            .lines()
            .next()
            .unwrap_or_default()
            .to_string();
        let arguments: Vec<&str> = recover.split(' ').skip(1).collect();
        git(dir.path(), &arguments);
        let facts = (next(&mut received).await, next(&mut received).await);
        assert_eq!(
            (
                ran.result,
                reset,
                std::fs::read_to_string(dir.path().join("notes.txt")).unwrap(),
                std::fs::read_to_string(dir.path().join("draft.txt")).unwrap(),
                git(
                    dir.path(),
                    &[
                        "for-each-ref",
                        "--format=%(objecttype)",
                        "refs/prime-agent/snapshots"
                    ]
                )
                .lines()
                .count(),
                facts,
            ),
            (
                Some("0".to_string()),
                "committed\n".to_string(),
                "uncommitted\n".to_string(),
                "untracked\n".to_string(),
                2,
                (
                    (
                        "git_guard.fact".to_string(),
                        json!({ "outcome": "overridden" })
                    ),
                    (
                        "git_guard.fact".to_string(),
                        json!({ "outcome": "overridden" })
                    ),
                ),
            ),
            "{shell:?}: {}",
            ran.stdout
        );
    }
}

/// A forced push to the shared `main` is refused whatever the tree's state;
/// one to a branch of the agent's own runs.
#[tokio::test(flavor = "multi_thread")]
async fn a_forced_push_to_main_is_refused() {
    for shell in [KernelShell::System, KernelShell::BuiltIn] {
        let remote = tempfile::tempdir().unwrap();
        git(
            remote.path(),
            &["init", "--quiet", "--bare", "--initial-branch=main"],
        );
        let dir = tempfile::tempdir().unwrap();
        repository(dir.path());
        git(
            dir.path(),
            &[
                "remote",
                "add",
                "origin",
                &remote.path().display().to_string(),
            ],
        );
        git(
            dir.path(),
            &["push", "--quiet", "origin", "main", "main:topic"],
        );
        let (_provisioner, kernel, _received) = guarded_kernel(shell, dir.path()).await;
        let refused = value(&*kernel, r#"(bash "git push --force origin main")"#).await;
        let own = value(
            &*kernel,
            r#"(hash-ref (bash "git push --quiet --force origin main:topic") 'exit-code)"#,
        )
        .await;
        assert_eq!(
            (refused, own),
            (
                format!(
                    "Error: Generic: bash: refused `git push --force origin main`: it would \
                     rewrite the shared branch main on origin in {}. Push to a branch of your \
                     own instead, or ask the user first, or pass #:allow-destructive #t to bash \
                     to run it anyway (a snapshot of what it destroys is saved first)",
                    dir.path().display()
                ),
                "0".to_string()
            ),
            "{shell:?}"
        );
    }
}

/// On the built-in shell a git command the text hides is judged as its
/// program starts: it does not run, and the script goes on.
#[tokio::test(flavor = "multi_thread")]
async fn the_built_in_shell_refuses_a_hidden_reset_as_it_starts() {
    let dir = tempfile::tempdir().unwrap();
    repository(dir.path());
    std::fs::write(dir.path().join("notes.txt"), "uncommitted\n").unwrap();
    let (_provisioner, kernel, mut received) =
        guarded_kernel(KernelShell::BuiltIn, dir.path()).await;
    let output = value(
        &*kernel,
        r#"(hash-ref (bash "g=git; $g reset --hard; echo after") 'output)"#,
    )
    .await;
    assert_eq!(
        (
            output.contains("refused `git reset --hard`: it would discard 1 file"),
            output.contains("\\nafter"),
            std::fs::read_to_string(dir.path().join("notes.txt")).unwrap(),
            next(&mut received).await,
        ),
        (
            true,
            true,
            "uncommitted\n".to_string(),
            (
                "git_guard.fact".to_string(),
                json!({ "outcome": "refused" })
            ),
        ),
        "{output}"
    );
}

/// The text scan finds the guarded git commands of a script, where each
/// runs, and passes over what saves first or only looks.
#[test]
fn the_scan_finds_guarded_commands_and_where_they_run() {
    let cwd = Path::new("/work");
    let found = |dir: &str, shown: &str, effect: Effect| Found {
        dir: Path::new(dir).to_path_buf(),
        shown: shown.to_string(),
        effect,
    };
    assert_eq!(
        scan(
            "echo 'git reset --hard' # git clean -fd\n\
             git clean -n; cd sub && git -C inner clean -fdx\n\
             FOO=1 sudo git branch -D feature merged\n\
             git stash drop | cat; (git push origin +main:main)\n\
             git push origin topic; git restore --staged a.txt\n\
             git stash -u && git reset --hard HEAD~1 && git checkout -- .",
            cwd,
        ),
        vec![
            found(
                "/work/sub/inner",
                "git -C inner clean -fdx",
                Effect::RemovesUntracked
            ),
            found(
                "/work/sub",
                "git branch -D feature merged",
                Effect::DeletesBranches(vec!["feature".to_string(), "merged".to_string()]),
            ),
            found(
                "/work/sub",
                "git stash drop",
                Effect::DropsStash(StashDrop::One),
            ),
            found(
                "/work/sub",
                "git push origin +main:main",
                Effect::ForcePush {
                    remote: Some("origin".to_string()),
                    branches: vec!["main".to_string()],
                },
            ),
        ]
    );
}
