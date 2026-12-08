//! Run slots: the `subagentMaxConcurrent` cap on how many subagents run at
//! once in one runtime (the daemon's, so the cap is daemon-wide).
//!
//! A subagent takes a slot of the runtime's [`RunSlots`] for each turn it
//! runs ([`RunSlot::turn`]) and gives it back when the turn ends. A subagent
//! that waits inside its turn on other agents (`rlm.collect`, which
//! `job-wait` on a child and a task list's `rlm-spawn` wait in, and
//! `agent_message.wait`, which `job-wait kind: "message"` waits in) gives
//! its slot back for the wait and takes one again before it goes on
//! ([`RunSlot::released_while`]); between turns, waiting on its children,
//! it holds none. So a child that waits on its own children never holds a
//! slot they need, and a fan-out wider than the cap at any depth finishes:
//! the slots go to whoever runs. A session with any wait open holds no
//! slot, though another of its cell's tasks may run meanwhile.
//!
//! Waiters are served first come, first served (tokio's fair semaphore), a
//! turn that is cancelled while it waits for a slot gives up its place and
//! runs nothing more of its task, and a root session never takes a slot.
//! The cap is the global setting as the latest subagent task to start read
//! it; a changed cap starts a fresh set of slots, and the turns holding the
//! old set's finish against it. `0` is no cap.

use std::sync::{Arc, Mutex};

use tokio::sync::{watch, OwnedSemaphorePermit, Semaphore};

use crate::lock;

/// The cap while `subagentMaxConcurrent` is unset.
const DEFAULT_CAP: usize = 16;

/// Told each time a turn has to queue for a slot (the adoption count).
pub(crate) type SlotQueueObserver = Box<dyn Fn() + Send + Sync>;

/// One runtime's run slots.
pub(crate) struct RunSlots {
    /// The cap and its slots; `None` while there is no cap.
    pool: Mutex<Option<(usize, Arc<Semaphore>)>>,
    /// How many turns wait for a slot now.
    queued: watch::Sender<usize>,
    observer: std::sync::OnceLock<SlotQueueObserver>,
}

impl Default for RunSlots {
    fn default() -> Self {
        RunSlots {
            pool: Mutex::new(None),
            queued: watch::Sender::new(0),
            observer: std::sync::OnceLock::new(),
        }
    }
}

impl RunSlots {
    /// Sets the cap to the `subagentMaxConcurrent` setting's `setting`
    /// slots (unset: [`DEFAULT_CAP`]; `0`: none). An unchanged cap keeps
    /// its slots and queue.
    pub(crate) fn configure(&self, setting: Option<u32>) {
        let cap = setting.map_or(DEFAULT_CAP, |cap| cap as usize);
        let mut pool = lock(&self.pool);
        let unchanged = match &*pool {
            Some((kept, _)) => *kept == cap,
            None => cap == 0,
        };
        if !unchanged {
            *pool = (cap > 0).then(|| {
                (
                    cap,
                    Arc::new(Semaphore::new(cap.min(Semaphore::MAX_PERMITS))),
                )
            });
        }
    }

    /// Counts every turn that queues for a slot from now on, through
    /// `observer`. Set once; a second observer is ignored.
    pub(crate) fn observe_queue(&self, observer: SlotQueueObserver) {
        let _ = self.observer.set(observer);
    }

    /// How many turns wait for a slot, as it changes.
    #[cfg(test)]
    pub(crate) fn queued(&self) -> watch::Receiver<usize> {
        self.queued.subscribe()
    }

    /// A slot, once one is free (`None` at once while there is no cap).
    async fn take(&self) -> Option<OwnedSemaphorePermit> {
        let semaphore = lock(&self.pool)
            .as_ref()
            .map(|(_, slots)| Arc::clone(slots))?;
        if let Ok(permit) = Arc::clone(&semaphore).try_acquire_owned() {
            return Some(permit);
        }
        if let Some(observer) = self.observer.get() {
            observer();
        }
        self.queued.send_modify(|queued| *queued += 1);
        let _waiting = Queued(&self.queued);
        // The semaphore is never closed.
        semaphore.acquire_owned().await.ok()
    }
}

/// A turn's place in the queue: it leaves the count however its wait ends.
struct Queued<'a>(&'a watch::Sender<usize>);

impl Drop for Queued<'_> {
    fn drop(&mut self) {
        self.0.send_modify(|queued| *queued -= 1);
    }
}

/// One session's hold on the runtime's run slots.
#[derive(Default)]
pub(crate) struct RunSlot {
    hold: Mutex<Hold>,
    /// Counts the cancels of the session's running task.
    interrupts: watch::Sender<u64>,
}

#[derive(Default)]
struct Hold {
    /// The turns running now that want a slot.
    turns: usize,
    /// The waits open now, inside those turns or not.
    waits: usize,
    /// The slot held: only while a turn runs and no wait is open.
    permit: Option<OwnedSemaphorePermit>,
    /// The cancel count as the running task started: a cancel since then
    /// cancelled it.
    task_epoch: u64,
}

impl RunSlot {
    /// The session starts a task: only a cancel from now on cancels it.
    pub(crate) fn begin_task(&self) {
        lock(&self.hold).task_epoch = *self.interrupts.borrow();
    }

    /// The session's running task was cancelled: a turn of it waiting for a
    /// slot gives up, and it starts no other.
    pub(crate) fn interrupt(&self) {
        self.interrupts.send_modify(|count| *count += 1);
    }

    /// The slot for one turn, held until the returned guard drops; `None`
    /// when the running task is cancelled before one is free. A turn inside
    /// a turn shares its slot.
    pub(crate) async fn turn(self: &Arc<Self>, slots: &RunSlots) -> Option<TurnSlot> {
        let mut interrupts = self.interrupts.subscribe();
        let epoch = {
            let mut hold = lock(&self.hold);
            if hold.turns > 0 {
                hold.turns += 1;
                return Some(TurnSlot(Arc::clone(self)));
            }
            hold.task_epoch
        };
        // Without a cap a turn takes nothing, and a cancel is the turn's own.
        if lock(&slots.pool).is_none() {
            lock(&self.hold).turns += 1;
            return Some(TurnSlot(Arc::clone(self)));
        }
        if *interrupts.borrow_and_update() != epoch {
            return None;
        }
        let permit = tokio::select! {
            permit = slots.take() => permit,
            _ = interrupts.wait_for(|count| *count != epoch) => return None,
        };
        let mut hold = lock(&self.hold);
        hold.turns += 1;
        if hold.waits == 0 && hold.permit.is_none() {
            hold.permit = permit;
        }
        drop(hold);
        Some(TurnSlot(Arc::clone(self)))
    }

    /// Runs `wait` without the session's slot, and takes one again (behind
    /// whoever queued meanwhile) before returning, if a turn still runs.
    pub(crate) async fn released_while<T>(
        &self,
        slots: &RunSlots,
        wait: impl std::future::Future<Output = T>,
    ) -> T {
        let released = {
            let mut hold = lock(&self.hold);
            hold.waits += 1;
            hold.permit.take()
        };
        drop(released);
        let open = OpenWait(self);
        let value = wait.await;
        drop(open);
        let wanted = |hold: &Hold| hold.turns > 0 && hold.waits == 0 && hold.permit.is_none();
        if wanted(&lock(&self.hold)) {
            let permit = slots.take().await;
            let mut hold = lock(&self.hold);
            if wanted(&hold) {
                hold.permit = permit;
            }
        }
        value
    }
}

/// A wait [`RunSlot::released_while`] opened: it closes however it ends.
struct OpenWait<'a>(&'a RunSlot);

impl Drop for OpenWait<'_> {
    fn drop(&mut self) {
        lock(&self.0.hold).waits -= 1;
    }
}

/// A turn's slot ([`RunSlot::turn`]): the last turn to end gives it back.
pub(crate) struct TurnSlot(Arc<RunSlot>);

impl Drop for TurnSlot {
    fn drop(&mut self) {
        let released = {
            let mut hold = lock(&self.0.hold);
            hold.turns -= 1;
            if hold.turns == 0 {
                hold.permit.take()
            } else {
                None
            }
        };
        drop(released);
    }
}
