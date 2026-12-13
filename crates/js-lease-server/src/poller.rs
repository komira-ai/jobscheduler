//! The placement poller: the task that runs the server's pass over the queued jobs each time it
//! is poked. It is the only place an event asks for placement; the tick's pass
//! ([`Agents::place_jobs`]) beside it, which walks the whole queue whatever changed, is the net
//! for what only the clock changes.
//!
//! - A submit commits its job as queued and pokes it ([`Poller::poke`]); the submit's answer is
//!   the queued job, never a placement. A notice of another server's commit to the queue pokes
//!   it the same way ([`crate::listening`]).
//! - A heartbeat of a host that lists its jobs pokes it after the listing's commit
//!   ([`Poller::poke_after_beat`]).
//!
//! Either poke brings the same pass ([`Agents::place_jobs_if_changed`]): skipped when nothing it
//! depends on changed since the last pass that ran, so a quiet fleet's beats cost no pass, and a
//! walk of the jobs queued since alone, from where the last pass's walk ended, when they are all
//! that changed, so a submit behind a queue that waits costs a walk of its own job, not of the
//! queue.
//!
//! The passes heartbeats bring are spaced: one begins at least [`BEAT_PASS_GAP`] after the last
//! one began, on the server's clock. A heartbeat's poke that comes sooner is answered when the gap
//! is over ([`run`] says how long that is, and the server's poller waits for it, or for the next
//! poke, whichever comes first), so the beats of a busy fleet bring at most one pass a gap and a
//! room a beat freed is placed at most a gap later. A pass that begins before the wait is over,
//! a submit's or the tick's, reads what those beats committed and answers the put-off pass,
//! which then does not run. A submit's poke is not spaced: its pass runs at once, and answers
//! every poke it found.
//!
//! A poke is a [`Notify`] permit: pokes that arrive while a pass runs, or before the task first
//! waits, are kept as one, so the task runs one more pass after the last poke, and that pass
//! reads every commit made before it; it is not spaced when any of the pokes it answers was a
//! submit's. Pokes never queue up behind each other: however many submits and heartbeats come
//! while a pass runs, one pass follows it.
//!
//! The pass is the one the tick runs: it claims each host's room in the store's own transaction,
//! wakes the held heartbeat or dispatch poll of each host it places a job on (whose reply then
//! carries the start), and returns the hosts its host jobs tainted, whose bindings the poller
//! writes ([`Agents::keep_taints`]) before it waits again. One pass of the server runs at a time
//! whoever runs it ([`Agents::placing`]). A server that drains runs no pass, poked or not.
//!
//! The server runs [`poll`] on a task it spawns with its tick loop ([`crate::server`]) and ends
//! with it. The server in process ([`crate::in_process`]) spawns no task: its caller runs the
//! poller's turn itself ([`poked_pass`], [`crate::in_process::InProcess::poll`]) after each
//! request, which runs the pass at once whichever poke brought it (the caller, not a task,
//! decides when a turn comes, so there is no wait to put a pass off by), and a poke it does not
//! take waits for the next tick, whose pass places the job.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use js_types::{Clock, Timestamp};
use tokio::sync::{Notify, oneshot};

use crate::agents::Agents;
use crate::util::blocking;

/// The least time from the start of one pass a heartbeat's poke brings to the start of the next.
pub(crate) const BEAT_PASS_GAP: Duration = Duration::from_millis(250);

/// The wake signal of the placement poller.
#[derive(Default)]
pub(crate) struct Poller {
    /// The poke: one permit, kept until the poller takes it.
    poked: Notify,
    /// Whether a poke the poller has not answered yet is a submit's, whose pass is not spaced.
    submitted: AtomicBool,
    /// When the last pass a heartbeat's poke brought began, on the server's clock.
    beat_pass: Mutex<Option<Timestamp>>,
    /// Whether a heartbeat's pass was put off and no pass has begun since: the put-off pass
    /// runs only while it is set ([`run_put_off`]).
    owed: AtomicBool,
}

impl Poller {
    /// Asks the poller for a pass over the queued jobs at once, as a submit does. Returns at
    /// once: the pass runs on the poller's task.
    pub(crate) fn poke(&self) {
        self.submitted.store(true, Ordering::SeqCst);
        self.poked.notify_one();
    }

    /// Asks the poller for a pass over the queued jobs, as a heartbeat does: it runs once
    /// [`BEAT_PASS_GAP`] has passed since the last pass a heartbeat brought began. Returns at
    /// once.
    pub(crate) fn poke_after_beat(&self) {
        self.poked.notify_one();
    }

    /// Answers the heartbeat's pass put off before now, if one was: a pass that begins now,
    /// the tick's or the poller's, reads every commit the beats that poked it made, so the
    /// put-off pass is not run after it.
    pub(crate) fn answer_owed(&self) {
        self.owed.store(false, Ordering::SeqCst);
    }

    /// Whether a poke is waiting, taking it if so: what the poller's next wait would see at
    /// once. The server in process drives its poller by it ([`poked_pass`]); a test checks by
    /// it that a poke came, or did not, without running a pass.
    #[cfg(any(test, feature = "in-process"))]
    pub(crate) fn take_poke(&self) -> bool {
        let waiting = std::pin::pin!(self.poked.notified());
        let mut cx = std::task::Context::from_waker(std::task::Waker::noop());
        std::future::Future::poll(waiting, &mut cx).is_ready()
    }

    /// How long a pass a heartbeat's poke brings waits at `now`: `None` when [`BEAT_PASS_GAP`]
    /// has passed since the last one began (or none did), and `now` is kept as this one's start.
    pub(crate) fn beat_wait(&self, now: Timestamp) -> Option<Duration> {
        let mut last = self
            .beat_pass
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        let due = last.map_or(0, |at| at.plus(BEAT_PASS_GAP).millis());
        let wait = due.saturating_sub(now.millis());
        if wait == 0 {
            *last = Some(now);
            return None;
        }
        Some(Duration::from_millis(wait))
    }
}

/// One turn of the poller of `agents`: waits for a poke and answers it as [`run`] does.
#[cfg(test)]
pub(crate) async fn pass(agents: &Arc<Agents>) -> Option<Duration> {
    poked(agents).await;
    run(agents).await
}

/// The server's placement poller over `agents`: one pass over the queued jobs after each poke
/// ([`poked`], [`run`]), and a heartbeat's pass the gap put off once its wait is over, unless a
/// poke comes first ([`run_put_off`]), until `stopped` fires (or its sender is dropped), which
/// it heeds only between passes.
pub(crate) async fn poll(agents: Arc<Agents>, mut stopped: oneshot::Receiver<()>) {
    let mut put_off: Option<Duration> = None;
    loop {
        let due = async move {
            match put_off {
                Some(wait) => tokio::time::sleep(wait).await,
                None => std::future::pending().await,
            }
        };
        tokio::select! {
            biased;
            _ = &mut stopped => return,
            () = poked(&agents) => put_off = run(&agents).await,
            () = due => {
                put_off = None;
                run_put_off(&agents).await;
            }
        }
    }
}

/// The poller's wait: until a poke comes, or at once when one is waiting.
async fn poked(agents: &Arc<Agents>) {
    agents.poller.poked.notified().await;
}

/// The poller's answer to a poke: the pass over the queued jobs, on the pool for blocking
/// calls, then the taints of the hosts its host jobs were placed on; `None` then. When no poke
/// it answers was a submit's and [`BEAT_PASS_GAP`] has not passed since the last pass a
/// heartbeat brought began, no pass runs, and the answer is how long until it has: [`poll`]
/// runs [`run_put_off`] then, unless a poke comes first.
pub(crate) async fn run(agents: &Arc<Agents>) -> Option<Duration> {
    // Taken after the wake: a submit's poke that comes after this read brings a permit of its
    // own, so its pass follows this one.
    let submitted = agents.poller.submitted.swap(false, Ordering::SeqCst);
    if !submitted && let Some(wait) = agents.poller.beat_wait(agents.clock.now()) {
        agents.poller.owed.store(true, Ordering::SeqCst);
        return Some(wait);
    }
    place(agents).await;
    None
}

/// The pass a heartbeat's poke brought that [`run`] put off, once its wait is over: it runs
/// whatever the clock reads, and begins the next gap; nothing when a pass began since the poke
/// ([`Poller::answer_owed`]), such as the tick's.
async fn run_put_off(agents: &Arc<Agents>) {
    if !agents.poller.owed.load(Ordering::SeqCst) {
        return;
    }
    let now = agents.clock.now();
    *agents
        .poller
        .beat_pass
        .lock()
        .unwrap_or_else(PoisonError::into_inner) = Some(now);
    place(agents).await;
}

/// The pass over the queued jobs, on the pool for blocking calls, then the taints of the hosts
/// its host jobs were placed on.
async fn place(agents: &Arc<Agents>) {
    agents.poller.answer_owed();
    let placing = Arc::clone(agents);
    let tainted = blocking(move || placing.place_jobs_if_changed()).await;
    agents.keep_taints(tainted).await;
}

/// The poller's turn when a poke is waiting: takes it and runs the pass over the queued jobs,
/// whichever poke it was, and says whether it did; nothing when no poke is waiting. What the
/// server in process runs in place of the poller's task.
#[cfg(any(test, feature = "in-process"))]
pub(crate) async fn poked_pass(agents: &Arc<Agents>) -> bool {
    let poked = agents.poller.take_poke();
    if poked {
        agents.poller.submitted.store(false, Ordering::SeqCst);
        place(agents).await;
    }
    poked
}

#[cfg(test)]
#[path = "poller_tests.rs"]
mod tests;
