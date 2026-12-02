//! The destructive-git guard: a `bash` command that would lose the user's
//! work through git is refused before anything of it runs.
//!
//! The guarded commands, and what each would lose:
//!
//! - `reset --hard`, `checkout` with `-f`, `.` or `-- paths`, `switch -f` /
//!   `--discard-changes`, `restore` of the working tree, `rebase`: the
//!   uncommitted changes to tracked files.
//! - `clean -f` (not `-n` or `-i`): the untracked files.
//! - `branch -D` (or `-d --force`): the commits only that branch holds,
//!   those not on `HEAD`.
//! - `stash drop` and `stash clear`: the stash entries.
//! - `push` with `--force`, `-f`, `--force-with-lease`, `--mirror`, a
//!   `+refspec`, `--delete` or a `:branch` refspec, to `main`, `master` or
//!   the remote's default branch: that shared branch's history.
//!
//! Each is refused only when it would lose something (a clean tree, a merged
//! branch, an empty stash let it run), with an error that names the command,
//! what it would lose, and how to proceed. `#:allow-destructive #t` runs it
//! anyway, after a snapshot: the working tree (tracked and untracked files,
//! through a scratch index, so the real one is untouched) or the commits
//! about to become unreachable are pinned under `refs/prime-agent/snapshots/`,
//! and the cell prints how to get them back. A snapshot that cannot be saved
//! refuses the command.
//!
//! Both shells: before a script starts, its text is scanned for git commands
//! ([`scan`]), following `cd` to a literal directory and `git -C`, and a
//! refusal is the call's error, so the results are the same on each. After a
//! `git stash` or `git commit` in the same script the scan does not judge the
//! working tree (the script saved it first). On the built-in shell every git
//! program a script starts is judged again as it starts, from its real
//! arguments, directory and environment ([`admit`]): what the text hid (a
//! variable, a computed `cd`, `eval`, a saving command that saved nothing)
//! fails that command with the same refusal.
//!
//! Each refusal and each override is counted through the fire-and-forget
//! `git_guard.fact` host request (`kernel::git_guard_runs`).

use std::ffi::OsString;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::atomic::{AtomicU32, Ordering};
use std::time::Duration;

use anyhow::{anyhow, bail};
use serde_json::json;

use super::{job, Session};
use crate::kernel::git_guard_runs::GitGuardOutcome;
use crate::kernel::shared::{HostHandlerFn, HostRequestPayload};

/// How often a git probe is checked for its end and for a stop.
const POLL: Duration = Duration::from_millis(10);
/// Where snapshots are pinned, so `git gc` keeps them.
const SNAPSHOT_REFS: &str = "refs/prime-agent/snapshots";
/// The branches a forced push is refused for, beside the remote's default.
const SHARED_BRANCHES: [&str; 2] = ["main", "master"];

/// Whether the `bash` call passed `#:allow-destructive #t`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Guard {
    Armed,
    Overridden,
}

/// What a git command can destroy, as its arguments say.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Effect {
    /// Uncommitted changes to tracked files.
    DiscardsChanges,
    /// Untracked files.
    RemovesUntracked,
    /// These branches, with any commits not on `HEAD`.
    DeletesBranches(Vec<String>),
    /// One stash entry (`drop`), or all of them (`clear`).
    DropsStash(StashDrop),
    /// These branches of `remote` (`HEAD`: the current branch) are rewritten
    /// or deleted.
    ForcePush {
        remote: Option<String>,
        branches: Vec<String>,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum StashDrop {
    One,
    All,
}

/// What one git invocation is, for the guard.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Kind {
    Destructive(Effect),
    /// `git stash` (push) or `git commit`: the tree's changes are kept.
    Saves,
    Other,
}

/// What a guarded command would lose.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Loss {
    Changes(usize),
    Untracked(usize),
    BranchCommits { branch: String, commits: usize },
    Stash(usize),
    SharedBranch { remote: String, branch: String },
}

/// One guarded git invocation, and where it runs.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Found {
    dir: PathBuf,
    shown: String,
    effect: Effect,
}

/// Whether `word` is an option cluster (`-fdx`) holding `letter`.
fn short(word: &str, letter: char) -> bool {
    word.len() > 1 && word.starts_with('-') && !word.starts_with("--") && word.contains(letter)
}

/// What `args` (a git command line without the program) does, and the
/// directory its `-C` options name.
fn classify(args: &[String]) -> (Option<PathBuf>, Kind) {
    let mut dir: Option<PathBuf> = None;
    let mut at = 0;
    while let Some(arg) = args.get(at) {
        match arg.as_str() {
            "-C" => {
                if let Some(next) = args.get(at + 1) {
                    dir = Some(dir.map_or_else(|| PathBuf::from(next), |dir| dir.join(next)));
                }
                at += 2;
            }
            "-c" | "--git-dir" | "--work-tree" | "--namespace" | "--config-env" => at += 2,
            option if option.starts_with('-') => at += 1,
            _ => break,
        }
    }
    let Some(subcommand) = args.get(at) else {
        return (dir, Kind::Other);
    };
    let rest = &args[at + 1..];
    let has = |options: &[&str]| rest.iter().any(|arg| options.contains(&arg.as_str()));
    let clustered = |letter: char| rest.iter().any(|arg| short(arg, letter));
    let positional: Vec<String> = rest
        .iter()
        .filter(|arg| !arg.starts_with('-'))
        .cloned()
        .collect();
    let kind = match subcommand.as_str() {
        "reset" if has(&["--hard"]) => Kind::Destructive(Effect::DiscardsChanges),
        "checkout"
            if has(&["--force", "."])
                || clustered('f')
                || rest
                    .iter()
                    .position(|arg| arg == "--")
                    .is_some_and(|split| split + 1 < rest.len()) =>
        {
            Kind::Destructive(Effect::DiscardsChanges)
        }
        "switch" if has(&["--force", "--discard-changes"]) || clustered('f') => {
            Kind::Destructive(Effect::DiscardsChanges)
        }
        "restore"
            if !(has(&["--staged"]) || clustered('S'))
                || has(&["--worktree"])
                || clustered('W') =>
        {
            Kind::Destructive(Effect::DiscardsChanges)
        }
        "clean"
            if (has(&["--force"]) || clustered('f'))
                && !(has(&["--dry-run", "--interactive"]) || clustered('n') || clustered('i')) =>
        {
            Kind::Destructive(Effect::RemovesUntracked)
        }
        "branch"
            if (clustered('D')
                || ((has(&["--delete"]) || clustered('d'))
                    && (has(&["--force"]) || clustered('f'))))
                && !positional.is_empty() =>
        {
            Kind::Destructive(Effect::DeletesBranches(positional))
        }
        "stash" => match rest.first().map(String::as_str) {
            Some("drop") => Kind::Destructive(Effect::DropsStash(StashDrop::One)),
            Some("clear") => Kind::Destructive(Effect::DropsStash(StashDrop::All)),
            Some("push" | "save") | None => Kind::Saves,
            Some(option) if option.starts_with('-') => Kind::Saves,
            Some(_) => Kind::Other,
        },
        "commit" => Kind::Saves,
        "rebase"
            if !has(&[
                "--continue",
                "--abort",
                "--skip",
                "--quit",
                "--edit-todo",
                "--show-current-patch",
            ]) =>
        {
            Kind::Destructive(Effect::DiscardsChanges)
        }
        "push" => {
            let (mut forced, mut deleting) = (false, false);
            let mut words = Vec::new();
            let mut at = 0;
            while let Some(arg) = rest.get(at) {
                match arg.as_str() {
                    "--force" | "--mirror" => forced = true,
                    "--delete" => deleting = true,
                    // Options whose value is the next word.
                    "-o" | "--push-option" | "--repo" | "--receive-pack" | "--exec" => at += 1,
                    lease if lease.starts_with("--force-with-lease") => forced = true,
                    option if option.starts_with("--") => {}
                    option if option.starts_with('-') && option.len() > 1 => {
                        forced |= short(option, 'f');
                        deleting |= short(option, 'd');
                    }
                    _ => words.push(arg.clone()),
                }
                at += 1;
            }
            let refspecs = words.get(1..).unwrap_or_default();
            let mut branches: Vec<String> = refspecs
                .iter()
                .filter_map(|refspec| {
                    let plus = refspec.starts_with('+');
                    let refspec = refspec.trim_start_matches('+');
                    let (source, target) = refspec.split_once(':').unwrap_or((refspec, refspec));
                    (forced || deleting || plus || source.is_empty())
                        .then(|| target.trim_start_matches("refs/heads/").to_string())
                })
                .collect();
            if refspecs.is_empty() && forced {
                branches.push("HEAD".to_string());
            }
            if branches.is_empty() {
                Kind::Other
            } else {
                Kind::Destructive(Effect::ForcePush {
                    remote: words.first().cloned(),
                    branches,
                })
            }
        }
        _ => Kind::Other,
    };
    (dir, kind)
}

/// `program`'s name without its directory or `.exe`, as a command names it.
fn program_name(program: &str) -> String {
    let name = Path::new(program)
        .file_name()
        .map_or_else(
            || program.to_string(),
            |name| name.to_string_lossy().into_owned(),
        )
        .to_ascii_lowercase();
    name.strip_suffix(".exe")
        .map_or_else(|| name.clone(), str::to_string)
}

/// The guarded git commands `script`'s text names, each with the directory
/// it runs in as far as the text says (`cwd`, then each literal `cd` and
/// `git -C`).
///
/// The text is split into simple commands: quotes and escapes are read;
/// `;`, `&`, `|`, newlines, parentheses, backquotes and `$(` end a command;
/// `#` starts a comment. Expansions are left as written. Keywords,
/// assignments and the wrappers that run the command after them (`sudo`,
/// `env`, `command`, ...) are passed over.
fn scan(script: &str, cwd: &Path) -> Vec<Found> {
    let mut commands: Vec<Vec<String>> = Vec::new();
    let mut words: Vec<String> = Vec::new();
    let mut word = String::new();
    let mut in_word = false;
    let end_word = |words: &mut Vec<String>, word: &mut String, in_word: &mut bool| {
        if *in_word {
            words.push(std::mem::take(word));
            *in_word = false;
        }
    };
    let mut chars = script.chars().peekable();
    while let Some(letter) = chars.next() {
        match letter {
            '\'' => {
                in_word = true;
                for quoted in chars.by_ref() {
                    if quoted == '\'' {
                        break;
                    }
                    word.push(quoted);
                }
            }
            '"' => {
                in_word = true;
                while let Some(quoted) = chars.next() {
                    match quoted {
                        '"' => break,
                        '\\' => word.extend(chars.next()),
                        quoted => word.push(quoted),
                    }
                }
            }
            '\\' => {
                in_word = true;
                word.extend(chars.next().filter(|escaped| *escaped != '\n'));
            }
            '#' if !in_word => {
                for skipped in chars.by_ref() {
                    if skipped == '\n' {
                        break;
                    }
                }
                end_word(&mut words, &mut word, &mut in_word);
                commands.push(std::mem::take(&mut words));
            }
            ';' | '&' | '|' | '\n' | '(' | ')' | '`' => {
                end_word(&mut words, &mut word, &mut in_word);
                commands.push(std::mem::take(&mut words));
            }
            '$' if chars.peek() == Some(&'(') => {
                chars.next();
                end_word(&mut words, &mut word, &mut in_word);
                commands.push(std::mem::take(&mut words));
            }
            space if space.is_whitespace() => end_word(&mut words, &mut word, &mut in_word),
            letter => {
                in_word = true;
                word.push(letter);
            }
        }
    }
    end_word(&mut words, &mut word, &mut in_word);
    commands.push(words);

    let assignment = |word: &str| {
        word.split_once('=').is_some_and(|(name, _)| {
            !name.is_empty()
                && name
                    .chars()
                    .all(|letter| letter.is_alphanumeric() || letter == '_')
        })
    };
    let mut dir = cwd.to_path_buf();
    let mut saved = false;
    let mut found = Vec::new();
    for words in commands {
        let mut rest = &words[..];
        while let Some(first) = rest.first() {
            let passed_over = assignment(first)
                || matches!(
                    first.as_str(),
                    "if" | "then"
                        | "else"
                        | "elif"
                        | "do"
                        | "while"
                        | "until"
                        | "!"
                        | "{"
                        | "time"
                        | "sudo"
                        | "command"
                        | "exec"
                        | "env"
                        | "nohup"
                        | "nice"
                )
                || (first.starts_with('-') && first.len() > 1);
            if !passed_over {
                break;
            }
            rest = &rest[1..];
        }
        let Some(program) = rest.first() else {
            continue;
        };
        match program_name(program).as_str() {
            "cd" => {
                if let Some(target) = rest
                    .get(1)
                    .filter(|target| !target.contains(['$', '~', '`']) && *target != "-")
                {
                    dir = dir.join(target);
                }
            }
            "git" => match classify(&rest[1..]) {
                (_, Kind::Saves) => saved = true,
                (_, Kind::Destructive(Effect::DiscardsChanges | Effect::RemovesUntracked))
                    if saved => {}
                (at, Kind::Destructive(effect)) => found.push(Found {
                    dir: at.map_or_else(|| dir.clone(), |at| dir.join(at)),
                    shown: rest.join(" "),
                    effect,
                }),
                (_, Kind::Other) => {}
            },
            _ => {}
        }
    }
    found
}

/// The environment a git probe runs with.
enum Env {
    /// The session's, with these on top.
    Session(Vec<(String, String)>),
    /// Exactly these: what the built-in shell composed for the command.
    Exactly(Vec<(OsString, OsString)>),
}

/// Where a guarded command's count goes (adoption telemetry).
type Counter<'a> = Option<(&'a HostHandlerFn, &'a tokio::runtime::Handle)>;

/// How the guard runs git: the program, its environment, and what stops it.
struct Git<'a> {
    program: OsString,
    env: Env,
    stopped: &'a dyn Fn() -> bool,
}

impl Git<'_> {
    /// Run `git args` in `dir` (with `index` as its index when given) and
    /// return what it printed, or `None` when it failed or could not start.
    ///
    /// # Errors
    ///
    /// The cell or the script was stopped: the probe was killed.
    fn run(
        &self,
        dir: &Path,
        args: &[&str],
        index: Option<&Path>,
    ) -> anyhow::Result<Option<String>> {
        let mut command = pa_types::session_scope::std_command(&self.program);
        match &self.env {
            Env::Session(extra) => {
                command.envs(extra.iter().map(|(name, value)| (name, value)));
            }
            Env::Exactly(vars) => {
                command
                    .env_clear()
                    .envs(vars.iter().map(|(name, value)| (name, value)));
            }
        }
        command
            .current_dir(dir)
            .args(args)
            .env("GIT_TERMINAL_PROMPT", "0")
            .env("GIT_OPTIONAL_LOCKS", "0")
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null());
        if let Some(index) = index {
            command.env("GIT_INDEX_FILE", index);
        }
        crate::platform::set_no_window(&mut command);
        let Ok(mut child) = command.spawn() else {
            return Ok(None);
        };
        // Read on its own thread: a long listing must not fill the pipe
        // while this one waits for the exit.
        let reader = child.stdout.take().map(|mut stdout| {
            std::thread::spawn(move || {
                let mut text = String::new();
                // A read cut short keeps what was read: the probe's verdict
                // then rests on its exit status.
                let _ = stdout.read_to_string(&mut text);
                text
            })
        });
        loop {
            if let Some(status) = child.try_wait()? {
                let text = reader.map_or_default(|reader| reader.join().unwrap_or_default());
                return Ok(status.success().then_some(text));
            }
            if (self.stopped)() {
                // A probe that ended meanwhile needs no kill.
                let _ = child.kill();
                let _ = child.wait();
                bail!("the command was stopped while its git state was checked");
            }
            std::thread::sleep(POLL);
        }
    }

    /// The lines `git args` printed, or none when it failed.
    fn lines(&self, dir: &Path, args: &[&str]) -> anyhow::Result<Vec<String>> {
        Ok(self
            .run(dir, args, /*index*/ None)?
            .map_or_default(|text| text.lines().map(str::to_string).collect()))
    }

    /// The one value `git args` printed.
    fn value(&self, dir: &Path, args: &[&str]) -> anyhow::Result<Option<String>> {
        Ok(self
            .run(dir, args, /*index*/ None)?
            .map(|text| text.trim().to_string())
            .filter(|text| !text.is_empty()))
    }

    /// Pin `object` under a new snapshot ref in `dir`, and return the ref.
    fn pin(&self, dir: &Path, object: &str) -> anyhow::Result<String> {
        static NEXT: AtomicU32 = AtomicU32::new(0);
        let stamp = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |since| since.as_millis());
        let name = format!(
            "{SNAPSHOT_REFS}/{stamp}-{}",
            NEXT.fetch_add(1, Ordering::Relaxed)
        );
        self.run(dir, &["update-ref", &name, object], /*index*/ None)?
            .ok_or_else(|| anyhow!("git update-ref {name} failed"))?;
        Ok(name)
    }

    /// What `found` would lose, if anything.
    fn loss(&self, found: &Found) -> anyhow::Result<Option<Loss>> {
        let dir = &found.dir;
        let count = |args: &[&str], untracked: bool| -> anyhow::Result<usize> {
            Ok(self
                .lines(dir, args)?
                .iter()
                .filter(|line| line.starts_with("??") == untracked)
                .count())
        };
        Ok(match &found.effect {
            Effect::DiscardsChanges => Some(count(
                &["status", "--porcelain", "--untracked-files=no"],
                false,
            )?)
            .filter(|count| *count > 0)
            .map(Loss::Changes),
            Effect::RemovesUntracked => Some(count(
                &["status", "--porcelain", "--untracked-files=normal"],
                true,
            )?)
            .filter(|count| *count > 0)
            .map(Loss::Untracked),
            Effect::DeletesBranches(branches) => {
                let mut loss = None;
                for branch in branches {
                    let range = format!("HEAD..refs/heads/{branch}");
                    let commits = self
                        .value(dir, &["rev-list", "--count", &range])?
                        .and_then(|count| count.parse().ok())
                        .unwrap_or(0);
                    if commits > 0 {
                        loss = Some(Loss::BranchCommits {
                            branch: branch.clone(),
                            commits,
                        });
                        break;
                    }
                }
                loss
            }
            Effect::DropsStash(drop) => {
                let entries = self.lines(dir, &["stash", "list"])?.len();
                (entries > 0).then_some(Loss::Stash(match drop {
                    StashDrop::One => 1,
                    StashDrop::All => entries,
                }))
            }
            Effect::ForcePush { remote, branches } => {
                let current = self.value(dir, &["symbolic-ref", "--quiet", "--short", "HEAD"])?;
                let remote = match (remote, &current) {
                    (Some(remote), _) => remote.clone(),
                    (None, Some(current)) => self
                        .value(
                            dir,
                            &["config", "--get", &format!("branch.{current}.remote")],
                        )?
                        .unwrap_or_else(|| "origin".to_string()),
                    (None, None) => "origin".to_string(),
                };
                let default = self
                    .value(
                        dir,
                        &[
                            "symbolic-ref",
                            "--quiet",
                            "--short",
                            &format!("refs/remotes/{remote}/HEAD"),
                        ],
                    )?
                    .map(|default| {
                        default
                            .strip_prefix(&format!("{remote}/"))
                            .map_or_else(|| default.clone(), str::to_string)
                    });
                branches
                    .iter()
                    .filter_map(|branch| match branch.as_str() {
                        "HEAD" => current.clone(),
                        branch => Some(branch.to_string()),
                    })
                    .find(|branch| {
                        SHARED_BRANCHES.contains(&branch.as_str())
                            || default.as_deref() == Some(branch.as_str())
                    })
                    .map(|branch| Loss::SharedBranch {
                        remote: remote.clone(),
                        branch,
                    })
            }
        })
    }

    /// Judge `found`: under an armed `guard` a command that would lose work
    /// is refused; under an overridden one what it would lose is saved
    /// first, and the returned note says how to get it back. Each refusal and
    /// override is counted on `counter`.
    ///
    /// # Errors
    ///
    /// The refusal; a snapshot that could not be saved; a stopped probe.
    fn judge(
        &self,
        found: &Found,
        guard: Guard,
        counter: Counter<'_>,
    ) -> anyhow::Result<Option<String>> {
        let Some(loss) = self.loss(found)? else {
            return Ok(None);
        };
        let tally = |outcome: GitGuardOutcome| {
            // Adoption telemetry: nothing waits for it, and a count the host
            // refuses changes nothing here.
            if let Some((handler, runtime)) = counter {
                let reply = handler(HostRequestPayload {
                    data: json!({ "outcome": outcome.wire() }),
                });
                runtime.spawn(async move {
                    let _ = reply.await;
                });
            }
        };
        let dir = &found.dir;
        let plural = |count: usize, one: &str, many: &str| {
            if count == 1 {
                format!("1 {one}")
            } else {
                format!("{count} {many}")
            }
        };
        if guard == Guard::Armed {
            tally(GitGuardOutcome::Refused);
            let (damage, advice) = match &loss {
                Loss::Changes(count) => (
                    format!(
                        "discard {}",
                        plural(*count, "file with uncommitted changes", "files with uncommitted changes")
                    ),
                    "Commit or stash them first (git stash push)",
                ),
                Loss::Untracked(count) => (
                    format!(
                        "delete {}",
                        plural(*count, "untracked file or directory", "untracked files or directories")
                    ),
                    "Commit or move them first (git clean -n lists them; git stash push -u keeps them)",
                ),
                Loss::BranchCommits { branch, commits } => (
                    format!(
                        "lose {} only branch {branch} holds (not on HEAD)",
                        plural(*commits, "commit", "commits")
                    ),
                    "Merge the branch first, or keep it",
                ),
                Loss::Stash(count) => (
                    format!("drop {}", plural(*count, "stash entry", "stash entries")),
                    "Apply the entries you need first (git stash list)",
                ),
                Loss::SharedBranch { remote, branch } => (
                    format!("rewrite the shared branch {branch} on {remote}"),
                    "Push to a branch of your own instead, or ask the user first",
                ),
            };
            bail!(
                "refused `{}`: it would {damage} in {}. {advice}, or pass \
                 #:allow-destructive #t to bash to run it anyway (a snapshot of what it \
                 destroys is saved first)",
                found.shown,
                dir.display()
            );
        }
        let recovery = match &loss {
            Loss::Changes(_) | Loss::Untracked(_) => {
                // The working tree as a tree object, written through a
                // scratch copy of the index so the real one is untouched.
                let git_dir = PathBuf::from(
                    self.value(dir, &["rev-parse", "--absolute-git-dir"])?
                        .ok_or_else(|| anyhow!("no git directory"))?,
                );
                let scratch = git_dir.join(format!(
                    "prime-agent-snapshot-{}.index",
                    uuid::Uuid::new_v4().simple()
                ));
                // A repository without an index yet starts from an empty one.
                let _ = std::fs::copy(git_dir.join("index"), &scratch);
                let tree = self
                    .run(dir, &["add", "--all", "--", "."], Some(&scratch))
                    .and_then(|added| {
                        added.ok_or_else(|| anyhow!("git add --all failed"))?;
                        self.run(dir, &["write-tree"], Some(&scratch))
                    });
                // The scratch index is the guard's own: nothing else reads it.
                let _ = std::fs::remove_file(&scratch);
                let tree = tree?
                    .map(|tree| tree.trim().to_string())
                    .ok_or_else(|| anyhow!("git write-tree failed"))?;
                let pinned = self.pin(dir, &tree)?;
                format!(
                    "the working tree (tracked and untracked files) was saved as {pinned}; \
                     bring it back with: git restore --source={tree} --worktree -- ."
                )
            }
            Loss::BranchCommits { branch, .. } => {
                let tip = self
                    .value(
                        dir,
                        &["rev-parse", "--verify", &format!("refs/heads/{branch}")],
                    )?
                    .ok_or_else(|| anyhow!("branch {branch} has no commit"))?;
                let pinned = self.pin(dir, &tip)?;
                format!(
                    "branch {branch} was at {tip}, saved as {pinned}; bring it back with: \
                     git branch {branch} {tip}"
                )
            }
            Loss::Stash(_) => {
                let mut restores = Vec::new();
                for entry in self.lines(dir, &["stash", "list", "--format=%H"])? {
                    self.pin(dir, &entry)?;
                    restores.push(format!("git stash store -m restored {entry}"));
                }
                format!(
                    "the stash entries were saved under {SNAPSHOT_REFS}; bring one back with \
                     one of: {}",
                    restores.join("; ")
                )
            }
            Loss::SharedBranch { remote, branch } => {
                let seen = self.value(
                    dir,
                    &[
                        "rev-parse",
                        "--verify",
                        "--quiet",
                        &format!("refs/remotes/{remote}/{branch}"),
                    ],
                )?;
                match seen {
                    Some(tip) => {
                        let pinned = self.pin(dir, &tip)?;
                        format!(
                            "{remote}/{branch} was last fetched at {tip}, saved as {pinned}; \
                             bring it back with: git push --force {remote} \
                             {tip}:refs/heads/{branch}"
                        )
                    }
                    None => format!(
                        "no fetched copy of {remote}/{branch} was found to save (fetch first to \
                         keep one)"
                    ),
                }
            }
        };
        tally(GitGuardOutcome::Overridden);
        Ok(Some(format!(
            "git guard: `{}` ran under #:allow-destructive; {recovery}",
            found.shown
        )))
    }
}

/// Judge `script` before it starts: refuse it when a git command its text
/// names would lose work, or, under [`Guard::Overridden`], save a snapshot
/// first and return what the cell prints about it.
///
/// # Errors
///
/// The refusal; a snapshot that could not be saved; a stopped cell.
pub(super) fn check(
    session: &Session,
    script: &str,
    guard: Guard,
) -> anyhow::Result<Option<String>> {
    let found = scan(script, &session.cwd);
    if found.is_empty() {
        return Ok(None);
    }
    let cell = crate::kernel::scheme::cell::current().map(|cell| cell.signal());
    let stopped = || {
        session.killed.is_cancelled()
            || cell
                .as_ref()
                .is_some_and(tokio_util::sync::CancellationToken::is_cancelled)
    };
    let git = Git {
        program: OsString::from("git"),
        env: Env::Session(job::child_env(&session.host.settings.env)),
        stopped: &stopped,
    };
    let counter = session
        .host
        .handlers
        .get("git_guard.fact")
        .map(|handler| (handler, &session.runtime));
    let mut notes = Vec::new();
    for found in &found {
        notes.extend(
            git.judge(found, guard, counter)
                .map_err(|error| match guard {
                    Guard::Armed => error,
                    Guard::Overridden => anyhow!(
                        "refused `{}`: the snapshot #:allow-destructive saves first could not \
                 be saved: {error:#}",
                        found.shown
                    ),
                })?,
        );
    }
    Ok((!notes.is_empty()).then(|| notes.join("\n")))
}

/// The built-in shell's own look at a program a script is about to start
/// under an armed guard: a git command that would lose work is refused with
/// the words [`check`] uses, judged on its real arguments, directory and
/// environment. (Under `#:allow-destructive`, [`check`] already saved what
/// the script's text showed.)
///
/// # Errors
///
/// The refusal, or the script's stop while git was asked.
pub(super) fn admit(
    command: &std::process::Command,
    stopped: &dyn Fn() -> bool,
    counter: Counter<'_>,
) -> std::io::Result<()> {
    if program_name(&command.get_program().to_string_lossy()) != "git" {
        return Ok(());
    }
    let args: Vec<String> = command
        .get_args()
        .map(|arg| arg.to_string_lossy().into_owned())
        .collect();
    let (at, Kind::Destructive(effect)) = classify(&args) else {
        return Ok(());
    };
    let Some(cwd) = command.get_current_dir() else {
        return Ok(());
    };
    let found = Found {
        dir: at.map_or_else(|| cwd.to_path_buf(), |at| cwd.join(at)),
        shown: std::iter::once("git".to_string())
            .chain(args)
            .collect::<Vec<_>>()
            .join(" "),
        effect,
    };
    let git = Git {
        program: command.get_program().to_os_string(),
        env: Env::Exactly(
            command
                .get_envs()
                .filter_map(|(name, value)| Some((name.to_os_string(), value?.to_os_string())))
                .collect(),
        ),
        stopped,
    };
    git.judge(&found, Guard::Armed, counter)
        .map(drop)
        .map_err(|error| {
            std::io::Error::new(std::io::ErrorKind::PermissionDenied, format!("{error:#}"))
        })
}

#[cfg(test)]
#[path = "bash_git_guard/tests.rs"]
mod tests;
