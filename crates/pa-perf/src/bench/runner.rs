//! The scenario runner: pty harness, daemon lifecycle, per-run corpus
//! restore, and the scenario mechanics. Unix-only.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use anyhow::Context;

use crate::bench::{BenchCorpus, BenchOptions, BenchResult, RunOptions, Scenario, Series};
use crate::corpus::{self, AgentDb, CacheMode, CorpusOptions, Manifest, Profile};

use super::pty::PtyChild;

/// The cold-import pair (a launch with no agent database, timed to the boot
/// import's end).
mod cold_import;
/// The kernel scenarios (daemon wire, no TUI).
mod kernel;
/// The pristine agent database each launch starts from.
mod pristine_db;

/// The first paint's needle: the brand splash is the empty chat's header
/// (the corpus settings keep the TUI out of the first-run flow). Pinned
/// empirically against the real binary.
const FIRST_PAINT_NEEDLE: &[u8] = "▗▄▄█▀".as_bytes();

/// The ready needle: the tray's context pill ("tokens/window") — the first
/// content the chat surface can only paint once the daemon session is
/// attached (the window arrives in the attach snapshot). A fresh session has
/// no measured tokens yet, so its pill always starts "?/".
const READY_NEEDLE: &str = "?/";

const PAGE_UP: &[u8] = b"\x1b[5~";
/// Few enough pages to stay inside the attach tail (TUI-local scrolling).
const PAGES: usize = 20;
/// The product's default `tui.viewport.top` key (shift+alt+up).
const VIEWPORT_TOP: &[u8] = b"\x1b[1;4A";

const IDLE_WINDOW: Duration = Duration::from_secs(30);

/// One run's measurements (transcript-paging settles once per page).
#[derive(Debug, Default)]
struct Measured {
    settled: Vec<f64>,
    first_paint: Option<f64>,
    worst_gap: Option<f64>,
    wakeups: Option<u64>,
}

impl Measured {
    fn single(mark: Mark) -> Self {
        Self {
            settled: vec![mark.ms],
            worst_gap: Some(mark.gap_ms),
            ..Self::default()
        }
    }
}

/// A trigger -> mark interval and its longest no-output gap.
#[derive(Debug, Clone, Copy)]
struct Mark {
    ms: f64,
    gap_ms: f64,
}

impl Mark {
    fn since(child: &PtyChild, started: Instant) -> Self {
        Self {
            ms: millis(started.elapsed()),
            gap_ms: millis(child.longest_gap_since(started)),
        }
    }
}

fn millis(duration: Duration) -> f64 {
    duration.as_secs_f64() * 1000.0
}

/// One bench run's anchored paths.
struct RunCtx {
    binary: PathBuf,
    manifest: Manifest,
    /// The corpus's pre-imported agent database.
    agent_db: AgentDb,
    /// The live copy of it each launch starts from.
    db: pristine_db::PristineDb,
    corpus_root: PathBuf,
    project_dir: PathBuf,
    agent_dir: PathBuf,
    liveness: Duration,
}

impl RunCtx {
    /// The manifest's agent dir paths, from the corpus at `root`.
    fn load(binary: &Path, corpus_root: &Path, liveness: Duration) -> anyhow::Result<Self> {
        let manifest_path = corpus_root.join("corpus.json");
        let manifest: Manifest = serde_json::from_str(
            &std::fs::read_to_string(&manifest_path)
                .with_context(|| format!("read {}", manifest_path.display()))?,
        )
        .with_context(|| format!("parse {}", manifest_path.display()))?;
        let agent_db = manifest.agent_db.clone().with_context(|| {
            format!(
                "the corpus at {} has no pre-imported agent database: generate it again with `pa-perf corpus`",
                corpus_root.display()
            )
        })?;
        Ok(Self {
            db: pristine_db::PristineDb::new(&manifest.paths.agent_dir, &agent_db)?,
            agent_db,
            // Spawns run in the generated project directory. Resolve the
            // caller's path before changing cwd (including `make perf`).
            binary: pa_types::platform::canonicalize(binary)
                .with_context(|| format!("resolve benchmark binary {}", binary.display()))?,
            project_dir: manifest.paths.project_dir.clone(),
            agent_dir: manifest.paths.agent_dir.clone(),
            corpus_root: pa_types::platform::canonicalize(corpus_root)
                .with_context(|| format!("resolve corpus root {}", corpus_root.display()))?,
            manifest,
            liveness,
        })
    }
}

/// The socket the run's daemon listens on when it is given the run's
/// `socket`: the runtime daemon's `daemon2.sock` beside it.
fn listen_socket(socket: &Path) -> PathBuf {
    socket.with_file_name("daemon2.sock")
}

/// The child environment: hermetic (a clean env plus the isolation vars).
fn child_env(ctx: &RunCtx) -> Vec<(String, String)> {
    let mut env = vec![
        (
            "PRIME_AGENT_CODING_AGENT_DIR".to_string(),
            ctx.agent_dir.display().to_string(),
        ),
        ("DO_NOT_TRACK".to_string(), "1".to_string()),
        ("TERM".to_string(), "xterm-ghostty".to_string()),
        ("TERM_PROGRAM".to_string(), "ghostty".to_string()),
        // The runtime daemon by name: an earlier release's binary, benched
        // for a comparison, still reads the selection.
        ("PRIME_AGENT_RUNTIME_DAEMON".to_string(), "1".to_string()),
    ];
    // PI_PACKAGE_DIR carries the packaged runtime dir to the binary and its
    // workers (a release binary resolves prime-agent-runtime/ beside the
    // executable or through it); PATH/HOME/TMPDIR are the ambient basics.
    for carry in ["PATH", "HOME", "TMPDIR", "PI_PACKAGE_DIR"] {
        if let Some(value) = std::env::var_os(carry) {
            env.push((carry.to_string(), value.to_string_lossy().to_string()));
        }
    }
    env
}

// The single-scenario entry (`pa-perf bench`): one scenario over the given
// corpus — the debugging/investigation path.

/// Run one scenario `options.runs` times (plus one discarded warm-up), then
/// write the result JSON.
///
/// # Errors
///
/// Propagates spawn, needle-timeout, daemon, and IO failures.
pub(super) fn run(options: &BenchOptions) -> anyhow::Result<BenchResult> {
    anyhow::ensure!(options.runs > 0, "sampled runs must be positive");
    let ctx = RunCtx::load(
        &options.binary,
        &options.corpus,
        Duration::from_secs(options.liveness_secs),
    )?;
    let db = db_state(options.scenario);
    let runs = sample_runs(&ctx, options.runs, db, |index| match options.scenario {
        Scenario::FirstEval | Scenario::SubagentFirstEval | Scenario::WarmFirstEval => {
            launch_kernel(&ctx, options.scenario, index)
        }
        Scenario::ColdImport => Ok(cold_import::launch(&ctx, index)?.import),
        Scenario::ColdImportReady => Ok(cold_import::launch(&ctx, index)?.ready),
        Scenario::ColdStart
        | Scenario::ColdReady
        | Scenario::WarmStart
        | Scenario::WarmReady
        | Scenario::AgentsView
        | Scenario::AgentsViewWarm
        | Scenario::OpenSession
        | Scenario::SessionSwitch
        | Scenario::AtCompletion
        | Scenario::TranscriptPaging
        | Scenario::TranscriptTop
        | Scenario::IdleCost => Ok(launch(&ctx, options.scenario, index)?.0),
    })?;
    let result = build_result(&ctx, options.scenario, &runs);
    write_result(&result, &options.json)?;
    Ok(result)
}

/// Restore the manifest baseline (with the agent database `db` says) before
/// every standalone launch, including its discarded warm-up. The scenario
/// callback keeps this loop testable with filesystem mutations instead of
/// running the product.
fn sample_runs(
    ctx: &RunCtx,
    runs: usize,
    db: DbState,
    mut scenario: impl FnMut(usize) -> anyhow::Result<Measured>,
) -> anyhow::Result<Vec<Measured>> {
    let mut measured = Vec::with_capacity(runs);
    let total = runs + 1;
    for index in 0..total {
        let restored = restore(ctx, db)?;
        let started = Instant::now();
        let outcome = scenario(index);
        if index == 0 {
            outcome?;
            continue;
        }
        let run = outcome.context("a sampled run failed")?;
        println!(
            "run {index}/{runs}: {:.1?}ms (wall {:.1}s, restore {:.1}ms)",
            run.settled,
            started.elapsed().as_secs_f32(),
            millis(restored)
        );
        measured.push(run);
    }
    Ok(measured)
}

/// The ONE launch path: the pre-started daemon for warm-* scenarios, the
/// scenario's own resume target + first needle, the post-launch mechanics,
/// and the daemon teardown on every path. Both `run()` (single scenario)
/// and `run_suite()` call this.
fn launch(ctx: &RunCtx, scenario: Scenario, run: usize) -> anyhow::Result<(Measured, Launch)> {
    let socket = run_socket(ctx, run);
    std::fs::create_dir_all(socket.parent().expect("a socket dir"))?;
    let mut daemon = if matches!(
        scenario,
        Scenario::WarmStart | Scenario::WarmReady | Scenario::AgentsViewWarm | Scenario::IdleCost
    ) {
        // AgentsViewWarm pre-starts so both TUIs share the daemon the first
        // populate warms; the single-scenario path cannot express that (its
        // second launch would spawn a second daemon), so it runs the first
        // populate only and the sample is the suite's warm number. IdleCost
        // pre-starts so the daemon is an owned pid whose /proc it can read.
        Some(start_daemon(ctx, &socket, &[])?)
    } else {
        None
    };
    let daemon_pid = daemon.as_ref().map(|daemon| daemon.child.id() as i32);
    let outcome: anyhow::Result<(Measured, Launch)> = (|| {
        let mut launched = spawn_for_scenario(ctx, &socket, scenario, run)?;
        let sample = launch_scenario(ctx, &mut launched, scenario, daemon_pid)?;
        // The measured client must disconnect before daemon shutdown.
        // Keeping it alive while waiting for daemon exit can hold server
        // connection draining open or start the client's reconnect path.
        launched.child.finish();
        Ok((sample, launched))
    })();
    let stopped = stop_daemon(&socket);
    let exited = match &mut daemon {
        Some(daemon) => daemon.await_exit(),
        None => Ok(()),
    };
    let result = outcome?;
    stopped?;
    exited.with_context(|| format!("{scenario:?} run {run} daemon cleanup"))?;
    Ok(result)
}

/// The kernel scenarios' launch: an owned daemon, the wire mechanics, and
/// the same protocol shutdown + exit check as [`launch`].
fn launch_kernel(ctx: &RunCtx, scenario: Scenario, run: usize) -> anyhow::Result<Measured> {
    let socket = run_socket(ctx, run);
    std::fs::create_dir_all(socket.parent().expect("a socket dir"))?;
    let scripts = kernel::scripts(&socket, scenario, run)?;
    // The runtime daemon reads its sessions' faux script from its own environment.
    let env = vec![(
        "PRIME_AGENT_FAUX_SCRIPT".to_string(),
        scripts.daemon_script().to_string(),
    )];
    let mut daemon = start_daemon(ctx, &socket, &env)?;
    let outcome = kernel::measure(ctx, &socket, scenario, &scripts);
    let stopped = stop_daemon(&socket);
    let exited = daemon.await_exit();
    let measured = outcome.with_context(|| format!("{scenario:?} run {run}"))?;
    stopped?;
    exited.with_context(|| format!("{scenario:?} run {run} daemon cleanup"))?;
    Ok(measured)
}

// The whole-suite driver (`pa-perf run`): generates the cold and warm
// corpora and runs every scenario on the corpus state it needs.

/// Run the full scenario schedule on freshly generated corpora, writing one
/// result JSON per scenario under `<out>/results/`.
///
/// # Errors
///
/// Propagates corpus-generation, spawn, needle-timeout, daemon, and IO
/// failures.
pub(super) fn run_suite(options: &RunOptions) -> anyhow::Result<Vec<BenchResult>> {
    anyhow::ensure!(options.runs > 0, "sampled runs must be positive");
    let liveness = Duration::from_secs(options.liveness_secs);
    let knobs = || CorpusOptions {
        seed: options.seed,
        ..options.profile.defaults()
    };
    for (name, cache) in [("cold", CacheMode::Cold), ("warm", CacheMode::Warm)] {
        println!("=== generating the {name} corpus");
        let manifest = corpus::regenerate_for_suite(&CorpusOptions {
            out: options.out.join(format!("corpus-{name}")),
            cache,
            ..knobs()
        })?;
        // Once per corpus: the agent database a real agent dir holds after
        // its first boot, restored before every launch.
        println!("=== importing the {name} corpus's agent database");
        corpus::import(manifest, cache, &options.importer)?;
    }
    let cold_ctx = RunCtx::load(&options.binary, &options.out.join("corpus-cold"), liveness)?;
    let warm_ctx = RunCtx::load(&options.binary, &options.out.join("corpus-warm"), liveness)?;

    let mut samples: BTreeMap<Scenario, Vec<Measured>> = BTreeMap::new();
    // Each scenario's share of the suite's wall time (the CI budget).
    let mut wall: BTreeMap<Scenario, Duration> = BTreeMap::new();
    let total = options.runs + 1;
    for index in 0..total {
        let started = Instant::now();
        // The run's share spent putting the corpus back between launches.
        let mut restored = Duration::ZERO;
        // The schedule: cold scenarios on the cold corpus, warm-* on the
        // warm corpus, each from the pristine agent database but
        // cold-import's. The loops below run one scenario per launch; the
        // cold-start/cold-ready, cold-import/cold-import-ready (and warm-*)
        // pairs share one launch each.
        restored += restore(&cold_ctx, DbState::Imported)?;
        let (start, launched) = launch(&cold_ctx, Scenario::ColdStart, index)?;
        let ready = launched.ready.context("the cold launch never attached")?;
        push(&mut samples, index, Scenario::ColdStart, start);
        push(
            &mut samples,
            index,
            Scenario::ColdReady,
            Measured::single(ready),
        );
        let launched = Instant::now();
        restored += restore(&cold_ctx, DbState::NotImported)?;
        let pair = cold_import::launch(&cold_ctx, index)?;
        push(&mut samples, index, Scenario::ColdImport, pair.import);
        push(&mut samples, index, Scenario::ColdImportReady, pair.ready);
        *wall.entry(Scenario::ColdImport).or_default() += launched.elapsed();
        for scenario in [
            Scenario::AgentsView,
            Scenario::AgentsViewWarm,
            Scenario::OpenSession,
            Scenario::SessionSwitch,
            Scenario::AtCompletion,
            Scenario::TranscriptPaging,
            Scenario::TranscriptTop,
        ] {
            let launched = Instant::now();
            restored += restore(&cold_ctx, DbState::Imported)?;
            let (measured, _) = launch(&cold_ctx, scenario, index)?;
            push(&mut samples, index, scenario, measured);
            *wall.entry(scenario).or_default() += launched.elapsed();
        }
        // The kernel scenarios drive the daemon wire (no TUI); the cold
        // corpus only supplies the isolated agent dir and project cwd.
        for scenario in [
            Scenario::FirstEval,
            Scenario::SubagentFirstEval,
            Scenario::WarmFirstEval,
        ] {
            let launched = Instant::now();
            restored += restore(&cold_ctx, DbState::Imported)?;
            let measured = launch_kernel(&cold_ctx, scenario, index)?;
            push(&mut samples, index, scenario, measured);
            *wall.entry(scenario).or_default() += launched.elapsed();
        }
        restored += restore(&warm_ctx, DbState::Imported)?;
        let (start, launched) = launch(&warm_ctx, Scenario::WarmStart, index)?;
        let ready = launched.ready.context("the warm launch never attached")?;
        push(&mut samples, index, Scenario::WarmStart, start);
        push(
            &mut samples,
            index,
            Scenario::WarmReady,
            Measured::single(ready),
        );
        println!(
            "run {index}/{} complete ({:.1}s, {:.1}s of it restoring)",
            options.runs,
            started.elapsed().as_secs_f32(),
            restored.as_secs_f32()
        );
    }
    // One idle window per suite on one profile: an idle ready session's
    // cost is per process, not per corpus size, so one leg pays the window.
    if options.profile == Profile::Medium {
        if cfg!(target_os = "linux") {
            let launched = Instant::now();
            restore(&cold_ctx, DbState::Imported)?;
            let (measured, _) = launch(&cold_ctx, Scenario::IdleCost, total)?;
            samples.insert(Scenario::IdleCost, vec![measured]);
            wall.insert(Scenario::IdleCost, launched.elapsed());
        } else {
            println!("idle-cost skipped: it reads /proc (Linux-only)");
        }
    }
    println!(
        "agent database copies: {} cold, {} warm (every other launch kept its proven copy)",
        cold_ctx.db.copies(),
        warm_ctx.db.copies()
    );
    for (scenario, spent) in &wall {
        println!(
            "wall {}: {:.1}s",
            crate::report::key_of(*scenario),
            spent.as_secs_f32()
        );
    }

    let results_dir = options.out.join("results");
    std::fs::create_dir_all(&results_dir)?;
    let mut results = Vec::new();
    for (scenario, runs) in samples {
        let expected = if scenario == Scenario::IdleCost {
            1
        } else {
            options.runs
        };
        if runs.len() != expected {
            anyhow::bail!(
                "{scenario:?} collected {} runs, expected {expected}",
                runs.len(),
            );
        }
        let ctx = corpus_for(scenario, &cold_ctx, &warm_ctx);
        let result = build_result(ctx, scenario, &runs);
        let name = crate::report::key_of(scenario);
        // Per-profile unique names: the CI legs merge their artifacts into
        // one results dir, and same-named files would overwrite each other.
        let profile = crate::report::profile_key(options.profile);
        write_result(&result, &results_dir.join(format!("{profile}-{name}.json")))?;
        println!(
            "scenario={name} profile={} median={:.1}ms p95={:.1}ms",
            crate::report::profile_key(options.profile),
            result.median_ms,
            result.p95_ms
        );
        results.push(result);
    }
    Ok(results)
}

/// Keep result provenance paired with the corpus used by the schedule.
fn corpus_for<'a>(scenario: Scenario, cold: &'a RunCtx, warm: &'a RunCtx) -> &'a RunCtx {
    match scenario {
        Scenario::WarmStart | Scenario::WarmReady => warm,
        Scenario::ColdStart
        | Scenario::ColdReady
        | Scenario::AgentsView
        | Scenario::AgentsViewWarm
        | Scenario::OpenSession
        | Scenario::SessionSwitch
        | Scenario::AtCompletion
        | Scenario::TranscriptPaging
        | Scenario::TranscriptTop
        | Scenario::IdleCost
        | Scenario::FirstEval
        | Scenario::SubagentFirstEval
        | Scenario::WarmFirstEval
        | Scenario::ColdImport
        | Scenario::ColdImportReady => cold,
    }
}

/// Push a run unless this is the discarded warm-up run.
fn push(
    samples: &mut BTreeMap<Scenario, Vec<Measured>>,
    index: usize,
    scenario: Scenario,
    measured: Measured,
) {
    if index > 0 {
        samples.entry(scenario).or_default().push(measured);
    }
}

/// The resume target + first needle per scenario, then the spawn.
fn spawn_for_scenario(
    ctx: &RunCtx,
    socket: &Path,
    scenario: Scenario,
    run: usize,
) -> anyhow::Result<Launch> {
    let (resume, first_needle) = match scenario {
        Scenario::OpenSession | Scenario::TranscriptPaging | Scenario::TranscriptTop => (
            Some(ctx.manifest.markers.huge.file.clone()),
            ctx.manifest.markers.huge.needle.as_bytes().to_vec(),
        ),
        Scenario::SessionSwitch => (
            Some(ctx.manifest.markers.switch_a.file.clone()),
            ctx.manifest.markers.switch_a.needle.as_bytes().to_vec(),
        ),
        _ => (None, FIRST_PAINT_NEEDLE.to_vec()),
    };
    let dump = ctx
        .corpus_root
        .join("failed-streams")
        .join(format!("{}-run{run}.bin", crate::report::key_of(scenario)));
    let mut launch = Launch::spawn(ctx, socket, resume.as_deref(), &first_needle, dump)?;
    if matches!(
        scenario,
        Scenario::ColdStart
            | Scenario::WarmStart
            | Scenario::ColdReady
            | Scenario::WarmReady
            | Scenario::IdleCost
    ) {
        launch.wait_ready()?;
    }
    Ok(launch)
}

/// The scenario mechanics after the launch needle; a completed launch
/// never dumps its stream.
fn launch_scenario(
    ctx: &RunCtx,
    launch: &mut Launch,
    scenario: Scenario,
    daemon_pid: Option<i32>,
) -> anyhow::Result<Measured> {
    let measured = post_launch(ctx, launch, scenario, daemon_pid)?;
    launch.completed = true;
    Ok(measured)
}

/// The scenario mechanics after the launch needle.
fn post_launch(
    ctx: &RunCtx,
    launch: &mut Launch,
    scenario: Scenario,
    daemon_pid: Option<i32>,
) -> anyhow::Result<Measured> {
    match scenario {
        Scenario::ColdStart | Scenario::WarmStart | Scenario::OpenSession => {
            Ok(Measured::single(launch.first))
        }
        Scenario::AgentsView => agents_view_populate(ctx, &mut launch.child),
        Scenario::AgentsViewWarm => {
            // The first populate warms the daemon's in-process scan cache;
            // the second TUI measures the warm path on the same daemon.
            agents_view_populate(ctx, &mut launch.child)?;
            let socket = launch.socket.clone();
            let dump = ctx
                .corpus_root
                .join("failed-streams")
                .join("agents-view-warm-second.bin");
            let mut second = Launch::spawn(ctx, &socket, None, FIRST_PAINT_NEEDLE, dump)?;
            let measured = agents_view_populate(ctx, &mut second.child)?;
            second.completed = true;
            Ok(measured)
        }
        Scenario::SessionSwitch => switch_to_target_b(ctx, &mut launch.child),
        Scenario::AtCompletion => at_completion(ctx, &mut launch.child),
        Scenario::TranscriptPaging => transcript_paging(ctx, &mut launch.child),
        Scenario::TranscriptTop => transcript_top(ctx, &mut launch.child),
        Scenario::IdleCost => idle::measure(
            &mut launch.child,
            daemon_pid.expect("launch pre-starts the idle-cost daemon"),
        ),
        Scenario::ColdReady | Scenario::WarmReady => {
            Ok(Measured::single(launch.ready.unwrap_or(launch.first)))
        }
        Scenario::FirstEval | Scenario::SubagentFirstEval | Scenario::WarmFirstEval => {
            anyhow::bail!("{scenario:?} runs over the daemon wire (launch_kernel), not the TUI")
        }
        Scenario::ColdImport | Scenario::ColdImportReady => {
            anyhow::bail!("{scenario:?} runs its own launch (cold_import::launch)")
        }
    }
}

/// One TUI child plus its teardown: Drop finishes the child, so every path —
/// success, `?` bubbles, panics — cleans up.
struct Launch {
    child: PtyChild,
    socket: PathBuf,
    first: Mark,
    ready: Option<Mark>,
    spawned: Instant,
    liveness: Duration,
    /// Where the raw pty stream lands when the launch does NOT complete (the
    /// CI failure artifact for empty-tail debugging).
    stream_dump: Option<PathBuf>,
    completed: bool,
}

impl Launch {
    /// Spawn the TUI (fresh daemon when none listens on `socket`), wait the
    /// first needle (the brand-splash paint, or the resumed transcript's
    /// marker), and record exec -> needle.
    fn spawn(
        ctx: &RunCtx,
        socket: &Path,
        resume: Option<&Path>,
        first_needle: &[u8],
        stream_dump: PathBuf,
    ) -> anyhow::Result<Self> {
        let mut args = vec![
            "--daemon-socket".into(),
            socket.display().to_string().into(),
        ];
        if let Some(file) = resume {
            args.push("--resume".into());
            args.push(file.display().to_string().into());
        }
        let started = Instant::now();
        let child = PtyChild::spawn(
            &ctx.binary,
            &args,
            &child_env(ctx),
            &ctx.project_dir,
            120,
            36,
        )?;
        let what = if resume.is_some() {
            "the resumed transcript paint"
        } else {
            "the first paint"
        };
        let mut launch = Self {
            first: Mark {
                ms: 0.0,
                gap_ms: 0.0,
            },
            child,
            socket: socket.to_path_buf(),
            ready: None,
            spawned: started,
            liveness: ctx.liveness,
            stream_dump: Some(stream_dump),
            completed: false,
        };
        launch.child.wait_from(
            launch.child.mark(),
            first_needle,
            what,
            started + ctx.liveness,
        )?;
        launch.first = Mark::since(&launch.child, started);
        Ok(launch)
    }

    /// The ready metric: exec -> the tray's context pill, the first
    /// attach-only content on the chat surface.
    fn wait_ready(&mut self) -> anyhow::Result<()> {
        self.child.wait_screen_contains(
            READY_NEEDLE,
            "the attach pill",
            self.spawned + self.liveness,
        )?;
        self.ready = Some(Mark::since(&self.child, self.spawned));
        Ok(())
    }
}

impl Drop for Launch {
    fn drop(&mut self) {
        if !self.completed {
            if let Some(path) = &self.stream_dump {
                if let Some(parent) = path.parent() {
                    let _ = std::fs::create_dir_all(parent);
                }
                let _ = std::fs::write(path, &self.child.output);
            }
        }
        self.child.finish();
    }
}

/// The left-arrow opens the agents view; populate completes when the
/// roster settles (see [`roster_settled`]; the heading count repaints as
/// cell diffs, so the byte stream cannot see it — the screen model does).
/// The count includes the TUI's own fresh session (rendered as one more
/// inactive row).
fn agents_view_populate(ctx: &RunCtx, child: &mut PtyChild) -> anyhow::Result<Measured> {
    let started = Instant::now();
    child.write(b"\x1b[D")?;
    child.wait_screen("the first roster row", started + ctx.liveness, |screen| {
        roster_counts(screen).is_some_and(|(loaded, _)| loaded >= 1)
    })?;
    let first_paint = millis(started.elapsed());
    wait_roster(ctx, child, ctx.manifest.markers.roster_inactive + 1)?;
    Ok(Measured {
        first_paint: Some(first_paint),
        ..Measured::single(Mark::since(child, started))
    })
}

/// The agents view's roster accounting: the `Inactive (N)` heading counts
/// the loaded rows and the `M older sessions not loaded` footer the rest
/// (an unpaged roster has no footer). `None` while no roster is on screen.
fn roster_counts(screen: &str) -> Option<(usize, usize)> {
    let loaded = screen
        .split_once("Inactive (")
        .and_then(|(_, rest)| rest.split_once(')'))
        .and_then(|(number, _)| number.parse::<usize>().ok())?;
    let unloaded = screen
        .lines()
        .find_map(|line| {
            let (number, _) = line.trim_start().split_once(" older sessions not loaded")?;
            number.parse::<usize>().ok()
        })
        .unwrap_or(0);
    Some((loaded, unloaded))
}

/// The first catalog page is settled once the loaded and not-yet-loaded
/// counts account for every expected session.
fn roster_settled(screen: &str, expected: usize) -> bool {
    roster_counts(screen).is_some_and(|(loaded, unloaded)| loaded + unloaded == expected)
}

/// The agents-view search has applied `query`: the prompt echoes all of it
/// and the ranked picker lists one session row, the one naming `row`.
fn picker_filtered(screen: &str, query: &str, row: &str) -> bool {
    let echoed = screen
        .lines()
        .any(|line| line.trim().strip_prefix('>').map(str::trim) == Some(query));
    let mut rows = screen
        .lines()
        .filter(|line| line.trim_start().starts_with('•'));
    echoed && rows.next().is_some_and(|line| line.contains(row)) && rows.next().is_none()
}

fn wait_roster(ctx: &RunCtx, child: &mut PtyChild, expected: usize) -> anyhow::Result<Instant> {
    child.wait_screen(
        "the agents view roster",
        Instant::now() + ctx.liveness,
        |screen| roster_settled(screen, expected),
    )
}

/// From the opened session A: open the agents view, uniquely filter to
/// switch-b, and time enter -> B's transcript marker. The `zq` token in
/// switch-b's name matches no other row (no generated text carries the
/// letter z), so Enter always drills THE row. (No first-paint mark: the
/// agents view stays up until B's first chat frame, which already carries
/// the marker.)
fn switch_to_target_b(ctx: &RunCtx, child: &mut PtyChild) -> anyhow::Result<Measured> {
    child.write(b"\x1b[D")?;
    // Wait the settled roster before typing: keys racing the scan flood
    // were the CI-runner failure (the query echoed nothing). The resumed
    // session A renders as one IDLE row, so the settled roster counts the
    // remaining sessions.
    wait_roster(ctx, child, ctx.manifest.markers.roster_inactive - 1)?;
    let markers = &ctx.manifest.markers;
    child.write(markers.switch_query.as_bytes())?;
    // The picker is cell-diffed: a keystroke the TUI paints on its own can
    // leave switch-b's row on cells that already read "switch target ", so
    // the stream then carries only the changed tail. The screen model sees
    // the filtered picker whatever the frames were.
    child.wait_screen(
        "the switch-b picker row",
        Instant::now() + ctx.liveness,
        |screen| picker_filtered(screen, &markers.switch_query, &markers.switch_row),
    )?;
    let mark = child.mark();
    let started = Instant::now();
    child.write(b"\r")?;
    child.wait_from(
        mark,
        ctx.manifest.markers.switch_b.needle.as_bytes(),
        "the switch-b transcript",
        Instant::now() + ctx.liveness,
    )?;
    Ok(Measured::single(Mark::since(child, started)))
}

/// The `@` completion: the trigger is the `@` keystroke alone; the needle
/// is the first painted completion menu row (the menu lists the project
/// tree's entries — `src/` is a top-level dir of the generated project
/// that the pre-menu screen never contains).
fn at_completion(ctx: &RunCtx, child: &mut PtyChild) -> anyhow::Result<Measured> {
    let started = Instant::now();
    child.write(b"@")?;
    // The menu lists the project tree's entries — `src/` is a top-level
    // dir of the generated project that the pre-menu screen never contains
    // (the visible first rows are dirs, not the .rs files).
    child.wait_screen_contains(
        "src/",
        "the completion menu row",
        Instant::now() + ctx.liveness,
    )?;
    Ok(Measured::single(Mark::since(child, started)))
}

/// From the resumed tail: PAGES `PageUps`, each timed to the first frame whose
/// topmost block ordinal is above the previous frame's.
fn transcript_paging(ctx: &RunCtx, child: &mut PtyChild) -> anyhow::Result<Measured> {
    wait_ordinal_frame(ctx, child)?;
    let first = topmost_ordinal(&child.screen_text());
    let mut pages = Vec::with_capacity(PAGES);
    for page in 1..=PAGES {
        let before = topmost_ordinal(&child.screen_text())
            .with_context(|| format!("no block ordinal on screen before page {page}"))?;
        let started = Instant::now();
        child.write(PAGE_UP)?;
        child.wait_screen(
            &format!("page {page} above block ordinal {before}"),
            started + ctx.liveness,
            |screen| topmost_ordinal(screen).is_some_and(|top| top < before),
        )?;
        pages.push(Mark::since(child, started));
    }
    println!(
        "transcript-paging: topmost block ordinal {first:?} -> {:?}",
        topmost_ordinal(&child.screen_text())
    );
    Ok(Measured {
        settled: pages.iter().map(|page| page.ms).collect(),
        worst_gap: pages.iter().map(|page| page.gap_ms).reduce(f64::max),
        ..Measured::default()
    })
}

/// The top key -> the first frame showing block ordinal 0. The head is never
/// in the attach tail, so the TUI fetches it from the daemon.
fn transcript_top(ctx: &RunCtx, child: &mut PtyChild) -> anyhow::Result<Measured> {
    wait_ordinal_frame(ctx, child)?;
    let started = Instant::now();
    child.write(VIEWPORT_TOP)?;
    child.wait_screen(
        "the session's first block",
        started + ctx.liveness,
        |screen| topmost_ordinal(screen) == Some(0),
    )?;
    Ok(Measured::single(Mark::since(child, started)))
}

fn wait_ordinal_frame(ctx: &RunCtx, child: &mut PtyChild) -> anyhow::Result<Instant> {
    child.wait_screen(
        "an ordinal-tagged transcript frame",
        Instant::now() + ctx.liveness,
        |screen| topmost_ordinal(screen).is_some(),
    )
}

/// The mark the chat view's pinned prompt row starts with (pa-tui
/// `view::navigation::PROMPT_MARK`): a paused viewport pins the prompt it
/// reads under over the window's first row, a copy, not a transcript row.
const PINNED_PROMPT_MARK: &str = "\u{276f} ";

/// The smallest block ordinal on screen is the topmost block; the pinned
/// prompt row is not a block.
fn topmost_ordinal(screen: &str) -> Option<u64> {
    screen
        .lines()
        .filter(|line| !line.trim_start().starts_with(PINNED_PROMPT_MARK))
        .flat_map(|line| {
            line.match_indices(corpus::ORDINAL_PREFIX)
                .filter_map(|(at, prefix)| {
                    let digits = &line[at + prefix.len()..];
                    let end = digits
                        .find(|c: char| !c.is_ascii_digit())
                        .unwrap_or(digits.len());
                    digits[..end].parse().ok()
                })
        })
        .min()
}

/// The per-run isolated socket path.
fn run_socket(ctx: &RunCtx, run: usize) -> PathBuf {
    ctx.corpus_root
        .join("bench-runs")
        .join(format!("run-{run}"))
        .join("daemon.sock")
}

/// Start the daemon (own session, detached), `env` over the run's, and wait
/// for its socket to accept — the observable readiness.
fn start_daemon(
    ctx: &RunCtx,
    socket: &Path,
    env: &[(String, String)],
) -> anyhow::Result<DaemonChild> {
    std::fs::create_dir_all(socket.parent().expect("a socket dir"))?;
    let args: [std::ffi::OsString; 4] = [
        "--mode".into(),
        "daemon".into(),
        "--daemon-socket".into(),
        socket.display().to_string().into(),
    ];
    let mut command = std::process::Command::new(&ctx.binary);
    command
        .args(&args)
        .env_clear()
        .envs(child_env(ctx).into_iter().chain(env.iter().cloned()))
        .current_dir(&ctx.project_dir)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null());
    pa_core::platform::process::set_new_session(&mut command);
    DaemonChild {
        child: command.spawn()?,
    }
    .wait_until_ready(
        &listen_socket(socket),
        Instant::now() + Duration::from_secs(30),
    )
}

/// Direct child ownership survives startup and normal protocol shutdown.
/// Drop is an error-path fallback, restricted to this exact child handle.
struct DaemonChild {
    child: std::process::Child,
}

impl DaemonChild {
    /// Socket closure alone does not reap a daemon we directly spawned.
    /// Keep ownership through shutdown, and fail before the guard's forced
    /// cleanup if it does not exit normally.
    fn await_exit(&mut self) -> anyhow::Result<()> {
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            if let Some(status) = self.child.try_wait()? {
                anyhow::ensure!(status.success(), "the owned daemon exited with {status}");
                return Ok(());
            }
            anyhow::ensure!(
                Instant::now() < deadline,
                "the owned daemon did not exit after shutdown"
            );
            std::thread::sleep(Duration::from_millis(5));
        }
    }

    fn wait_until_ready(mut self, socket: &Path, deadline: Instant) -> anyhow::Result<Self> {
        loop {
            if let Some(status) = self.child.try_wait()? {
                anyhow::bail!("the daemon exited before socket readiness: {status}");
            }
            if socket_accepts(socket) {
                return Ok(self);
            }
            if Instant::now() >= deadline {
                anyhow::bail!("the daemon socket never accepted: {}", socket.display());
            }
            std::thread::sleep(Duration::from_millis(5));
        }
    }
}

impl Drop for DaemonChild {
    fn drop(&mut self) {
        if self.child.try_wait().is_ok_and(|status| status.is_some()) {
            return;
        }
        let _ = pa_core::platform::process::kill_pid(
            self.child.id() as i32,
            pa_core::platform::process::Signal::Kill,
        );
        let _ = self.child.wait();
    }
}

fn socket_accepts(socket: &Path) -> bool {
    std::os::unix::net::UnixStream::connect(socket).is_ok()
}

/// Stop the daemon started with `socket` by its shutdown call
/// (`daemon.shutdown` on wire2, its reply read), then wait until its socket
/// no longer accepts (the observable exit). A daemon that never stops fails
/// the run loudly — no pid sweeps.
fn stop_daemon(socket: &Path) -> anyhow::Result<()> {
    let socket = &listen_socket(socket);
    kernel::runtime_shutdown(socket);
    let deadline = Instant::now() + Duration::from_secs(10);
    while Instant::now() < deadline {
        if !socket_accepts(socket) {
            let _ = std::fs::remove_file(socket);
            return Ok(());
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    anyhow::bail!(
        "the daemon on {} kept accepting after the shutdown protocol; the run is not clean",
        socket.display()
    )
}

/// Which agent database a launch starts from.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum DbState {
    /// The pristine pre-imported `agent.db` (what a real agent dir holds
    /// after its first boot), every file the import moved read-only.
    Imported,
    /// No agent database and every file the import moves writable again:
    /// the agent dir before its first boot, so the launch's daemon runs the
    /// whole boot import.
    NotImported,
}

/// The agent database each scenario's launches start from.
fn db_state(scenario: Scenario) -> DbState {
    match scenario {
        Scenario::ColdImport | Scenario::ColdImportReady => DbState::NotImported,
        Scenario::ColdStart
        | Scenario::ColdReady
        | Scenario::WarmStart
        | Scenario::WarmReady
        | Scenario::AgentsView
        | Scenario::AgentsViewWarm
        | Scenario::OpenSession
        | Scenario::SessionSwitch
        | Scenario::AtCompletion
        | Scenario::TranscriptPaging
        | Scenario::TranscriptTop
        | Scenario::IdleCost
        | Scenario::FirstEval
        | Scenario::SubagentFirstEval
        | Scenario::WarmFirstEval => DbState::Imported,
    }
}

/// The runtime daemon's single-instance lock file in the agent dir
/// (`pa_core::platform::RuntimeDaemonLock`), held for the daemon process's
/// whole life.
const DAEMON_LOCK_FILE: &str = "runtime-daemon.lock";

/// How long [`restore`] waits for the last launch's daemon to exit.
const DAEMON_EXIT_WAIT: Duration = Duration::from_secs(10);

/// Restore the corpus's exact generated state: wait until the last launch's
/// daemon has exited (its lock released), delete every file under the agent
/// dir that the manifest does not list (the product's new session files,
/// sidecars, logs, leases, and the write-ahead log the last launch wrote),
/// then prune the emptied dirs; then put back the agent database `db`
/// names ([`pristine_db::PristineDb::restore`]). Returns the time it took.
fn restore(ctx: &RunCtx, db: DbState) -> anyhow::Result<Duration> {
    use std::os::unix::fs::PermissionsExt;

    let started = Instant::now();
    await_daemon_exit(&ctx.agent_dir)?;
    let baseline: std::collections::HashSet<&str> =
        ctx.manifest.files.iter().map(String::as_str).collect();
    let mut dirs = Vec::new();
    let mut stack = vec![ctx.agent_dir.clone()];
    while let Some(dir) = stack.pop() {
        let entries = match std::fs::read_dir(&dir) {
            Ok(entries) => entries,
            // A dir the last launch's processes removed meanwhile is gone
            // already, as the sweep wants it.
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => continue,
            Err(error) => {
                return Err(anyhow::Error::new(error).context(format!("list {}", dir.display())))
            }
        };
        for entry in entries {
            let entry = entry?;
            let path = entry.path();
            // Never follow product-created links outside the owned corpus.
            if entry.file_type()?.is_dir() {
                dirs.push(path.clone());
                stack.push(path);
            } else if path != ctx.db.live() && !baseline.contains(path.to_string_lossy().as_ref()) {
                let _ = std::fs::remove_file(&path);
            }
        }
    }
    for dir in dirs.iter().rev() {
        let _ = std::fs::remove_dir(dir);
    }
    for file in &ctx.agent_db.imported {
        let mut permissions = std::fs::metadata(file)
            .with_context(|| format!("stat {}", file.display()))?
            .permissions();
        let mode = permissions.mode();
        // The import makes a file read-only as it moves it (all write
        // bits cleared); before it, the file was its owner's to write.
        let wanted = match db {
            DbState::Imported => mode & !0o222,
            DbState::NotImported => mode | 0o200,
        };
        if wanted != mode {
            permissions.set_mode(wanted);
            std::fs::set_permissions(file, permissions)
                .with_context(|| format!("chmod {}", file.display()))?;
        }
    }
    ctx.db.restore(db)?;
    Ok(started.elapsed())
}

/// Wait until no process holds the agent dir's runtime-daemon lock: a
/// daemon whose socket closed can still be exiting, and nothing of it may
/// write once the restore begins.
fn await_daemon_exit(agent_dir: &Path) -> anyhow::Result<()> {
    let path = agent_dir.join(DAEMON_LOCK_FILE);
    let file = match std::fs::File::open(&path) {
        Ok(file) => file,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(error) => {
            return Err(anyhow::Error::new(error).context(format!("open {}", path.display())))
        }
    };
    let deadline = Instant::now() + DAEMON_EXIT_WAIT;
    loop {
        match file.try_lock() {
            Ok(()) => return Ok(()),
            Err(std::fs::TryLockError::WouldBlock) if Instant::now() < deadline => {
                std::thread::sleep(Duration::from_millis(10));
            }
            Err(std::fs::TryLockError::WouldBlock) => anyhow::bail!(
                "a daemon still holds {} {DAEMON_EXIT_WAIT:?} after its launch ended",
                path.display()
            ),
            Err(std::fs::TryLockError::Error(error)) => {
                return Err(anyhow::Error::new(error).context(format!("lock {}", path.display())))
            }
        }
    }
}

/// The result object for one scenario's runs (settled marks pooled).
fn build_result(ctx: &RunCtx, scenario: Scenario, runs: &[Measured]) -> BenchResult {
    let mut samples: Vec<f64> = runs.iter().flat_map(|run| run.settled.clone()).collect();
    samples.sort_by(f64::total_cmp);
    let (median_ms, p95_ms, _) = stats(&samples);
    BenchResult {
        schema: 1,
        scenario,
        profile: crate::report::profile_key(ctx.manifest.profile),
        runs: runs.len(),
        median_ms,
        p95_ms,
        samples_ms: samples,
        needle: needle_of(scenario, ctx),
        binary: ctx.binary.display().to_string(),
        corpus: BenchCorpus {
            root: ctx.corpus_root.clone(),
            sessions: ctx.manifest.counts.sessions,
            total_rows: ctx.manifest.counts.total_rows,
            child_sessions: ctx.manifest.counts.child_sessions,
            archive: ctx.manifest.counts.archive,
        },
        first_paint: series(runs.iter().map(|run| run.first_paint).collect()),
        worst_gap: series(runs.iter().map(|run| run.worst_gap).collect()),
        wakeups: runs.iter().map(|run| run.wakeups).collect(),
    }
}

/// The series when every run measured it.
fn series(samples: Option<Vec<f64>>) -> Option<Series> {
    let mut samples = samples?;
    samples.sort_by(f64::total_cmp);
    let (median_ms, p95_ms, max_ms) = stats(&samples);
    Some(Series {
        samples_ms: samples,
        median_ms,
        p95_ms,
        max_ms,
    })
}

/// Median, p95, and max over the samples.
fn stats(samples: &[f64]) -> (f64, f64, f64) {
    let mut sorted = samples.to_vec();
    sorted.sort_by(f64::total_cmp);
    let median = if sorted.len() % 2 == 1 {
        sorted[sorted.len() / 2]
    } else {
        f64::midpoint(sorted[sorted.len() / 2 - 1], sorted[sorted.len() / 2])
    };
    let p95_index = ((sorted.len() as f64 - 1.0) * 0.95).ceil() as usize;
    (
        median,
        sorted[p95_index.min(sorted.len() - 1)],
        sorted[sorted.len() - 1],
    )
}

fn needle_of(scenario: Scenario, ctx: &RunCtx) -> String {
    match scenario {
        Scenario::ColdStart | Scenario::WarmStart => {
            "first paint (the brand splash over the empty new session)".to_string()
        }
        Scenario::ColdReady | Scenario::WarmReady => {
            "the attach pill (the tray's context row)".to_string()
        }
        Scenario::AgentsView | Scenario::AgentsViewWarm => format!(
            "the settled roster (Inactive + not-yet-loaded = {})",
            ctx.manifest.markers.roster_inactive + 1
        ),
        Scenario::OpenSession => {
            format!(
                "the huge session marker {}",
                ctx.manifest.markers.huge.needle
            )
        }
        Scenario::SessionSwitch => format!(
            "the enter drill-in to switch-b (its transcript marker {})",
            ctx.manifest.markers.switch_b.needle
        ),
        Scenario::AtCompletion => "the first @ completion menu row".to_string(),
        Scenario::TranscriptPaging => format!(
            "per PageUp ({PAGES} per run) on the huge session: the first frame whose topmost block ordinal is above the previous frame's"
        ),
        Scenario::TranscriptTop => {
            "the top key on the huge session -> the first frame showing its first block (ordinal 0)"
                .to_string()
        }
        Scenario::IdleCost => format!(
            "CPU ms of the owned daemon, its descendants, and the TUI over a {}s idle window after ready",
            IDLE_WINDOW.as_secs()
        ),
        Scenario::FirstEval => {
            "the create command -> the first eval result event (faux-scripted Scheme cell)"
                .to_string()
        }
        Scenario::SubagentFirstEval => {
            "the parent cell's rlm-spawn -> the child's first eval cell end (in-kernel wall clocks)"
                .to_string()
        }
        Scenario::WarmFirstEval => {
            "the create command -> the first eval result event, on a daemon reporting a built spare engine"
                .to_string()
        }
        Scenario::ColdImport => format!(
            "no agent.db: exec -> the boot import moved all {} corpus files into the database (each made read-only)",
            ctx.agent_db.imported.len()
        ),
        Scenario::ColdImportReady => {
            "no agent.db: exec -> the attach pill while the boot import runs".to_string()
        }
    }
}

fn write_result(result: &BenchResult, path: &Path) -> anyhow::Result<()> {
    let json = serde_json::to_string_pretty(result)?;
    std::fs::write(path, json).with_context(|| format!("write {}", path.display()))
}

/// idle-cost: processes are found from the owned pids down (/proc
/// children), never by name.
#[cfg(target_os = "linux")]
mod idle {
    use std::collections::BTreeMap;
    use std::time::Instant;

    use anyhow::Context;

    use super::{Measured, PtyChild, IDLE_WINDOW};

    /// utime+stime (clock ticks) and context switches summed over threads.
    #[derive(Debug, Clone, Copy, Default)]
    struct Usage {
        ticks: u64,
        switches: u64,
    }

    pub(super) fn measure(child: &mut PtyChild, daemon: i32) -> anyhow::Result<Measured> {
        let roots = [daemon, child.pid()];
        let before = snapshot(&roots);
        child.drain_until(Instant::now() + IDLE_WINDOW)?;
        let after = snapshot(&roots);
        anyhow::ensure!(
            after.contains_key(&daemon),
            "the daemon exited inside the idle window"
        );
        // A process that exited inside the window is gone from `after`, so
        // its share is not counted.
        let delta = after.iter().fold(Usage::default(), |sum, (pid, end)| {
            let start = before.get(pid).copied().unwrap_or_default();
            Usage {
                ticks: sum.ticks + end.ticks.saturating_sub(start.ticks),
                switches: sum.switches + end.switches.saturating_sub(start.switches),
            }
        });
        let ticks_per_second = nix::unistd::sysconf(nix::unistd::SysconfVar::CLK_TCK)?
            .context("CLK_TCK is defined on Linux")?;
        let cpu_ms = delta.ticks as f64 * 1000.0 / ticks_per_second as f64;
        println!(
            "idle-cost: {cpu_ms:.0}ms CPU, {} context switches, {} processes",
            delta.switches,
            after.len()
        );
        Ok(Measured {
            settled: vec![cpu_ms],
            wakeups: Some(delta.switches),
            ..Measured::default()
        })
    }

    /// Every live process under `roots` (inclusive) with its counters.
    fn snapshot(roots: &[i32]) -> BTreeMap<i32, Usage> {
        let mut usage = BTreeMap::new();
        let mut stack = roots.to_vec();
        while let Some(pid) = stack.pop() {
            let Some(counters) = read_usage(pid) else {
                continue;
            };
            usage.insert(pid, counters);
            stack.extend(children(pid));
        }
        usage
    }

    fn read_usage(pid: i32) -> Option<Usage> {
        let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
        Some(Usage {
            ticks: live_ticks(&stat)?,
            switches: tasks(pid)
                .filter_map(|tid| {
                    std::fs::read_to_string(format!("/proc/{pid}/task/{tid}/status")).ok()
                })
                .map(|status| status_switches(&status))
                .sum(),
        })
    }

    /// utime + stime (stat fields 14 and 15, counted after the comm, which
    /// may contain spaces and parentheses); `None` for an unreaped zombie,
    /// whose stat file outlives it.
    fn live_ticks(stat: &str) -> Option<u64> {
        let (_, fields) = stat.rsplit_once(')')?;
        let mut fields = fields.split_whitespace();
        if fields.next()? == "Z" {
            return None;
        }
        let mut fields = fields.skip(10);
        let utime: u64 = fields.next()?.parse().ok()?;
        let stime: u64 = fields.next()?.parse().ok()?;
        Some(utime + stime)
    }

    fn status_switches(status: &str) -> u64 {
        status
            .lines()
            .filter_map(|line| {
                let (key, value) = line.split_once(':')?;
                matches!(
                    key,
                    "voluntary_ctxt_switches" | "nonvoluntary_ctxt_switches"
                )
                .then(|| value.trim().parse::<u64>().ok())?
            })
            .sum()
    }

    fn tasks(pid: i32) -> impl Iterator<Item = String> {
        std::fs::read_dir(format!("/proc/{pid}/task"))
            .into_iter()
            .flatten()
            .filter_map(|entry| Some(entry.ok()?.file_name().to_string_lossy().into_owned()))
    }

    /// The direct children of every thread of `pid`.
    fn children(pid: i32) -> Vec<i32> {
        tasks(pid)
            .filter_map(|tid| {
                std::fs::read_to_string(format!("/proc/{pid}/task/{tid}/children")).ok()
            })
            .flat_map(|list| {
                list.split_whitespace()
                    .filter_map(|child| child.parse().ok())
                    .collect::<Vec<i32>>()
            })
            .collect()
    }

    #[cfg(test)]
    mod tests {
        #[test]
        fn counters_parse_from_proc_text() {
            let stat =
                "4242 (pa worker (x)) S 1 4242 4242 0 -1 4194560 900 0 0 0 31 7 0 0 20 0 9 0";
            assert_eq!(super::live_ticks(stat), Some(38));
            assert_eq!(super::live_ticks(&stat.replacen(") S", ") Z", 1)), None);
            let status = "Name:\tprime-agent\nvoluntary_ctxt_switches:\t120\nnonvoluntary_ctxt_switches:\t5\n";
            assert_eq!(super::status_switches(status), 125);
        }

        #[test]
        fn the_snapshot_reads_real_proc_counters_down_to_descendants() {
            let mut child = std::process::Command::new("/bin/cat")
                .stdin(std::process::Stdio::piped())
                .spawn()
                .expect("spawn the mock descendant");
            let own = std::process::id() as i32;
            let seen = super::snapshot(&[own]);
            let _ = child.kill();
            let _ = child.wait();
            assert!(seen.contains_key(&(child.id() as i32)), "{seen:?}");
            assert!(seen[&own].switches > 0);
        }
    }
}

#[cfg(not(target_os = "linux"))]
mod idle {
    use super::{Measured, PtyChild};

    pub(super) fn measure(_child: &mut PtyChild, _daemon: i32) -> anyhow::Result<Measured> {
        anyhow::bail!("idle-cost reads /proc and runs on Linux only")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The pristine snapshot's stand-in bytes.
    const PRISTINE_DB: &[u8] = b"the pristine agent database";

    fn tiny_context(root: &Path) -> RunCtx {
        let mut manifest = corpus::generate(&CorpusOptions {
            out: root.to_path_buf(),
            sessions: 3,
            rows: 100,
            huge_rows: 100,
            tree_parents: 0,
            archive: 0,
            cwd_files: 1,
            ..crate::corpus::Profile::Small.defaults()
        })
        .expect("generate the tiny corpus");
        // A stand-in for the imported database: these tests pin restore's
        // file mechanics; the corpus integration tests build the real one
        // through the product's import.
        let snapshot = manifest.paths.manifest_file.with_file_name("agent-db");
        std::fs::create_dir_all(&snapshot).expect("snapshot dir");
        std::fs::write(snapshot.join("agent.db"), PRISTINE_DB).expect("snapshot");
        manifest.agent_db = Some(AgentDb {
            snapshot: vec![snapshot.join("agent.db")],
            imported: vec![manifest.markers.huge.file.clone()],
        });
        std::fs::write(
            &manifest.paths.manifest_file,
            serde_json::to_string(&manifest).expect("manifest"),
        )
        .expect("rewrite the manifest");
        // A relative file is sufficient: loading does not execute it.
        RunCtx::load(Path::new("Cargo.toml"), root, Duration::ZERO).expect("load corpus")
    }

    #[test]
    fn the_binary_path_is_anchored_before_entering_the_corpus_project() {
        let dir = tempfile::tempdir().expect("temp dir");
        let ctx = tiny_context(dir.path());
        let binary = Path::new("Cargo.toml");
        assert_eq!(
            ctx.binary,
            pa_types::platform::canonicalize(binary).expect("anchor the binary")
        );
    }

    #[test]
    fn relative_corpus_paths_anchor_the_socket_before_changing_project() {
        let dir = tempfile::tempdir_in(".").expect("relative corpus directory");
        // TempDir may return an absolute path even for a relative parent.
        // The directory lives in cwd, so its name is the caller's relative path.
        let relative_root = Path::new(dir.path().file_name().expect("temporary directory name"));
        assert!(
            relative_root.is_relative(),
            "exercise a relative caller path"
        );
        let ctx = tiny_context(relative_root);
        assert!(run_socket(&ctx, 0).is_absolute());
        assert_eq!(
            ctx.corpus_root,
            pa_types::platform::canonicalize(dir.path()).expect("absolute root")
        );
        assert_ne!(ctx.project_dir, ctx.corpus_root);
    }

    #[test]
    fn warm_results_record_the_corpus_that_was_measured() {
        let dir = tempfile::tempdir().expect("temp dir");
        let cold = tiny_context(&dir.path().join("cold"));
        let warm = tiny_context(&dir.path().join("warm"));
        for scenario in [
            Scenario::WarmStart,
            Scenario::WarmReady,
            Scenario::ColdStart,
        ] {
            let measured = corpus_for(scenario, &cold, &warm);
            let run = Measured {
                settled: vec![1.0],
                ..Measured::default()
            };
            let result = build_result(measured, scenario, &[run]);
            let expected = if scenario == Scenario::ColdStart {
                &cold
            } else {
                &warm
            };
            assert_eq!(result.corpus.root, expected.corpus_root);
        }
    }

    #[test]
    fn zero_samples_fail_before_loading_or_generating_corpora() {
        let dir = tempfile::tempdir().expect("temp dir");
        let absent = dir.path().join("must-not-be-created");
        let standalone = run(&BenchOptions {
            binary: absent.clone(),
            corpus: absent.clone(),
            scenario: Scenario::ColdStart,
            runs: 0,
            json: absent.clone(),
            liveness_secs: 1,
        });
        assert_eq!(
            standalone.expect_err("zero runs rejected").to_string(),
            "sampled runs must be positive"
        );
        let suite = run_suite(&RunOptions {
            binary: absent.clone(),
            profile: crate::corpus::Profile::Small,
            out: absent.clone(),
            seed: 1,
            runs: 0,
            liveness_secs: 1,
            importer: absent.clone(),
        });
        assert_eq!(
            suite.expect_err("zero suite runs rejected").to_string(),
            "sampled runs must be positive"
        );
        assert!(!absent.exists(), "validation must precede output mutation");
    }

    #[test]
    fn a_first_paint_failure_retains_the_raw_stream() {
        use std::os::unix::fs::PermissionsExt;

        let dir = tempfile::tempdir().expect("temp dir");
        let mut ctx = tiny_context(dir.path());
        let mock = dir.path().join("mock-ui");
        std::fs::write(
            &mock,
            "#!/bin/sh\nprintf 'diagnostic before missing paint\\n'\n",
        )
        .expect("write mock UI");
        std::fs::set_permissions(&mock, std::fs::Permissions::from_mode(0o700))
            .expect("executable mock");
        ctx.binary = mock;
        // The mock exits without painting, so the launch fails at its exit; the
        // liveness bound only covers a slow first exec (seconds on a loaded macOS).
        ctx.liveness = Duration::from_secs(30);
        let dump = dir.path().join("failed-streams/first.bin");
        let launched = Launch::spawn(
            &ctx,
            &dir.path().join("s"),
            None,
            b"absent paint",
            dump.clone(),
        );
        assert!(
            launched.is_err(),
            "the mock never paints the requested needle"
        );
        assert!(std::fs::read(&dump)
            .expect("failure dump")
            .windows(b"diagnostic before missing paint".len())
            .any(|bytes| bytes == b"diagnostic before missing paint"));
    }

    #[test]
    fn restore_removes_links_without_traversing_external_targets() {
        use std::os::unix::fs::symlink;

        let directory = tempfile::tempdir().expect("corpus directory");
        let ctx = tiny_context(directory.path());
        let external = tempfile::tempdir().expect("external directory");
        let sentinel = external.path().join("sentinel");
        std::fs::write(&sentinel, b"external data").expect("external sentinel");
        let directory_link = ctx.agent_dir.join("outside-dir");
        let file_link = ctx.agent_dir.join("outside-file");
        symlink(external.path(), &directory_link).expect("directory link");
        symlink(&sentinel, &file_link).expect("file link");
        restore(&ctx, DbState::Imported).expect("restore without following links");
        assert_eq!(
            std::fs::read(&sentinel).expect("external file retained"),
            b"external data"
        );
        assert!(external.path().is_dir());
        assert!(std::fs::symlink_metadata(directory_link).is_err());
        assert!(std::fs::symlink_metadata(file_link).is_err());
        for file in &ctx.manifest.files {
            assert!(Path::new(file).exists(), "baseline file missing: {file}");
        }
    }

    #[test]
    fn every_standalone_sample_restores_the_manifest_baseline() {
        use std::io::Write as _;
        use std::os::unix::fs::MetadataExt;

        let dir = tempfile::tempdir().expect("temp dir");
        let ctx = tiny_context(dir.path());
        let sidecar = ctx.agent_dir.join("sessions/mock.window-cache.json");
        let database = ctx.agent_dir.join("agent.db");
        // Even the discarded warm-up starts from the original baseline.
        std::fs::write(&sidecar, "previous invocation").expect("old sidecar");
        let mut launches = Vec::new();
        // Each sample's database link count: a second name, outside the
        // agent dir, marks the inode (no copy carries it).
        let mut links = Vec::new();
        // A process the sample left holding the database open.
        let mut lingering = None;
        let samples = sample_runs(&ctx, 4, DbState::Imported, |index| {
            assert!(
                !sidecar.exists(),
                "sample {index} inherited a prior sidecar"
            );
            for file in &ctx.manifest.files {
                assert!(Path::new(file).exists(), "baseline file missing: {file}");
            }
            // Each launch starts from the pristine database, whatever the
            // previous one wrote to it.
            assert_eq!(
                std::fs::read(&database).expect("the restored database"),
                PRISTINE_DB,
                "sample {index}"
            );
            links.push(std::fs::metadata(&database)?.nlink());
            std::fs::write(&sidecar, "written by the mock scenario")?;
            std::fs::write(
                ctx.agent_dir.join("agent.db-wal"),
                "written by the mock scenario",
            )?;
            match index {
                // A rewrite of another length.
                0 => std::fs::write(&database, "written by the mock scenario")?,
                // A checkpoint's write: in place, the length and inode kept.
                1 => std::fs::OpenOptions::new()
                    .write(true)
                    .open(&database)?
                    .write_all(&vec![b'x'; PRISTINE_DB.len()])?,
                // Nothing written to the database itself.
                2 => std::fs::hard_link(&database, dir.path().join("marked-db"))?,
                // Nothing written yet, but the file is still held open.
                3 => lingering = Some(std::fs::File::open(&database)?),
                _ => {}
            }
            launches.push(index);
            Ok(Measured {
                settled: vec![index as f64],
                ..Measured::default()
            })
        })
        .expect("sample the mock scenario");
        let samples: Vec<Vec<f64>> = samples.into_iter().map(|run| run.settled).collect();
        assert_eq!(
            (launches, samples),
            (
                vec![0, 1, 2, 3, 4],
                vec![vec![1.0], vec![2.0], vec![3.0], vec![4.0]]
            )
        );
        // The database the third sample left untouched and closed is the
        // fourth's, not a copy, where a watch proves it untouched; the one
        // still held open is copied.
        let kept = if cfg!(target_os = "linux") { 2 } else { 1 };
        assert_eq!(links, vec![1, 1, 1, kept, 1]);
        drop(lingering);
    }

    /// cold-import starts before the first boot (no database, the originals
    /// writable); every other launch from the imported state.
    #[test]
    fn restore_switches_between_the_imported_and_the_unimported_agent_dir() {
        let dir = tempfile::tempdir().expect("temp dir");
        let ctx = tiny_context(dir.path());
        let database = ctx.agent_dir.join("agent.db");
        let original = &ctx.agent_db.imported[0];
        let state = || {
            (
                std::fs::read(&database).ok(),
                std::fs::metadata(original)
                    .expect("the original stays")
                    .permissions()
                    .readonly(),
            )
        };
        restore(&ctx, DbState::Imported).expect("restore imported");
        assert_eq!(state(), (Some(PRISTINE_DB.to_vec()), true));
        restore(&ctx, DbState::NotImported).expect("restore unimported");
        assert_eq!(state(), (None, false));
        // A cold-import launch builds its own database; the next one (the
        // standalone cold-import samples) starts without it again.
        std::fs::write(&database, "built by the boot import").expect("imported database");
        restore(&ctx, DbState::NotImported).expect("restore unimported again");
        assert_eq!(state(), (None, false));
        std::fs::write(&database, "built by the boot import").expect("imported database");
        restore(&ctx, DbState::Imported).expect("restore imported again");
        assert_eq!(state(), (Some(PRISTINE_DB.to_vec()), true));
    }

    #[test]
    fn a_daemon_startup_timeout_kills_and_reaps_its_owned_child() {
        let dir = tempfile::tempdir().expect("temp dir");
        let child = std::process::Command::new("/bin/sleep")
            .arg("60")
            .spawn()
            .expect("spawn the mock daemon, never the product");
        let pid = nix::unistd::Pid::from_raw(child.id() as i32);
        let result = DaemonChild { child }.wait_until_ready(&dir.path().join("s"), Instant::now());
        assert!(result.is_err());
        assert_eq!(
            nix::sys::signal::kill(pid, None),
            Err(nix::errno::Errno::ESRCH)
        );
    }

    #[test]
    fn a_measured_ui_disconnects_before_waiting_for_daemon_exit() {
        use std::os::unix::fs::PermissionsExt;

        let dir = tempfile::tempdir().expect("temp dir");
        let mut ctx = tiny_context(dir.path());
        let binary = dir.path().join("mock-product.py");
        std::fs::write(
            &binary,
            include_str!("../../tests/fixtures/draining_daemon.py"),
        )
        .expect("write the mock modes");
        std::fs::set_permissions(&binary, std::fs::Permissions::from_mode(0o700))
            .expect("make the mock executable");
        ctx.binary = binary;
        ctx.liveness = Duration::from_secs(10);
        let (sample, launched) = launch(&ctx, Scenario::WarmStart, 0)
            .expect("the daemon must drain its measured UI connection before exit");
        assert!(sample.settled[0] >= 0.0);
        assert!(launched.ready.is_some(), "the actual mock paint/attach ran");
        assert_eq!(
            std::fs::read_to_string(run_socket(&ctx, 0).with_file_name("daemon2.drained"))
                .expect("the mock daemon reached normal drain completion"),
            "all UI/control connections closed\n"
        );
    }

    #[test]
    fn a_daemon_that_never_sends_hello_cannot_hang_shutdown() {
        use std::os::unix::net::UnixListener;

        let dir = tempfile::tempdir().expect("temp dir");
        // Keep the Unix socket path short on macOS too.
        let socket = dir.path().join("s");
        let listener = UnixListener::bind(&socket).expect("mock listener");
        let (release, released) = std::sync::mpsc::channel();
        let peer = std::thread::spawn(move || {
            let (_stream, _) = listener.accept().expect("accept shutdown client");
            // The bounded watchdog also lets this test terminate on the
            // old implementation, where hello has no read timeout.
            let _ = released.recv_timeout(Duration::from_secs(8));
        });
        let started = Instant::now();
        kernel::runtime_shutdown(&socket);
        let elapsed = started.elapsed();
        let _ = release.send(());
        peer.join().expect("mock peer exited");
        assert!(
            elapsed < Duration::from_secs(7),
            "hello blocked for {elapsed:?}"
        );
    }

    /// A loaded run's picker (2 failed launches in 220 on the small corpus
    /// under a CPU hog), its bytes as the TUI wrote them: ratatui skips the
    /// cells a frame leaves unchanged, blanks included, so switch-b's row
    /// first lands as words between cursor moves, and the `z` frame that
    /// filters switch-a out writes only "zqmark" over the selected row that
    /// already read "switch target ". The stream never carries the row's
    /// name whole (the old byte needle timed out); the screen shows the
    /// filtered picker.
    #[test]
    fn the_filtered_picker_is_read_from_the_screen_not_the_diffed_stream() {
        let query = "target zqmark";
        let row = "switch target zqmark";
        let two_hits = "\x1b[2J\x1b[10;1H >  target\
            \x1b[14;1H\x1b[48;5;236m\u{2022} switch target a   kimi-k3.1-pro:medium\
            \x1b[15;1H\x1b[49m\u{2022}\x1b[15;3Hswitch\x1b[15;10Htarget\x1b[15;17Hzqmark";
        let one_hit = "\x1b[10;11H zqmark\x1b[14;17H\x1b[48;5;236mzqmark   glm-5.2:high      \
            \x1b[15;1H\x1b[49m \x1b[15;3H      \x1b[15;10H      \x1b[15;17H      ";
        let mut terminal = vt100::Parser::new(36, 120, 0);
        terminal.process(two_hits.as_bytes());
        let before = terminal.screen().contents();
        assert!(!picker_filtered(&before, query, row), "{before}");
        terminal.process(one_hit.as_bytes());
        let after = terminal.screen().contents();
        assert!(!format!("{two_hits}{one_hit}").contains(row));
        assert!(picker_filtered(&after, query, row), "{after}");
        // The roster before any keystroke lists the row under the placeholder.
        let unfiltered = " >   Search sessions\n\nIdle (1)\n\u{2022} switch target a\n\
            Inactive (2)\n\u{2022} switch target zqmark\n\u{2022} huge corpus session";
        assert!(!picker_filtered(unfiltered, query, row));
    }

    #[test]
    fn roster_settled_accounts_for_unloaded_pages() {
        let large = "   ▗█▛▐█▙   ▗▄█▀▗█▀       prime agent v0.10.0
  ▗█▛ ▟██▙▄██▛ ▟▛         agents 0 running, 0 idle, 200 inactive

 >   Search sessions

Session                       Model                                 Cost  Age

Inactive (200)
• (no messages)               amazon.nova-2-lite-v1:0:medium       $0.00   4s
• huge corpus session         gpt-5.4:high                     $71727.10  29d
  ...
801 older sessions not loaded · scroll to load
↑/↓ navigate   Home/End first/last   Enter/→ open";
        assert!(roster_settled(large, 1001));
        assert!(!roster_settled(large, 1000));
        assert!(roster_settled("Inactive (11)\n• a\n• b", 11));
        assert!(!roster_settled("Inactive (7)\n• a\n• b", 11));
    }

    /// The small corpus's third `PageUp`, as the chat view paints it: the
    /// paused viewport pins the prompt it reads under (`❯ ord2396`) over
    /// rows that start at ord2400, and the next page brings ord2396's own row
    /// into view. The pinned copy is not a transcript row, so the page moved.
    #[test]
    fn the_pinned_prompt_is_not_the_topmost_transcript_row() {
        let reading_under = "                 huge corpus session  $7126.63
\u{276f} ord2396 paint stream label window …  Alt+PageUp prev
  entry tool worker

  ord2400 spawn refine session row latency usage

 ord2401 session cache row bench frame kernel token";
        let next_page = "                 huge corpus session  $7126.63

  ord2396 paint stream label window memory corpus profile

 • Thought · ~340 tokens

 ord2398 result latency prompt turn refine median turn harness.";
        assert_eq!(
            (topmost_ordinal(reading_under), topmost_ordinal(next_page)),
            (Some(2400), Some(2396))
        );
    }
}
