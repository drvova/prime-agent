//! One composition of a session's old summary for every read that waits on
//! it (`handlers/attach.rs` composes, `handlers/feeds.rs` and the attach,
//! state and connection reads ask).
//!
//! Opening a session asks for its summary twice at once: the roster's
//! composer, made due by the create, and the client's attach, which follows
//! the create's answer. Each would wait for the session's engine to build and
//! then read the same engine and transcript in full. Here a session's reads
//! take turns, and a read reuses the composition another read made when that
//! composition began reading after this read arrived: what it read is what
//! this read would have read, so the reply is the same. A read that arrives
//! once a composition is reading waits for it and then composes again, so no
//! read is served state older than itself. A composition is kept only while
//! a read that may reuse it waits, never past it: the next read composes
//! afresh, so an append, a compaction, a navigation or a replacement is
//! always read.
//!
//! A composition that began while a read wanting the whole state (an
//! attach's, a connection read's) waited composes the whole state for it,
//! even when it was asked for the summary only.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use crate::lock;

/// What a read needs of a composition.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Need {
    /// The summary (the roster's entry, `get_state`).
    Summary,
    /// The summary and the connection state (the attach, `get_connection_state`).
    Whole,
}

/// A composition and what it holds.
pub(super) trait Composition {
    /// Whether it serves a read that needs `need`.
    fn serves(&self, need: Need) -> bool;
}

/// The sessions' turns at composing, by session id; a session is listed
/// while a read of it waits or composes.
pub(super) struct Compositions<T>(Mutex<HashMap<String, Arc<Slot<T>>>>);

impl<T> Default for Compositions<T> {
    fn default() -> Self {
        Compositions(Mutex::default())
    }
}

/// One session's turns: the gate a composing read holds, and the reads
/// waiting.
struct Slot<T> {
    gate: Arc<tokio::sync::Mutex<()>>,
    state: Mutex<SlotState<T>>,
}

struct SlotState<T> {
    /// The reads that arrived, counted from 1: a read's number is its
    /// arrival.
    arrivals: u64,
    /// The reads that arrived and are not answered yet.
    waiting: usize,
    /// Those of them that need the whole state.
    waiting_whole: usize,
    /// The last composition, with the number of the last read that had
    /// arrived when it began reading; kept while a read waits.
    served: Option<(u64, Arc<T>)>,
}

impl<T: Composition> Compositions<T> {
    /// Session `id`'s turn for a read that needs `need`: answered at once
    /// with a composition it may reuse, or the gate to compose under.
    pub(super) async fn turn(&self, id: &str, need: Need) -> Turn<'_, T> {
        let (slot, arrival) = {
            let mut slots = lock(&self.0);
            let slot = Arc::clone(slots.entry(id.to_string()).or_insert_with(|| {
                Arc::new(Slot {
                    gate: Arc::default(),
                    state: Mutex::new(SlotState {
                        arrivals: 0,
                        waiting: 0,
                        waiting_whole: 0,
                        served: None,
                    }),
                })
            }));
            let mut state = lock(&slot.state);
            state.arrivals += 1;
            state.waiting += 1;
            if need == Need::Whole {
                state.waiting_whole += 1;
            }
            let arrival = state.arrivals;
            drop(state);
            (slot, arrival)
        };
        let waiting = Waiting {
            compositions: self,
            id: id.to_string(),
            slot: Arc::clone(&slot),
            need,
            began: None,
        };
        let gate = Arc::clone(&slot.gate).lock_owned().await;
        let reused = lock(&slot.state)
            .served
            .as_ref()
            .filter(|(began, composed)| *began >= arrival && composed.serves(need))
            .map(|(_, composed)| Arc::clone(composed));
        Turn {
            waiting,
            gate,
            reused,
        }
    }
}

/// A read's turn at session `id`'s composition (see [`Compositions::turn`]).
pub(super) struct Turn<'a, T> {
    waiting: Waiting<'a, T>,
    gate: tokio::sync::OwnedMutexGuard<()>,
    reused: Option<Arc<T>>,
}

impl<T> Turn<'_, T> {
    /// The composition this read reuses, when one began after it arrived.
    pub(super) fn reused(&mut self) -> Option<Arc<T>> {
        self.reused.take()
    }

    /// The composition begins reading now: what it must compose for this
    /// read and for those that wait on it.
    pub(super) fn begin(&mut self) -> Need {
        let mut state = lock(&self.waiting.slot.state);
        state.served = None;
        // Every read counted so far arrived before this reading.
        let began = state.arrivals;
        let need = if state.waiting_whole > 0 {
            Need::Whole
        } else {
            Need::Summary
        };
        drop(state);
        self.waiting.began = Some(began);
        need
    }

    /// Serves `composed` to the reads that arrived before it began.
    pub(super) fn serve(self, composed: &Arc<T>) {
        if let Some(began) = self.waiting.began {
            lock(&self.waiting.slot.state).served = Some((began, Arc::clone(composed)));
        }
        drop(self.gate);
    }
}

/// A read's place among session `id`'s waiting reads, given up as it is
/// answered (or dropped); the last one to go drops the kept composition and
/// the session's slot.
struct Waiting<'a, T> {
    compositions: &'a Compositions<T>,
    id: String,
    slot: Arc<Slot<T>>,
    need: Need,
    began: Option<u64>,
}

impl<T> Drop for Waiting<'_, T> {
    fn drop(&mut self) {
        let mut slots = lock(&self.compositions.0);
        let mut state = lock(&self.slot.state);
        state.waiting -= 1;
        if self.need == Need::Whole {
            state.waiting_whole -= 1;
        }
        if state.waiting > 0 {
            return;
        }
        state.served = None;
        drop(state);
        if slots
            .get(&self.id)
            .is_some_and(|slot| Arc::ptr_eq(slot, &self.slot))
        {
            slots.remove(&self.id);
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use super::{Composition, Compositions, Need};

    /// A composition numbered in the order it was made.
    #[derive(Debug, PartialEq)]
    struct Made(u32, Need);

    impl Composition for Made {
        fn serves(&self, need: Need) -> bool {
            self.1 == Need::Whole || need == Need::Summary
        }
    }

    /// The roster's composer and an attach that both arrive before the
    /// session's composition begins reading are served one composition,
    /// composed whole for the attach; a read arriving once it reads composes
    /// again, and none is kept once its reads are answered.
    #[tokio::test]
    async fn one_composition_serves_every_read_that_arrived_before_it_began() {
        let compositions = Compositions::<Made>::default();
        // The composer's read takes the gate (the engine still builds); the
        // attach arrives and waits.
        let mut roster = compositions.turn("s", Need::Summary).await;
        assert!(roster.reused().is_none());
        let attach = compositions.turn("s", Need::Whole);
        tokio::pin!(attach);
        assert!(pending(attach.as_mut()).await);
        // The engine is built: the read begins, after the attach arrived.
        let need = roster.begin();
        // A read arriving now, once the composition reads, waits for it.
        let late = compositions.turn("s", Need::Summary);
        tokio::pin!(late);
        assert!(pending(late.as_mut()).await);
        let first = Arc::new(Made(1, need));
        roster.serve(&first);
        let mut attach = attach.await;
        let reused = attach.reused();
        drop(attach);
        // The late read is not served that composition: it composes anew.
        let mut late = late.await;
        let late_reused = late.reused();
        let second = Arc::new(Made(2, late.begin()));
        late.serve(&second);
        // Nothing waits: the next read composes afresh.
        let mut next = compositions.turn("s", Need::Summary).await;
        let next_reused = next.reused();
        drop(next);
        assert_eq!(
            (
                reused.is_some_and(|reused| Arc::ptr_eq(&reused, &first)),
                &*first,
                late_reused,
                &*second,
                next_reused,
            ),
            (
                true,
                &Made(1, Need::Whole),
                None,
                &Made(2, Need::Summary),
                None
            )
        );
        assert!(super::lock(&compositions.0).is_empty());
    }

    /// Polls `future` once: whether it is still pending.
    async fn pending<F: std::future::Future>(future: std::pin::Pin<&mut F>) -> bool {
        let mut future = Some(future);
        std::future::poll_fn(|cx| {
            let polled = future.take().expect("polled once").poll(cx);
            std::task::Poll::Ready(polled.is_pending())
        })
        .await
    }
}
