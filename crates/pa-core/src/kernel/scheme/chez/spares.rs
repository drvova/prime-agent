//! The process's spare engines: built ahead on a refill thread of the
//! process's own, and taken by the sessions that start.
//!
//! A session that starts while the refill thread is building the engine it
//! would take waits for that build instead of starting a second one: the
//! build in progress is the oldest work, and two builds at once only slow
//! each other (Chez's collections stop every thread that runs Scheme). One
//! session waits per build in progress; any other builds its own, so
//! sessions starting together (a parent's fan-out of children) never queue
//! behind one thread. A build that fails, or a session that stops waiting,
//! leaves the session to its own build, and the error it reports is that
//! build's.
//!
//! Each engine is built on its own, never copied: a copy would share the
//! interpreter's state between sessions.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Condvar, Mutex, MutexGuard, PoisonError};

/// What a pool holds, under its lock.
struct State<E> {
    /// The built engines, taken by the next sessions to start.
    spares: Vec<E>,
    /// Whether the refill thread is building an engine now.
    building: bool,
    /// Whether a session waits for that build: it is that session's.
    claimed: bool,
}

/// A pool of spare engines of type `E`.
pub(in crate::kernel::scheme) struct Spares<E> {
    state: Mutex<State<E>>,
    /// Signalled when a build ends (built or failed) and when a waiting
    /// session stops waiting.
    changed: Condvar,
    /// Whether the refill thread is running.
    refilling: AtomicBool,
}

/// How a pool builds an engine.
pub(in crate::kernel::scheme) type Build<E> = fn() -> anyhow::Result<E>;

/// How many spares a pool holds right now.
pub(in crate::kernel::scheme) type Goal = fn() -> usize;

/// Marks the refill thread's build as over when it ends, a panic included,
/// and wakes the session waiting for it.
struct Building<'a, E> {
    pool: &'a Spares<E>,
}

impl<E> Drop for Building<'_, E> {
    fn drop(&mut self) {
        let mut state = self.pool.lock();
        state.building = false;
        drop(state);
        self.pool.changed.notify_all();
    }
}

impl<E> Spares<E> {
    pub(in crate::kernel::scheme) const fn new() -> Self {
        Self {
            state: Mutex::new(State {
                spares: Vec::new(),
                building: false,
                claimed: false,
            }),
            changed: Condvar::new(),
            refilling: AtomicBool::new(false),
        }
    }

    fn lock(&self) -> MutexGuard<'_, State<E>> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// How many spare engines are built and waiting.
    pub(in crate::kernel::scheme) fn len(&self) -> usize {
        self.lock().spares.len()
    }

    /// A built engine for a session that starts: a spare, or the one the
    /// refill thread is building when no other session waits for it.
    /// `None` when there is neither, the build failed, or `stopped` was set
    /// (and [`Spares::wake`] called) while the session waited: the session
    /// builds its own.
    pub(in crate::kernel::scheme) fn take(&self, stopped: &AtomicBool) -> Option<E> {
        let mut state = self.lock();
        if state.spares.is_empty() && state.building && !state.claimed {
            state.claimed = true;
            state = self
                .changed
                .wait_while(state, |state| {
                    state.spares.is_empty() && state.building && !stopped.load(Ordering::SeqCst)
                })
                .unwrap_or_else(PoisonError::into_inner);
            state.claimed = false;
        }
        state.spares.pop()
    }

    /// Give back an engine a session took and will not use.
    pub(in crate::kernel::scheme) fn give_back(&self, engine: E) {
        self.lock().spares.push(engine);
        self.changed.notify_all();
    }

    /// Wake the sessions waiting for a build, so each looks at its stop
    /// flag again.
    pub(in crate::kernel::scheme) fn wake(&self) {
        // Under the lock: a session between its look at the flag and its
        // wait cannot miss this.
        let state = self.lock();
        drop(state);
        self.changed.notify_all();
    }
}

impl<E: Send + 'static> Spares<E> {
    /// Build spares on the refill thread until the pool holds `goal()`;
    /// nothing when that thread is running already. A build that fails
    /// stops the refill (each session's own build reports the same
    /// failure).
    pub(in crate::kernel::scheme) fn refill(&'static self, goal: Goal, build: Build<E>) {
        if self.refilling.swap(true, Ordering::SeqCst) {
            return;
        }
        let spawned = std::thread::Builder::new()
            .name("scheme-chez-spare".to_string())
            .spawn(move || {
                while self.len() < goal() {
                    let building = {
                        self.lock().building = true;
                        Building { pool: self }
                    };
                    match build() {
                        Ok(engine) => {
                            // With the build marked over in the same hold:
                            // the session waiting for it finds the engine.
                            let mut state = self.lock();
                            state.spares.push(engine);
                            state.building = false;
                            drop(state);
                            drop(building);
                        }
                        Err(error) => {
                            drop(building);
                            tracing::error!("a spare Chez engine could not be built: {error:#}");
                            self.refilling.store(false, Ordering::SeqCst);
                            return;
                        }
                    }
                }
                self.refilling.store(false, Ordering::SeqCst);
                // A session that took an engine after the last check found
                // this thread still marked as running: its refill is started
                // here.
                if self.len() < goal() {
                    self.refill(goal, build);
                }
            });
        if spawned.is_err() {
            self.refilling.store(false, Ordering::SeqCst);
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::AtomicUsize;
    use std::sync::mpsc;
    use std::time::{Duration, Instant};

    use super::*;

    /// How many engines the test pool's builds started.
    static BUILDS: AtomicUsize = AtomicUsize::new(0);
    /// How many spares the test pool keeps: none once its first build has
    /// started, so the refill does not replace the spare the session takes.
    static GOAL: AtomicUsize = AtomicUsize::new(1);
    /// What lets the test pool's builds finish: one message per build.
    static GATE: Mutex<Option<mpsc::Receiver<()>>> = Mutex::new(None);

    /// The test pool's build: counted as it starts, finished when the test
    /// opens the gate, each engine its build's number.
    fn gated_build() -> anyhow::Result<usize> {
        let number = BUILDS.fetch_add(1, Ordering::SeqCst) + 1;
        let gate = GATE.lock().unwrap_or_else(PoisonError::into_inner);
        gate.as_ref()
            .map(mpsc::Receiver::recv)
            .transpose()
            .map_err(|_| anyhow::anyhow!("the gate closed"))?;
        Ok(number)
    }

    /// Wait until `ready` holds; the test fails past a generous deadline.
    fn until(what: &str, ready: impl Fn() -> bool) {
        let deadline = Instant::now() + Duration::from_secs(30);
        while !ready() {
            assert!(Instant::now() < deadline, "never: {what}");
            std::thread::yield_now();
        }
    }

    #[test]
    fn a_session_started_while_the_spare_builds_takes_it_instead_of_building_another() {
        static POOL: Spares<usize> = Spares::new();
        let (open, gate) = mpsc::channel();
        *GATE.lock().unwrap_or_else(PoisonError::into_inner) = Some(gate);
        POOL.refill(|| GOAL.load(Ordering::SeqCst), gated_build);
        until("the spare's build started", || {
            BUILDS.load(Ordering::SeqCst) == 1
        });
        GOAL.store(0, Ordering::SeqCst);
        // The session's start: take a spare, or build its own.
        let session = std::thread::spawn(|| {
            POOL.take(&AtomicBool::new(false))
                .map_or_else(gated_build, Ok)
        });
        // It waits for the spare's build, or (without the wait) has started
        // a second one.
        until("the session waits or builds", || {
            POOL.lock().claimed || BUILDS.load(Ordering::SeqCst) == 2
        });
        open.send(()).unwrap();
        // A second build, if one started, is let finish too.
        let _ = open.send(());
        let taken = session.join().unwrap().unwrap();
        assert_eq!((taken, BUILDS.load(Ordering::SeqCst)), (1, 1));
    }
}
