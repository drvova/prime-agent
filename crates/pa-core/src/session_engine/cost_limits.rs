//! Spending caps (`costLimits`): a model request of the agent loop is refused before it starts
//! once spend reaches a cap, so a runaway run (a long autonomous goal, a fan of subagents) cannot
//! spend without bound.
//!
//! - `perSession` holds a root session's spend, its subagents' included: each session keeps a
//!   meter, seeded with its branch's billed spend as it opens and grown by each reply the loop
//!   streams, and a reply adds to the meters of the session's parents up to its root. A subagent's
//!   request is held to its root's cap, so a capped root stops its children too.
//! - `perDay` holds the spend of every session under the sessions folder on the local calendar
//!   day ([`crate::usage_report::spent_today`]: the `/usage` page's `today`, read once a day and
//!   then counted on in memory).
//!
//! A refused request fails the run with the cap's message (a lifecycle failure: never retried), so
//! the turn ends as an error the user sees and the session stays open. The caps are read as the
//! session opens and read again when a request would be refused, so raising a cap in settings
//! lets the next prompt run. At [`WARN_FRACTION`] of a cap the root's user gets one warning
//! notice. Telemetry counts the warnings and the refusals, never an amount.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock, Weak};

use pa_agent::stream::{AssistantMessageEvent, ModelStream, StreamFn};
use pa_agent::types::AssistantMessage;
use pa_types::notification::{KernelNotification, NotificationLevel};

use super::telemetry::SessionCounters;
use crate::interaction::{InteractionEvent, InteractionHub};
use crate::session::manager::SessionManager;
use crate::settings::manager::SettingsManager;
use crate::settings::types::CostLimitsSettings;

/// The share of a cap at which the user is warned.
const WARN_FRACTION: f64 = 0.8;
/// How many parents a meter walks to its root: a bound against a header cycle.
const MAX_FAMILY_DEPTH: usize = 64;

/// One of the two caps.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Cap {
    PerSession,
    PerDay,
}

impl Cap {
    fn limit(self, limits: CostLimitsSettings) -> Option<f64> {
        match self {
            Self::PerSession => limits.per_session,
            Self::PerDay => limits.per_day,
        }
    }

    /// `<span> (<setting>)`, as the notices name the cap.
    fn describe(self) -> &'static str {
        match self {
            Self::PerSession => "per session (costLimits.perSession)",
            Self::PerDay => "per day (costLimits.perDay)",
        }
    }
}

/// The live meters by transcript, so a subagent's reply reaches its parents' meters.
fn meters() -> &'static Mutex<HashMap<String, Weak<CostMeter>>> {
    static METERS: OnceLock<Mutex<HashMap<String, Weak<CostMeter>>>> = OnceLock::new();
    METERS.get_or_init(Default::default)
}

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// What a session's meter starts from, read from its session and settings as it opens (before
/// the session manager moves into the runtime wiring).
pub(crate) struct CostMeterSeed {
    transcript: Option<String>,
    parent: Option<String>,
    spent: f64,
    sessions_root: PathBuf,
    settings: SettingsManager,
}

impl CostMeterSeed {
    /// Boxed: the seed rides `create_session`'s future across its awaits, and a debug build keeps
    /// several copies of that future on the session thread's stack (see
    /// `create_session_stays_within_its_stack_budget`).
    pub(crate) fn of(
        session: &SessionManager,
        settings: &SettingsManager,
        agent_dir: &Path,
    ) -> Box<Self> {
        Box::new(Self {
            transcript: session
                .get_session_file()
                .map(|path| path.display().to_string()),
            parent: session
                .get_header()
                .and_then(|header| header.parent_session.clone()),
            spent: crate::usage_host::branch_spend(session).cost.total.as_f64(),
            sessions_root: settings
                .get_session_dir()
                .unwrap_or_else(|| agent_dir.join("sessions")),
            settings: settings.reopen(),
        })
    }

    /// The session's meter: warnings go to `notices`; `counters` counts them and the refusals.
    /// Every model request of the session goes through it ([`CostGate::wrap`]).
    pub(crate) fn gate(
        self: Box<Self>,
        notices: Arc<InteractionHub>,
        counters: Arc<SessionCounters>,
    ) -> CostGate {
        let Self {
            transcript,
            parent,
            spent,
            sessions_root,
            settings,
        } = *self;
        let meter = Arc::new(CostMeter {
            parent,
            spent: Mutex::new(spent),
            limits: Mutex::new(settings.get_cost_limits()),
            settings,
            sessions_root,
            warned: Mutex::new(Vec::new()),
            notices,
            counters,
        });
        if let Some(transcript) = transcript {
            let mut meters = lock(meters());
            meters.retain(|_, meter| meter.strong_count() > 0);
            meters.insert(transcript, Arc::downgrade(&meter));
        }
        CostGate(meter)
    }
}

/// A session's meter, which its model requests go through: the agent loop's and the kernel's
/// sub-model calls (`rlm.query`) count toward the same caps.
#[derive(Clone)]
pub(crate) struct CostGate(Arc<CostMeter>);

impl CostGate {
    /// `inner` behind the meter: each request is admitted against the caps first and each
    /// reply's cost is counted.
    pub(crate) fn wrap(&self, inner: StreamFn) -> StreamFn {
        let meter = Arc::clone(&self.0);
        Arc::new(move |model, context, options| {
            let meter = Arc::clone(&meter);
            let inner = Arc::clone(&inner);
            Box::pin(async move {
                meter.admit().map_err(anyhow::Error::msg)?;
                let stream = inner(model, context, options).await?;
                Ok(Box::new(MeteredStream {
                    inner: stream,
                    meter: Some(meter),
                }) as Box<dyn ModelStream>)
            })
        })
    }
}

impl CostGate {
    /// Whether spend has reached a cap of the family's root as the caps were last read: the next
    /// request would be refused unless the user raised it (nothing is warned or counted).
    pub(crate) fn spent_out(&self) -> bool {
        let lineage = self.0.lineage();
        let root = lineage.last().unwrap_or(&self.0);
        let limits = *lock(&root.limits);
        [Cap::PerSession, Cap::PerDay].into_iter().any(|cap| {
            cap.limit(limits)
                .is_some_and(|limit| root.spent(cap) >= limit)
        })
    }
}

/// One session's spend and the caps it answers to.
struct CostMeter {
    /// The parent session's transcript (a subagent's header names it).
    parent: Option<String>,
    /// USD: the session's own and its live descendants'.
    spent: Mutex<f64>,
    limits: Mutex<CostLimitsSettings>,
    settings: SettingsManager,
    sessions_root: PathBuf,
    /// The caps this session's user was warned about.
    warned: Mutex<Vec<Cap>>,
    notices: Arc<InteractionHub>,
    counters: Arc<SessionCounters>,
}

impl CostMeter {
    /// This meter, then its parent's, up to the root's.
    fn lineage(self: &Arc<Self>) -> Vec<Arc<Self>> {
        let mut lineage = vec![Arc::clone(self)];
        let meters = lock(meters());
        while lineage.len() <= MAX_FAMILY_DEPTH {
            let Some(parent) = lineage.last().and_then(|meter| meter.parent.clone()) else {
                break;
            };
            let Some(meter) = meters.get(&parent).and_then(Weak::upgrade) else {
                break;
            };
            lineage.push(meter);
        }
        lineage
    }

    fn record(self: &Arc<Self>, cost: f64) {
        if cost <= 0.0 || !cost.is_finite() {
            return;
        }
        for meter in self.lineage() {
            *lock(&meter.spent) += cost;
        }
        crate::usage_report::record_spend(&self.sessions_root, cost);
    }

    /// This meter's spend against `cap`.
    fn spent(&self, cap: Cap) -> f64 {
        match cap {
            Cap::PerSession => *lock(&self.spent),
            Cap::PerDay => crate::usage_report::spent_today(&self.sessions_root),
        }
    }

    /// Whether the next request may start: the refusal's message once spend reached a cap of the
    /// family's root (after reading the caps again, in case the user raised one).
    fn admit(self: &Arc<Self>) -> Result<(), String> {
        let lineage = self.lineage();
        let root = lineage.last().unwrap_or(self);
        let mut limits = *lock(&root.limits);
        for cap in [Cap::PerSession, Cap::PerDay] {
            let Some(mut limit) = cap.limit(limits) else {
                continue;
            };
            let spent = root.spent(cap);
            if spent >= limit {
                limits = root.settings.reopen().get_cost_limits();
                *lock(&root.limits) = limits;
                match cap.limit(limits) {
                    None => continue,
                    Some(raised) if spent < raised => limit = raised,
                    Some(_) => {
                        root.counters.note_capability("cost_limit_stop_count", 1);
                        return Err(format!(
                            "Spending limit reached: ${spent:.2} of ${limit:.2} {}. Raise it in settings to continue.",
                            cap.describe()
                        ));
                    }
                }
            }
            if spent >= WARN_FRACTION * limit {
                let first = {
                    let mut warned = lock(&root.warned);
                    let first = !warned.contains(&cap);
                    if first {
                        warned.push(cap);
                    }
                    first
                };
                if first {
                    root.counters.note_capability("cost_limit_warning_count", 1);
                    root.notices
                        .publish(InteractionEvent::Notified(KernelNotification {
                            message: format!(
                                "Spending passed 80% of its limit: ${spent:.2} of ${limit:.2} {}. Model requests stop at the limit.",
                                cap.describe()
                            ),
                            level: NotificationLevel::Warning,
                        }));
                }
            }
        }
        Ok(())
    }
}

/// A model stream whose final reply's cost is counted on the session's meter, once.
struct MeteredStream {
    inner: Box<dyn ModelStream>,
    meter: Option<Arc<CostMeter>>,
}

impl ModelStream for MeteredStream {
    fn next_event(&mut self) -> pa_agent::BoxFut<'_, Option<AssistantMessageEvent>> {
        self.inner.next_event()
    }

    fn result(&mut self) -> pa_agent::BoxFut<'_, anyhow::Result<AssistantMessage>> {
        Box::pin(async move {
            let message = self.inner.result().await?;
            if let Some(meter) = self.meter.take() {
                meter.record(message.usage.cost.total);
            }
            Ok(message)
        })
    }

    fn close(&mut self) {
        self.inner.close();
    }
}

#[cfg(test)]
mod tests;
