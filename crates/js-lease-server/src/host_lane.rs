//! The host lane: threads of the process's own for the store work of a host's own calls
//! (`GET /v1/hosts/{id}`, `:cordon`, `:uncordon`) and of everything that holds the gate those
//! calls wait for ([`crate::agents::Agents::host_writes`]: a hello, the tick's save and mirror of
//! the cordons, a taint's write, an operator's clear or retire).
//!
//! A call of [`crate::util::blocking`] made inside [`on_host_lane`] runs on one of the lane's
//! [`THREADS`] threads instead of the runtime's shared pool for blocking calls, and each thread
//! runs its work inside [`on_reserve`], so the store's pool lends it one of the sessions it
//! holds back for that ([`RESERVED`]: one for each thread of the lane and one for the scaler's
//! cordon, [`crate::agents::Agents::cordon_now`], which holds the gate on a thread of its own;
//! so nothing that takes the reserve ever waits for a session of it). A busy server fills the
//! shared pool with calls that wait for a connection (the heartbeats', the placement passes',
//! the dispatch claims'), and keeps every connection of the store's pool in use; a host's own
//! call waits for neither, so it is answered within the agent's limit however busy the rest of
//! the server is. A cordon or an uncordon waits only behind the other holders of the gate,
//! whose store work waits for neither either (the scaler's cordon runs its store work in place
//! on the thread it already holds), and a read runs beside the holder of the gate.
//!
//! The lane is the process's, started at its first call and shared by every server the
//! process runs (a test runs many). A panic in the work is raised again in the caller.

use std::future::Future;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock, PoisonError};
use std::thread;

use js_state::postgres::{RESERVED, on_reserve};

use crate::util::or_pending;

/// The lane's threads: a host's read of itself beside the holder of the gate.
const THREADS: usize = RESERVED - 1;

/// One piece of work handed to the lane.
type Job = Box<dyn FnOnce() + Send>;

tokio::task_local! {
    /// Set while a future runs inside [`on_host_lane`].
    static ON_LANE: ();
}

/// Where work is handed to the lane; made with the lane's threads at the first call.
static LANE: OnceLock<Mutex<Sender<Job>>> = OnceLock::new();

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Runs `work` with every call of [`crate::util::blocking`] it makes run on the lane.
pub(crate) async fn on_host_lane<F: Future>(work: F) -> F::Output {
    ON_LANE.scope((), work).await
}

/// Whether the task is inside [`on_host_lane`].
pub(crate) fn on_lane() -> bool {
    ON_LANE.try_with(|()| ()).is_ok()
}

/// The lane's queue, starting its threads at the first call.
fn lane() -> &'static Mutex<Sender<Job>> {
    LANE.get_or_init(|| {
        let (send, receive) = mpsc::channel::<Job>();
        let receive = Arc::new(Mutex::new(receive));
        for _ in 0..THREADS {
            let receive = Arc::clone(&receive);
            thread::spawn(move || serve(&receive));
        }
        Mutex::new(send)
    })
}

/// A thread of the lane: runs the work handed to it, one piece after another, each inside
/// [`on_reserve`]. The queue's sender is the process's and is never dropped, so it never ends.
fn serve(receive: &Mutex<Receiver<Job>>) {
    let jobs = std::iter::from_fn(|| lock(receive).recv().ok());
    jobs.for_each(on_reserve);
}

/// Runs `work` on a thread of the lane and waits for it, without holding up a worker: what it
/// returned, or the panic it raised.
pub(crate) async fn run<T: Send + 'static>(
    work: impl FnOnce() -> T + Send + 'static,
) -> thread::Result<T> {
    let (answer, answered) = tokio::sync::oneshot::channel();
    let job: Job = Box::new(move || {
        // The caller may have gone (its request was dropped): the answer is then for no one.
        let _ = answer.send(catch_unwind(AssertUnwindSafe(work)));
    });
    // The lane's threads never end, so the queue always takes the work and it is answered.
    let _ = lock(lane()).send(job);
    or_pending(answered.await.ok()).await
}

#[cfg(test)]
#[path = "host_lane_tests.rs"]
mod tests;
