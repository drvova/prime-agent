//! The kernel's thread hand-offs, each checked over the interleavings of its
//! threads (`loom`).
//!
//! `loom` runs a closure once per schedule, on its own locks, atomics and
//! threads, so it cannot run the kernel itself (a Chez engine, a tokio
//! runtime). Each test here is the hand-off alone: the same shared words,
//! written and read in the same order and under the same locks as the code
//! it names, with everything that is not shared left out. A change to the
//! order of those reads and writes in the kernel belongs here too.
//!
//! A model that can stop making progress fails: `loom` reports the
//! deadlock, or a thread that would have to run forever for the others.
//!
//! The spare-pool, ticket and parked-cell models are checked over every
//! schedule with at most [`PREEMPTIONS`] preemptions, which keeps each to
//! seconds; the others over every schedule.

use loom::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use loom::sync::{Arc, Condvar, Mutex};
use loom::thread;

/// How many times a schedule of the spare-pool model may take a thread off
/// the processor while it could go on.
const PREEMPTIONS: usize = 4;

/// `SessionScope::end` against `SessionScope::at_end` (`pa-types`
/// `session_scope`), as a kernel that starts while its session's lifetime
/// ends registers its stop there (`SchemeKernelProvisioner::ensure`): the
/// hook runs exactly once, by whichever of the two comes second.
#[test]
fn a_hook_registered_while_its_lifetime_ends_runs_once() {
    loom::model(|| {
        let ended = Arc::new(AtomicBool::new(false));
        let hooks = Arc::new(Mutex::new(0_usize));
        let ran = Arc::new(AtomicUsize::new(0));
        let (ending, registered, stopped) =
            (Arc::clone(&ended), Arc::clone(&hooks), Arc::clone(&ran));
        let host = thread::spawn(move || {
            ending.store(true, Ordering::SeqCst);
            let taken = std::mem::take(&mut *registered.lock().unwrap());
            stopped.fetch_add(taken, Ordering::SeqCst);
        });
        {
            let mut registered = hooks.lock().unwrap();
            if ended.load(Ordering::SeqCst) {
                drop(registered);
                ran.fetch_add(1, Ordering::SeqCst);
            } else {
                *registered += 1;
            }
        }
        host.join().unwrap();
        assert_eq!(ran.load(Ordering::SeqCst), 1);
    });
}

/// The process's spare engines (`SPARE_TARGET` and `FIRST_TAKEN` in
/// `mod.rs`, the pool's length and `refilling` in `chez/spares.rs`). The two flags are sequentially consistent
/// atomics there, and the hand-off needs that order (each side writes its
/// flag, then reads the other's). `loom` orders such an atomic no more
/// strictly than an acquire/release one, so here each is a locked word.
struct Spares {
    built: Mutex<usize>,
    first_taken: Mutex<bool>,
    refilling: Mutex<bool>,
    /// Every refill thread started, for the model to wait for.
    refills: Mutex<Vec<thread::JoinHandle<()>>>,
}

/// `spare_goal` with a target of two.
fn spare_goal(spares: &Spares) -> usize {
    if *spares.first_taken.lock().unwrap() {
        2
    } else {
        1
    }
}

/// `prewarm_scheme_kernel`: one refill thread at a time, which looks again
/// after it has marked itself as done.
fn prewarm(spares: &Arc<Spares>) {
    if std::mem::replace(&mut *spares.refilling.lock().unwrap(), true) {
        return;
    }
    let pool = Arc::clone(spares);
    let refill = thread::spawn(move || {
        while *pool.built.lock().unwrap() < spare_goal(&pool) {
            *pool.built.lock().unwrap() += 1;
        }
        *pool.refilling.lock().unwrap() = false;
        if *pool.built.lock().unwrap() < spare_goal(&pool) {
            prewarm(&pool);
        }
    });
    spares.refills.lock().unwrap().push(refill);
}

/// The first session starts (`SchemeKernelProvisioner::ensure`: take a
/// spare, mark the first take, ask for a refill) while the refill started at
/// boot is still at work. A take the refill thread did not see before it
/// stopped is seen by the next look, its own or the session's: once every
/// thread is done the pool holds its target.
#[test]
fn a_spare_taken_while_the_pool_refills_is_always_replaced() {
    let mut schedules = loom::model::Builder::new();
    schedules.preemption_bound = Some(PREEMPTIONS);
    schedules.check(|| {
        let spares = Arc::new(Spares {
            built: Mutex::new(0),
            first_taken: Mutex::new(false),
            refilling: Mutex::new(false),
            refills: Mutex::new(Vec::new()),
        });
        prewarm(&spares);
        {
            let mut built = spares.built.lock().unwrap();
            *built = built.saturating_sub(1);
        }
        *spares.first_taken.lock().unwrap() = true;
        prewarm(&spares);
        loop {
            let refill = spares.refills.lock().unwrap().pop();
            match refill {
                Some(refill) => refill.join().unwrap(),
                None => break,
            }
        }
        assert_eq!(*spares.built.lock().unwrap(), 2);
    });
}

/// What the pool holds under its lock (`State` in `chez/spares.rs`), its
/// engines counted.
#[derive(Default)]
struct PoolState {
    spares: usize,
    building: bool,
    claimed: bool,
}

/// A session starts while the refill thread builds the spare
/// (`Spares::take` against the build in `Spares::refill`, whose end is
/// marked under the lock and signalled after it): the session waits for that
/// build only, and is woken by its end, whether the build succeeded (the
/// session has the engine) or failed (it builds its own).
#[test]
fn a_session_waiting_for_the_spares_build_is_woken_by_its_end() {
    for succeeds in [true, false] {
        loom::model(move || {
            let pool = Arc::new((Mutex::new(PoolState::default()), Condvar::new()));
            pool.0.lock().unwrap().building = true;
            let refill = {
                let pool = Arc::clone(&pool);
                thread::spawn(move || {
                    let mut state = pool.0.lock().unwrap();
                    if succeeds {
                        state.spares += 1;
                    }
                    state.building = false;
                    drop(state);
                    pool.1.notify_all();
                })
            };
            let taken = {
                let mut state = pool.0.lock().unwrap();
                if state.spares == 0 && state.building && !state.claimed {
                    state.claimed = true;
                    while state.spares == 0 && state.building {
                        state = pool.1.wait(state).unwrap();
                    }
                    state.claimed = false;
                }
                let taken = state.spares > 0;
                if taken {
                    state.spares -= 1;
                }
                taken
            };
            refill.join().unwrap();
            assert_eq!(taken, succeeds);
        });
    }
}

/// Where a completion notice stands (`cell::Notice`).
#[derive(Default)]
struct CellNotice {
    read: bool,
    accepted: bool,
    withdrawn: bool,
}

/// A background cell ends and announces itself (the task `cell::execute`
/// leaves behind) while the model reads its end (`cell::Cells::control`).
/// A notice the host took for an end the model has read is withdrawn
/// exactly once, by whichever of the two comes second, and a notice that
/// was never sent is not withdrawn.
#[test]
fn a_cell_notice_read_while_it_is_sent_is_withdrawn_once() {
    loom::model(|| {
        let notice = Arc::new(Mutex::new(CellNotice::default()));
        let withdrawals = Arc::new(AtomicUsize::new(0));
        let (announced, withdrawn) = (Arc::clone(&notice), Arc::clone(&withdrawals));
        let announcing = thread::spawn(move || {
            let unread = !announced.lock().unwrap().read;
            if unread {
                // The host takes `cell.completed` here, outside the lock.
                let mut notice = announced.lock().unwrap();
                notice.accepted = true;
                let withdraw = notice.read && !notice.withdrawn;
                notice.withdrawn |= withdraw;
                drop(notice);
                withdrawn.fetch_add(usize::from(withdraw), Ordering::SeqCst);
            }
            unread
        });
        {
            let mut notice = notice.lock().unwrap();
            notice.read = true;
            let withdraw = notice.accepted && !notice.withdrawn;
            notice.withdrawn |= withdraw;
            drop(notice);
            withdrawals.fetch_add(usize::from(withdraw), Ordering::SeqCst);
        }
        let sent = announcing.join().unwrap();
        assert_eq!(withdrawals.load(Ordering::SeqCst), usize::from(sent));
    });
}

/// Where a command's notice stands (`native::bash_job::Notice`).
const DUE: u8 = 0;
const WAIVED: u8 = 1;
const SENT: u8 = 2;

/// A command's end is announced (`native::bash::announce`) while a cell
/// reads its result (`native::bash::Session::consume`): as for a cell's
/// notice, one withdrawal for a notice that was sent, none for one that was
/// not.
#[test]
fn a_command_notice_read_while_it_is_sent_is_withdrawn_once() {
    loom::model(|| {
        let notice = Arc::new(Mutex::new(DUE));
        let withdrawals = Arc::new(AtomicUsize::new(0));
        let (announced, withdrawn) = (Arc::clone(&notice), Arc::clone(&withdrawals));
        let announcing = thread::spawn(move || {
            let due = *announced.lock().unwrap() == DUE;
            if due {
                // The host takes `bash.completed` here, outside the lock.
                let mut notice = announced.lock().unwrap();
                let read_meanwhile = *notice == WAIVED;
                if !read_meanwhile {
                    *notice = SENT;
                }
                drop(notice);
                withdrawn.fetch_add(usize::from(read_meanwhile), Ordering::SeqCst);
            }
            due
        });
        let sent_before = std::mem::replace(&mut *notice.lock().unwrap(), WAIVED) == SENT;
        withdrawals.fetch_add(usize::from(sent_before), Ordering::SeqCst);
        let sent = announcing.join().unwrap();
        assert_eq!(withdrawals.load(Ordering::SeqCst), usize::from(sent));
    });
}

/// What a host request's task and its cell share (`host_requests`): the
/// handler's answer and the cell's stop, which the task waits on
/// (`tokio::select!` in `host_requests::answer`), and the task's reply, which
/// the cell waits on (the task's `JoinHandle` in `HostRequests::await_any`).
#[derive(Default)]
struct TicketState {
    answer: Option<u8>,
    stopped: bool,
    /// The task's reply: `Some(true)` the handler's answer, `Some(false)`
    /// the stop's error.
    reply: Option<bool>,
}

/// A cell submits a host request and its task runs on another thread,
/// while a third stops the cell and the host answers (before the stop,
/// after it, or never): the cell is resumed exactly once, by a reply that
/// matches what happened, after the task dropped the handler's future once
/// and released the question's hold on the cell's yield window.
#[test]
fn a_ticket_answered_or_stopped_resumes_its_cell_once() {
    for (host_answers, answer_first) in [(true, true), (true, false), (false, false)] {
        let mut schedules = loom::model::Builder::new();
        schedules.preemption_bound = Some(PREEMPTIONS);
        schedules.check(move || {
            let ticket = Arc::new((Mutex::new(TicketState::default()), Condvar::new()));
            let hold = Arc::new(AtomicUsize::new(0));
            let dropped = Arc::new(AtomicUsize::new(0));
            // `HostRequests::submit`: the hold, then the task.
            hold.fetch_add(1, Ordering::SeqCst);
            let task = {
                let (ticket, hold, dropped) =
                    (Arc::clone(&ticket), Arc::clone(&hold), Arc::clone(&dropped));
                thread::spawn(move || {
                    let mut state = ticket.0.lock().unwrap();
                    while state.answer.is_none() && !state.stopped {
                        state = ticket.1.wait(state).unwrap();
                    }
                    let answered = state.answer.is_some();
                    drop(state);
                    // The select ends: the handler's future is gone.
                    dropped.fetch_add(1, Ordering::SeqCst);
                    hold.fetch_sub(1, Ordering::SeqCst);
                    ticket.0.lock().unwrap().reply = Some(answered);
                    ticket.1.notify_all();
                })
            };
            let outside = {
                let ticket = Arc::clone(&ticket);
                thread::spawn(move || {
                    let answer = || {
                        if host_answers {
                            ticket.0.lock().unwrap().answer = Some(7);
                            ticket.1.notify_all();
                        }
                    };
                    if answer_first {
                        answer();
                    }
                    ticket.0.lock().unwrap().stopped = true;
                    ticket.1.notify_all();
                    if !answer_first {
                        answer();
                    }
                })
            };
            // `HostRequests::await_any`: the cell waits for the reply.
            let (reply, answer, stopped) = {
                let mut state = ticket.0.lock().unwrap();
                while state.reply.is_none() {
                    state = ticket.1.wait(state).unwrap();
                }
                (state.reply, state.answer, state.stopped)
            };
            assert_eq!(hold.load(Ordering::SeqCst), 0);
            assert_eq!(dropped.load(Ordering::SeqCst), 1);
            match reply {
                Some(true) => assert_eq!(answer, Some(7)),
                Some(false) => assert!(stopped),
                None => unreachable!("the wait ends on a reply"),
            }
            task.join().unwrap();
            outside.join().unwrap();
        });
    }
}

/// What a parked cell's wait off the engine shares with the host and the
/// cell's stop (`cell::execute`'s park loop, `HostRequests::await_for` with
/// `Waiting::OffEngine`, `Cells::stop_parked`).
#[derive(Default)]
struct ParkedWait {
    answer: Option<u8>,
    stopped: bool,
}

/// The session's turn (`Session::turn`), and the cell's stop as the parked
/// cell's wait for the turn sees it (the `select!` on its signal).
#[derive(Default)]
struct Turn {
    held: bool,
    stopped: bool,
}

/// Take the turn, waiting while another cell holds it.
fn take(turn: &(Mutex<Turn>, Condvar)) {
    let mut state = turn.0.lock().unwrap();
    while state.held {
        state = turn.1.wait(state).unwrap();
    }
    state.held = true;
}

/// Let the turn go.
fn give(turn: &(Mutex<Turn>, Condvar)) {
    turn.0.lock().unwrap().held = false;
    turn.1.notify_all();
}

/// A background cell parks on a host request: it marks itself off the
/// engine and lets the session's turn go, while another cell takes the
/// turn, the host answers (or never does) and the cell is stopped (or not)
/// by a cell that runs `job-cancel`, holds the turn and waits for the end.
/// The cell resumes with the reply only when the host answered and it was
/// not stopped before it had the turn again; otherwise it ends without the
/// turn and drops its continuation once it gets the turn. No two cells are
/// on the engine at once, and one that holds the turn while the cell has
/// not ended finds it parked (`parked` in `job-status`).
#[test]
fn a_parked_cell_is_resumed_once_or_dropped_when_stopped() {
    for (host_answers, stops) in [(true, false), (true, true), (false, true)] {
        let mut schedules = loom::model::Builder::new();
        schedules.preemption_bound = Some(PREEMPTIONS);
        schedules.check(move || {
            let turn = Arc::new((Mutex::new(Turn::default()), Condvar::new()));
            let wait = Arc::new((Mutex::new(ParkedWait::default()), Condvar::new()));
            let off_engine = Arc::new(AtomicBool::new(false));
            let ended = Arc::new((Mutex::new(false), Condvar::new()));
            let on_engine = Arc::new(AtomicUsize::new(0));
            // The cell's first stretch holds the turn until it parks.
            take(&turn);
            // Another cell: it takes the turn while the parked cell has not
            // ended and finds it parked. With `stops` it runs `job-cancel`:
            // it stops the parked cell and waits for its end holding the turn.
            let neighbour = {
                let (turn, wait, off_engine, ended, on_engine) = (
                    Arc::clone(&turn),
                    Arc::clone(&wait),
                    Arc::clone(&off_engine),
                    Arc::clone(&ended),
                    Arc::clone(&on_engine),
                );
                thread::spawn(move || {
                    take(&turn);
                    assert_eq!(on_engine.fetch_add(1, Ordering::SeqCst), 0);
                    assert!(*ended.0.lock().unwrap() || off_engine.load(Ordering::SeqCst));
                    if stops {
                        // `AbortSignal::cancel`: it ends the ticket's wait and
                        // the parked cell's wait for the turn.
                        wait.0.lock().unwrap().stopped = true;
                        wait.1.notify_all();
                        turn.0.lock().unwrap().stopped = true;
                        turn.1.notify_all();
                        let mut done = ended.0.lock().unwrap();
                        while !*done {
                            done = ended.1.wait(done).unwrap();
                        }
                    }
                    on_engine.fetch_sub(1, Ordering::SeqCst);
                    give(&turn);
                })
            };
            let host = {
                let wait = Arc::clone(&wait);
                thread::spawn(move || {
                    if host_answers {
                        wait.0.lock().unwrap().answer = Some(7);
                        wait.1.notify_all();
                    }
                })
            };
            // Parked: off the engine, then the turn goes.
            off_engine.store(true, Ordering::SeqCst);
            give(&turn);
            let reply = {
                let mut state = wait.0.lock().unwrap();
                while state.answer.is_none() && !state.stopped {
                    state = wait.1.wait(state).unwrap();
                }
                state.answer.filter(|_| !state.stopped)
            };
            // The turn again, unless a stop comes first.
            let resumed = reply.filter(|_| {
                let mut state = turn.0.lock().unwrap();
                while state.held && !state.stopped {
                    state = turn.1.wait(state).unwrap();
                }
                let taken = !state.stopped;
                state.held |= taken;
                taken
            });
            let end = || {
                *ended.0.lock().unwrap() = true;
                ended.1.notify_all();
            };
            if resumed.is_some() {
                // The cell's next stretch.
                off_engine.store(false, Ordering::SeqCst);
                assert_eq!(on_engine.fetch_add(1, Ordering::SeqCst), 0);
                end();
                on_engine.fetch_sub(1, Ordering::SeqCst);
                give(&turn);
            } else {
                // Stopped: the end first, then the continuation dropped on
                // the engine once the turn is free.
                end();
                take(&turn);
                assert_eq!(on_engine.fetch_add(1, Ordering::SeqCst), 0);
                on_engine.fetch_sub(1, Ordering::SeqCst);
                give(&turn);
            }
            neighbour.join().unwrap();
            host.join().unwrap();
            match (host_answers, stops) {
                (true, false) => assert_eq!(resumed, Some(7)),
                (false, true) => assert_eq!(resumed, None),
                // Resumed with the answer or dropped, by whichever of the
                // stop and the cell's taking the turn came first.
                (true, true) => assert!(matches!(resumed, None | Some(7))),
                (false, false) => unreachable!("a wait no one ends is not modelled"),
            }
        });
    }
}
