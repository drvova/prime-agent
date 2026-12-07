//! The session kernel measured in this process: what a session waits for
//! before its first cell (with and without a spare engine built ahead), what
//! compute-heavy cells cost, and how the cells of quiet sessions fare while
//! another session of the same process allocates heavily (Chez's sessions
//! share one heap and its collections).
//!
//! The kernels are built as a session's are
//! ([`SchemeKernelProvisioner`]) in the temporary directory, with no host
//! handlers and a call policy that refuses every host request and
//! side-effecting native: the cells here only compute, and write nothing.

use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::{bail, Context as _};
use serde::Serialize;

use super::{SchemeKernelOptions, SchemeKernelProvisioner};
use crate::kernel::call_policy::{CallKind, CallPolicy, CallRefused, RefusedFor};
use crate::kernel::shared::HostRequestHandlers;
use crate::tools::kernel_cell::{
    ExecuteStatus, KernelExecuteOptions, KernelExecutor, KernelProvisioner,
};

/// A kernel benchmark.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "kebab-case")]
pub enum Scenario {
    /// A new session's kernel with no spare engine built: `ensure` -> the
    /// first cell's result (the engine's build, the session's own part,
    /// the cell).
    FirstEval,
    /// The same with a spare engine built and waiting, as a daemon keeps.
    WarmFirstEval,
    /// Compute-heavy cells on a built kernel: a numeric loop, and a list
    /// and hash workload.
    Compute,
    /// Quiet sessions running a small cell every few milliseconds, alone
    /// and while one more session allocates heavily.
    MultiSession,
}

/// What to measure.
#[derive(Debug, Clone)]
pub struct Options {
    pub scenarios: Vec<Scenario>,
    /// Samples per first-eval scenario and per compute cell.
    pub runs: usize,
    /// Sessions in the multi-session scenario, the allocating one included.
    pub sessions: usize,
    /// How long each multi-session phase runs.
    pub window: Duration,
    /// Live data the allocating session keeps (in list cells of three
    /// numbers), so its collections walk a large heap.
    pub retained_cells: usize,
}

/// One series of latencies.
#[derive(Debug, Clone, Serialize)]
pub struct Series {
    pub scenario: Scenario,
    /// What was measured within the scenario.
    pub measure: String,
    pub samples: usize,
    pub p50_ms: f64,
    pub p99_ms: f64,
    pub max_ms: f64,
    pub mean_ms: f64,
}

impl Series {
    fn of(scenario: Scenario, measure: &str, mut samples: Vec<Duration>) -> Self {
        samples.sort_unstable();
        let ms = |duration: Duration| duration.as_secs_f64() * 1000.0;
        let at = |quantile: f64| {
            let index = ((samples.len() as f64 - 1.0) * quantile).round() as usize;
            samples.get(index).copied().map_or(0.0, ms)
        };
        let total: Duration = samples.iter().sum();
        Series {
            scenario,
            measure: measure.to_string(),
            samples: samples.len(),
            p50_ms: at(0.5),
            p99_ms: at(0.99),
            max_ms: samples.last().copied().map_or(0.0, ms),
            mean_ms: if samples.is_empty() {
                0.0
            } else {
                ms(total) / samples.len() as f64
            },
        }
    }

    /// The series as one line of the printed table.
    #[must_use]
    pub fn row(&self) -> String {
        format!(
            "| {:?} | {} | {} | {:.2} | {:.2} | {:.2} | {:.2} |",
            self.scenario,
            self.measure,
            self.samples,
            self.p50_ms,
            self.p99_ms,
            self.max_ms,
            self.mean_ms
        )
    }
}

/// The table's header lines.
pub const TABLE_HEADER: &str = "| scenario | measure | n | p50 ms | p99 ms | max ms | mean ms |\n|---|---|---|---|---|---|---|";

/// A cell that sums the squares of the first million integers.
const NUMERIC_LOOP: &str = "(define (sum-squares i acc) (if (= i 0) acc (sum-squares (- i 1) (+ acc (* i i)))))\n(sum-squares 1000000 0)";

/// A cell that fills a hashtable with 20,000 keys, then maps over a list of
/// them and reads each back.
const LIST_AND_HASH: &str = "(define table (make-eqv-hashtable))\n(define (fill i n) (unless (= i n) (hashtable-set! table i (* i 2)) (fill (+ i 1) n)))\n(fill 0 20000)\n(apply + (map (lambda (key) (hashtable-ref table key #f)) (iota 20000)))";

/// The quiet sessions' cell: a little arithmetic.
const QUIET: &str = "(define (count-up i n acc) (if (= i n) acc (count-up (+ i 1) n (+ acc i))))\n(count-up 0 2000 0)";

/// How often a quiet session starts its cell.
const QUIET_PERIOD: Duration = Duration::from_millis(10);

/// How long a built kernel may take to answer one benchmark cell.
const CELL_DEADLINE: Duration = Duration::from_secs(120);

/// Refuses every call a policy is asked about: the cells only compute.
struct RefuseEverything;

impl CallPolicy for RefuseEverything {
    fn admit(&self, call: CallKind<'_>) -> Result<(), CallRefused> {
        let call = match call {
            CallKind::HostRequest { kind, .. } => kind,
            CallKind::Native { name, .. } => name,
        };
        Err(CallRefused {
            call: call.to_string(),
            refused_for: RefusedFor::UntrustedTurn,
        })
    }
}

fn provisioner() -> SchemeKernelProvisioner {
    SchemeKernelProvisioner::with_options(SchemeKernelOptions {
        host_handlers: HostRequestHandlers::new(),
        cwd: std::env::temp_dir(),
        call_policy: Some(Arc::new(RefuseEverything)),
        ..SchemeKernelOptions::default()
    })
}

/// Run `code` and how long it took; a cell that fails is an error.
async fn timed(kernel: &dyn KernelExecutor, code: &str) -> anyhow::Result<Duration> {
    let started = Instant::now();
    let result = kernel
        .execute(
            code,
            KernelExecuteOptions {
                signal: None,
                timeout_ms: Some(CELL_DEADLINE.as_millis() as u64),
                on_stream: None,
                on_late_sent_agent_message: None,
                tool_call_id: None,
            },
        )
        .await?;
    let took = started.elapsed();
    match result.status {
        ExecuteStatus::Ok => Ok(took),
        ExecuteStatus::Error | ExecuteStatus::Aborted => {
            bail!(
                "the cell failed: {:?}",
                result.error.map(|error| error.evalue)
            )
        }
    }
}

/// Wait until the pool holds a spare engine.
async fn spare_built() -> anyhow::Result<()> {
    let until = Instant::now() + Duration::from_secs(120);
    while super::spare_scheme_kernels() == 0 {
        if Instant::now() > until {
            bail!("no spare engine was built within two minutes");
        }
        tokio::time::sleep(Duration::from_millis(2)).await;
    }
    Ok(())
}

/// `ensure` -> the first cell's result, `runs` times, each a new session.
async fn first_evals(runs: usize, warm: bool) -> anyhow::Result<Vec<Duration>> {
    let mut samples = Vec::with_capacity(runs);
    if warm {
        // A session taken from the pool starts its refill.
        let first = provisioner();
        first.ensure(None, None).await?;
        first.kill().await;
    }
    for _ in 0..runs {
        if warm {
            spare_built().await?;
        } else if super::spare_scheme_kernels() != 0 {
            bail!("a spare engine exists for a cold start");
        }
        let session = provisioner();
        let started = Instant::now();
        let kernel = session.ensure(None, None).await?;
        timed(kernel.as_ref(), "(+ 1 2)").await?;
        samples.push(started.elapsed());
        session.kill().await;
    }
    Ok(samples)
}

/// Each compute cell `runs` times on one kernel.
async fn compute(runs: usize) -> anyhow::Result<Vec<Series>> {
    let session = provisioner();
    let kernel = session.ensure(None, None).await?;
    let mut series = Vec::new();
    for (measure, code) in [
        ("numeric-loop", NUMERIC_LOOP),
        ("list-and-hash", LIST_AND_HASH),
    ] {
        let mut samples = Vec::with_capacity(runs);
        for _ in 0..runs {
            samples.push(timed(kernel.as_ref(), code).await?);
        }
        series.push(Series::of(Scenario::Compute, measure, samples));
    }
    session.kill().await;
    Ok(series)
}

/// The allocating session's cells: keep `retained` list cells live, then
/// build lists of 300,000 until stopped, each kept until the next cell
/// replaces it. Data that outlives a few collections reaches the oldest
/// generation and dies there, so the oldest generation is collected while
/// the quiet sessions are measured, and that collection traces the
/// `retained` cells unless they are kept out of it.
fn allocating_cells(retained: usize) -> (String, &'static str) {
    (
        format!(
            "(define build (lambda (n acc) (if (= n 0) acc (build (- n 1) (cons (list n n n) acc)))))\n(define kept (build {retained} '()))\n(define recent '())\n(length kept)"
        ),
        "(set! recent (build 300000 '()))\n(length recent)",
    )
}

/// Quiet cells' latencies over `window` in `quiet` sessions, while one more
/// session allocates (`with_allocator`) or not.
async fn quiet_latencies(
    quiet: &[Box<dyn KernelExecutor>],
    allocator: &dyn KernelExecutor,
    churn: &str,
    window: Duration,
    with_allocator: bool,
) -> anyhow::Result<(Vec<Duration>, usize)> {
    let stop = Instant::now() + window;
    let quiet_runs = quiet.iter().map(|kernel| async move {
        let mut samples = Vec::new();
        let mut tick = tokio::time::interval(QUIET_PERIOD);
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        while Instant::now() < stop {
            tick.tick().await;
            samples.push(timed(kernel.as_ref(), QUIET).await?);
        }
        anyhow::Ok(samples)
    });
    let allocating = async {
        let mut cells = 0;
        while with_allocator && Instant::now() < stop {
            timed(allocator, churn)
                .await
                .context("the allocating session")?;
            cells += 1;
        }
        anyhow::Ok(cells)
    };
    let (quiet, cells) = tokio::join!(futures::future::try_join_all(quiet_runs), allocating);
    Ok((quiet?.into_iter().flatten().collect(), cells?))
}

/// The multi-session scenario: the quiet sessions alone, then beside the
/// allocating one.
async fn multi_session(options: &Options) -> anyhow::Result<Vec<Series>> {
    let sessions: Vec<SchemeKernelProvisioner> = (0..options.sessions.max(2))
        .map(|_| provisioner())
        .collect();
    let mut kernels = Vec::with_capacity(sessions.len());
    for session in &sessions {
        kernels.push(session.ensure(None, None).await?);
    }
    let allocator = kernels.pop().context("no allocating session")?;
    let (keep, churn) = allocating_cells(options.retained_cells);
    timed(allocator.as_ref(), &keep).await?;
    // Every quiet kernel has run its cell once before it is measured.
    for kernel in &kernels {
        timed(kernel.as_ref(), QUIET).await?;
    }
    let (alone, _) = quiet_latencies(
        &kernels,
        allocator.as_ref(),
        churn,
        options.window,
        /*with_allocator*/ false,
    )
    .await?;
    let (beside, churned) = quiet_latencies(
        &kernels,
        allocator.as_ref(),
        churn,
        options.window,
        /*with_allocator*/ true,
    )
    .await?;
    for session in &sessions {
        session.kill().await;
    }
    Ok(vec![
        Series::of(Scenario::MultiSession, "quiet-cell-alone", alone),
        Series::of(
            Scenario::MultiSession,
            &format!("quiet-cell-beside-allocator ({churned} allocating cells)"),
            beside,
        ),
    ])
}

/// Run the benchmarks `options` name. The cold first-evals run first, while
/// the process keeps no spare engines; the pool keeps one from then on. It
/// builds its own async runtime, so it must not be called from one, and it
/// sets the process's spare-engine target, so the process should run
/// nothing else.
///
/// # Errors
///
/// A kernel could not start, a cell failed, or a spare engine was never
/// built.
pub fn run(options: &Options) -> anyhow::Result<Vec<Series>> {
    tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()?
        .block_on(measure(options))
}

/// [`run`]'s measurements, on its runtime.
async fn measure(options: &Options) -> anyhow::Result<Vec<Series>> {
    let mut series = Vec::new();
    super::keep_spare_scheme_kernels(0);
    if options.scenarios.contains(&Scenario::FirstEval) {
        let samples = first_evals(options.runs, /*warm*/ false).await?;
        series.push(Series::of(
            Scenario::FirstEval,
            "ensure-to-first-result",
            samples,
        ));
    }
    // The pool refills as a session takes a spare.
    super::keep_spare_scheme_kernels(1);
    if options.scenarios.contains(&Scenario::WarmFirstEval) {
        let samples = first_evals(options.runs, /*warm*/ true).await?;
        series.push(Series::of(
            Scenario::WarmFirstEval,
            "ensure-to-first-result",
            samples,
        ));
    }
    if options.scenarios.contains(&Scenario::Compute) {
        series.extend(compute(options.runs).await?);
    }
    if options.scenarios.contains(&Scenario::MultiSession) {
        series.extend(multi_session(options).await?);
    }
    Ok(series)
}
