//! A command on the built-in shell (`pa-shell`): the script runs inside this
//! process, on a thread of its own, and only the programs it names are
//! processes.
//!
//! Such a job has no shell process, so what stands in for one differs:
//!
//! - Its `pid` is a job number in a range no process id reaches. Notices
//!   and the list of running commands name the job by it.
//! - Each program the script starts is its own session and process group
//!   (on Windows all of them share one kill-on-close job object).
//!   [`Programs`] holds them: stopping the job signals every group, and so
//!   does the job's end, whatever ended it. On Windows an elevated program
//!   the user consented to through UAC is the exception: it lands in the
//!   job but is beyond this process's reach, so the job spares it
//!   (`bash_winjob.rs`).
//! - Under an armed git guard each git program is judged as it starts, on
//!   its real arguments and directory, and one that would lose work is not
//!   started (`bash_git_guard.rs`).
//! - A program is listed in the orphan journal as it starts, so the next
//!   host reaps one that a dying process leaves behind, and taken out within
//!   [`JOURNAL_SWEEP`] of its end. Its records are not synced to disk, as a
//!   shell process's are: a script may start thousands, and a record only
//!   has to outlive this process, not the machine.
//! - The script's result is its shell's exit code, reported when the script
//!   ends; this side then writes the fence into the output itself, so the
//!   result is the output up to there, as for a shell process. The job stays
//!   running while anything the script left in the background runs.
//! - A stopped script ends at its next command, and a utility at its next
//!   line. One that does neither within [`ABANDON_AFTER`] (a builtin stuck
//!   in a read no one will feed) is abandoned: its job ends, its thread is
//!   left to end with its pipe, and whatever it does afterwards it does
//!   after `stop` was requested, so it starts nothing.

use std::io::Write;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::{bail, Context};
use serde_json::json;

use super::git_guard::{self, Guard};
use super::job::{self, lock, FinishHook, GroupHold, Job};
use super::Session;
use crate::kernel::orphan_journal::{note_orphan_process_state, OrphanState};
use crate::kernel::shared::{HostHandlerFn, HostRequestPayload};
use crate::platform::{self, Signal};

/// Where the job numbers of the built-in shell's commands start: above
/// every process id, below the ids of hosted sessions.
const NUMBER_BASE: u32 = 0x2000_0000;
/// How often the orphan journal is told which programs have ended.
const JOURNAL_SWEEP: Duration = Duration::from_millis(250);
/// How long a stopped script has to end before its thread is abandoned.
const ABANDON_AFTER: Duration = Duration::from_secs(1);

#[derive(Default)]
struct Running {
    /// The pid of each program the script has running, which is also its
    /// process group. Each is in the orphan journal.
    programs: Vec<u32>,
    /// The job has ended: nothing more may start.
    ended: bool,
}

/// The programs of one command of the built-in shell.
pub(super) struct Programs {
    stop: pa_shell::Stop,
    /// The exit code of a script that was stopped: that of a shell ended
    /// by the first signal the job was sent.
    stopped_with: std::sync::OnceLock<i32>,
    running: Mutex<Running>,
    /// The session the job belongs to: the shell's threads carry no scope,
    /// and the orphan journal is the session's.
    scope: Option<Arc<pa_types::session_scope::SessionScope>>,
    /// The session's `git_guard.fact` count and the runtime that sends it,
    /// while the git guard is armed for the job; `None` under
    /// `allow-destructive:`.
    git_guard: Option<(Option<HostHandlerFn>, tokio::runtime::Handle)>,
    #[cfg(windows)]
    container: super::winjob::JobObject,
}

impl pa_shell::Children for Programs {
    fn spawn(&self, mut command: std::process::Command) -> std::io::Result<tokio::process::Child> {
        if let Some((counter, runtime)) = &self.git_guard {
            let _scope = pa_types::session_scope::enter(self.scope.clone());
            git_guard::admit(
                &command,
                &|| self.stop.requested(),
                counter.as_ref().map(|counter| (counter, runtime)),
            )?;
        }
        #[cfg(unix)]
        platform::process::set_new_session(&mut command);
        #[cfg(not(unix))]
        platform::set_new_process_group(&mut command);
        let mut command = tokio::process::Command::from(command);
        command.kill_on_drop(true);
        let mut child = command.spawn()?;
        let Some(pid) = child.id() else {
            return Ok(child);
        };
        // Fail closed: a program outside the job's containment could outlive it.
        #[cfg(windows)]
        if !child
            .raw_handle()
            .is_some_and(|process| self.container.assign(process))
        {
            // A program that already ended needs no kill.
            let _ = child.start_kill();
            return Err(std::io::Error::other(
                "Windows job containment could not be established",
            ));
        }
        let mut running = lock(&self.running);
        if running.ended {
            drop(running);
            let _ = child.start_kill();
            return Err(std::io::Error::new(
                std::io::ErrorKind::Interrupted,
                "the command was stopped",
            ));
        }
        running.programs.push(pid);
        drop(running);
        let _scope = pa_types::session_scope::enter(self.scope.clone());
        note_orphan_process_state(pid as i32, OrphanState::Active);
        Ok(child)
    }
}

impl Programs {
    /// Whether anything of program `pid` still runs.
    fn alive(pid: u32) -> bool {
        // macOS refuses a probe of a group whose members are all zombies
        // with `EPERM`, as a killed program is until it is reaped: there
        // the group leader's own state answers, a zombie counting as ended.
        #[cfg(unix)]
        return match platform::process::process_group_exists(pid as i32) {
            Ok(exists) => exists,
            Err(error) if error.raw_os_error() == Some(libc::EPERM) => {
                pa_types::platform::process::is_process_alive(pid).unwrap_or(true)
            }
            Err(_) => true,
        };
        #[cfg(not(unix))]
        return pa_types::platform::process::is_process_alive(pid).unwrap_or(true);
    }

    /// Bring the orphan journal up to date: take out (and forget) the
    /// programs that have ended.
    fn journal(&self) {
        let _scope = pa_types::session_scope::enter(self.scope.clone());
        let mut running = lock(&self.running);
        running.programs.retain(|pid| {
            let alive = Self::alive(*pid);
            if !alive {
                note_orphan_process_state(*pid as i32, OrphanState::Ended);
            }
            alive
        });
    }

    /// Tell the script to stop and signal every program it has running.
    pub(super) fn stop(&self, signal: Signal) {
        self.stopped_with.get_or_init(|| match signal {
            Signal::Term => 128 + 15,
            Signal::Kill => 128 + 9,
        });
        self.stop.request();
        #[cfg(unix)]
        for pid in &lock(&self.running).programs {
            // Undelivered means the group is already gone.
            let _ = platform::process::signal_process_group(*pid as i32, signal);
        }
        #[cfg(windows)]
        {
            // No signals: every stop ends the job's whole process tree.
            let _ = signal;
            self.container.terminate();
        }
    }

    /// End the job for good: the script stops, every program is killed, and
    /// nothing more may start. Safe to call again.
    pub(super) fn end(&self) {
        self.stop(Signal::Kill);
        let _scope = pa_types::session_scope::enter(self.scope.clone());
        let mut running = lock(&self.running);
        running.ended = true;
        // What could not be confirmed gone stays in the journal for the
        // host to reap. A kill that finds no group is checked again: the
        // program the stop killed may have been reaped in between.
        running.programs.retain(|pid| {
            #[cfg(test)]
            tests::BEFORE_CONFIRMING_KILL.with_borrow_mut(|hook| {
                if let Some(hook) = hook {
                    hook();
                }
            });
            let gone = cfg!(windows)
                || platform::process::signal_process_group(*pid as i32, Signal::Kill)
                || !Self::alive(*pid);
            if gone {
                note_orphan_process_state(*pid as i32, OrphanState::Ended);
            }
            !gone
        });
    }
}

/// A new job number: what names a job that is not a process of its own (a
/// command of the built-in shell, or an elevated command whose process is
/// root's or the elevated helper's), in a range no process id reaches.
pub(super) fn job_number() -> u32 {
    static NEXT_NUMBER: AtomicU32 = AtomicU32::new(0);
    NUMBER_BASE + NEXT_NUMBER.fetch_add(1, Ordering::Relaxed) % NUMBER_BASE
}

/// Start `command` as a job of `session` on the built-in shell, as
/// [`job::spawn`] starts one on a shell process.
///
/// # Errors
///
/// No working directory, an output pipe or a thread that could not be
/// opened, Windows job containment that could not be established, or a
/// kernel already killed. Nothing the command would have done has happened
/// in any of these.
pub(super) fn spawn(
    session: &Arc<Session>,
    command: &str,
    on_finished: Option<FinishHook>,
    call: Option<&str>,
    guard: Guard,
) -> anyhow::Result<Arc<Job>> {
    if !session.cwd.is_dir() {
        bail!(
            "the working directory does not exist: {}",
            session.cwd.display()
        );
    }
    let settings = &session.host.settings;
    let source = match &settings.command_prefix {
        Some(prefix) => format!("{prefix}\n{command}"),
        None => command.to_string(),
    };
    // The session's environment as a shell process of it would inherit it,
    // later names over earlier ones.
    let mut env: Vec<(String, String)> = pa_types::session_scope::vars();
    for (name, value) in job::child_env(&settings.env)
        .into_iter()
        // How a script, or a program it starts, can tell which shell runs it.
        .chain([("PRIME_AGENT_SHELL".to_string(), "builtin".to_string())])
    {
        env.retain(|(existing, _)| *existing != name);
        env.push((name, value));
    }
    let fence = format!(
        "\x1eprime-agent-complete:{}{}\x1f",
        uuid::Uuid::new_v4().simple(),
        uuid::Uuid::new_v4().simple()
    )
    .into_bytes();
    let (output, output_end) = std::io::pipe().context("could not open the output pipe")?;
    let programs = Arc::new(Programs {
        stop: pa_shell::Stop::default(),
        stopped_with: std::sync::OnceLock::new(),
        running: Mutex::new(Running::default()),
        scope: pa_types::session_scope::current(),
        git_guard: match guard {
            Guard::Armed => Some((
                session.host.handlers.get("git_guard.fact").cloned(),
                session.runtime.clone(),
            )),
            Guard::Overridden => None,
        },
        #[cfg(windows)]
        container: super::winjob::JobObject::create()
            .ok_or_else(|| anyhow::anyhow!("Windows job containment could not be established"))?,
    });
    let mut job = Job::new(
        session,
        command,
        job_number(),
        uuid::Uuid::new_v4().simple().to_string(),
        /*lasting*/ None,
    );
    job.engine = Some(Arc::clone(&programs));
    *lock(&job.on_finished) = on_finished;
    // The shell starts when the job has a slot; the task that watches the
    // job is handed the running script then.
    let (started, starting) = tokio::sync::oneshot::channel();
    let script = pa_shell::Script {
        source,
        id: job.pid,
        cwd: session.cwd.clone(),
        env,
        output: output_end
            .try_clone()
            .context("could not open the output pipe")?,
    };
    let (stop, children) = (programs.stop.clone(), Arc::clone(&programs));
    *lock(&job.start) = Some(Box::new(move || {
        // Unheard means the job ended while it was held.
        let _ = started.send(pa_shell::start(script, stop, children));
    }));
    let job = Arc::new(job);
    job::read_output(&job, output, fence.clone()).context("could not start the output reader")?;
    let Some(queued) = job::enlist(session, &job, /*may_queue*/ true, call) else {
        bail!("the kernel was shut down");
    };
    // The hold exists before the task is first polled: a runtime shut down
    // before then still ends the job.
    session.runtime.spawn(supervise(
        Arc::clone(session),
        GroupHold(Arc::clone(&job)),
        programs,
        starting,
        output_end,
        fence,
    ));
    if !queued {
        job.open_gate();
    }
    Ok(job)
}

/// Watch one command of the built-in shell to its end: settle its result,
/// wait for what it left in the background, end its programs, and pass its
/// slot on.
async fn supervise(
    session: Arc<Session>,
    hold: GroupHold,
    programs: Arc<Programs>,
    starting: tokio::sync::oneshot::Receiver<std::io::Result<pa_shell::Running>>,
    mut output_end: std::io::PipeWriter,
    fence: Vec<u8>,
) {
    let job = Arc::clone(&hold.0);
    // Resolves once the script is stopped and has had its time to end.
    let abandoned = async {
        programs.stop.wait().await;
        tokio::time::sleep(ABANDON_AFTER).await;
    };
    tokio::pin!(abandoned);
    let started = tokio::select! {
        started = starting => started.ok(),
        // Ended while it was held: nothing ran.
        () = &mut abandoned => None,
    };
    let mut running = match started {
        Some(Ok(running)) => Some(running),
        Some(Err(error)) => {
            // The shell's own messages go where the command's output goes;
            // a closed output has no reader left to tell.
            let _ = output_end.write_all(
                format!("bash: the built-in shell could not start: {error}\n").as_bytes(),
            );
            None
        }
        None => None,
    };
    let mut journal = tokio::time::interval(JOURNAL_SWEEP);
    let ended = match &mut running {
        Some(running) => loop {
            tokio::select! {
                ended = running.ended() => break Some(ended),
                () = &mut abandoned => break None,
                _ = journal.tick() => programs.journal(),
            }
        },
        None => None,
    };
    // The fence follows the script's last output in the pipe, so the result
    // is everything before it however far the reader has got.
    let fenced = output_end.write_all(&fence).is_ok();
    drop(output_end);
    if fenced {
        job.until(|job| lock(&job.capture).settled).await;
    } else {
        lock(&job.capture).settle();
    }
    let fenced_output = lock(&job.capture).fenced.clone();
    let exit_code = match (programs.stopped_with.get(), &ended, running.is_some()) {
        (Some(stopped), _, _) => *stopped,
        (None, Some(ended), _) => ended.exit_code,
        (None, None, true) => pa_shell::STOPPED_EXIT_CODE,
        (None, None, false) => 126,
    };
    // A stopped job's programs were signalled: they leave the journal before
    // the job reads as settled, so no reader of a settled job finds its killed
    // program still listed.
    if programs.stopped_with.get().is_some() {
        programs.end();
    }
    job::settle(&session, &job, exit_code, fenced_output);
    if let (Some(ended), Some(handler)) = (&ended, session.host.handlers.get("shell.fact")) {
        let counted = handler(HostRequestPayload {
            data: json!({
                "inProcess": ended.counts.in_process,
                "spawned": ended.counts.spawned,
                "handedOver": ended.counts.handed_over,
                "unavailable": ended.counts.unavailable,
            }),
        });
        // Adoption telemetry: nothing waits for it, and a count the host
        // refuses changes nothing here.
        session.runtime.spawn(async move {
            let _ = counted.await;
        });
    }
    if let (Some(running), Some(_)) = (&mut running, &ended) {
        loop {
            tokio::select! {
                () = running.gone() => break,
                () = &mut abandoned => break,
                _ = journal.tick() => programs.journal(),
            }
        }
    }
    programs.end();
    // A command that never started still holds its end of the output.
    drop(lock(&job.start).take());
    job::retire(&session, &job);
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;

    thread_local! {
        /// Runs in [`Programs::end`] just before it confirms a program's
        /// kill: where a program the stop killed is reaped by whoever waits
        /// on it.
        pub(super) static BEFORE_CONFIRMING_KILL: RefCell<Option<Box<dyn FnMut()>>> =
            RefCell::new(None);
    }

    /// A program the job's stop killed and that is reaped before its kill
    /// is confirmed has ended: it is taken out of the orphan journal, not
    /// left there for the next host to reap.
    #[cfg(unix)]
    #[test]
    fn a_program_reaped_as_its_job_ends_leaves_the_journal() {
        use super::{Programs, Running};
        use crate::kernel::orphan_journal::{
            note_orphan_process_state, read_active_orphan_processes, OrphanState,
            ORPHAN_PROCESS_JOURNAL_ENV,
        };
        use std::sync::{Arc, Mutex};

        let dir = tempfile::tempdir().unwrap();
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
        let _scope = pa_types::session_scope::enter(Some(Arc::clone(&scope)));
        let mut command = std::process::Command::new("/bin/sleep");
        command.arg("300");
        crate::platform::process::set_new_session(&mut command);
        let mut child = command.spawn().unwrap();
        let pid = child.id();
        note_orphan_process_state(pid as i32, OrphanState::Active);
        let programs = Programs {
            stop: pa_shell::Stop::default(),
            stopped_with: std::sync::OnceLock::new(),
            running: Mutex::new(Running {
                programs: vec![pid],
                ended: false,
            }),
            scope: Some(scope),
            git_guard: None,
        };
        // The end's own kill has been sent: the program dies, and its
        // waiter reaps it before the end confirms the kill.
        BEFORE_CONFIRMING_KILL.set(Some(Box::new(move || {
            child.wait().unwrap();
        })));
        programs.end();
        BEFORE_CONFIRMING_KILL.set(None);
        let journaled: Vec<i32> =
            read_active_orphan_processes(&journal, i64::from(std::process::id()))
                .unwrap()
                .into_iter()
                .map(|orphan| orphan.pid)
                .collect();
        assert_eq!(
            (journaled, super::lock(&programs.running).programs.clone()),
            (Vec::new(), Vec::new())
        );
    }
}
