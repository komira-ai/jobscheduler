//! The worker's part in a handover (see [`crate::lifecycle::handover`]): once the worker is
//! closed and its lifecycle is quiet for a handover, it stops for good at that point, so that
//! nothing it does after the session looked (a cleanup it begins for a job that ended, whose
//! checks would then be owed) is cut by the end of the process.
//!
//! The look and the stop are made on the worker's thread, between two orders, so no step can
//! come between them. A parked worker takes no order and makes no step again: it answers a
//! settle and another park, drops every other order, and ends when its queue is gone.
//!
//! A run the next process would destroy (a VM's) keeps the worker from parking. A park that asks
//! for it ([`Worker::park_stopping_vms`]) has such runs stopped after the answer, and no other.

use std::sync::atomic::Ordering;
use std::sync::mpsc::{RecvTimeoutError, SyncSender, TrySendError, sync_channel};
use std::time::Duration;

use super::drain::Queue;
use super::{Order, Shared, Worker};
use crate::lifecycle::Lifecycle;

/// What became of a park the session asked for.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Parked {
    /// The worker stopped for good with the lifecycle quiet: the process may end.
    Parked,
    /// A start, a stop or a finished job's cleanup is under way, the worker is not closed, or
    /// it did not answer within the wait (it is inside a long order or step, and takes the
    /// park when it is out of it): it goes on, and the session asks again later.
    Busy,
    /// The worker is closed and does not park: a job runs in a run the next process would
    /// not adopt but destroy (a VM's, see [`Lifecycle::holds_unadopted`]). It goes on, and the
    /// session asks again later; a hand-over that does not have such a run stopped
    /// waits for it however long it takes, where it gives up on [`Parked::Busy`] once its wait
    /// has passed.
    Holding,
    /// The worker's thread is gone: nothing it holds can change any more.
    Ended,
}

impl Worker {
    /// Asks the worker to park (see the module): it answers once every order sent before
    /// this one is done, and this waits for the answer at most `wait`, so a worker stuck in a
    /// slow call never holds the session (its heartbeats, the bound of the handover, a second
    /// stop request). Only a closed worker ([`Worker::close`]) parks; one that takes the order
    /// after the wait parks then, and answers the next ask at once.
    pub fn park(&self, wait: Duration) -> Parked {
        self.ask_to_park(wait, false)
    }

    /// [`Worker::park`], whose answer [`Parked::Holding`] also has the runs the next process
    /// would destroy stopped, each `killed` with the detail `host-stop`
    /// ([`Lifecycle::stop_unadopted`]), so that a later ask finds none. Asking again is of no
    /// harm, and stops one that began to run since.
    pub fn park_stopping_vms(&self, wait: Duration) -> Parked {
        self.ask_to_park(wait, true)
    }

    fn ask_to_park(&self, wait: Duration, stop_vms: bool) -> Parked {
        let (done, answer) = sync_channel(1);
        let order = Order::Park { done, stop_vms };
        // A worker that is behind is asked again later. One that is gone, or ends before it
        // takes the order, drops the order and with it `done`, which the wait below reads.
        if let Err(TrySendError::Full(_)) = self.handle.orders.try_send(order) {
            return Parked::Busy;
        }
        match answer.recv_timeout(wait) {
            Ok(answer) => answer,
            Err(RecvTimeoutError::Timeout) => Parked::Busy,
            Err(RecvTimeoutError::Disconnected) => Parked::Ended,
        }
    }
}

/// Answers a park: parks for good when the worker is closed and `life` is quiet for a
/// handover, and returns [`Parked::Parked`] once the queue is gone. Otherwise it returns what it
/// answered, [`Parked::Holding`] when the worker is closed and `life` holds a run the next process
/// would not adopt, and [`Parked::Busy`] else. A
/// parked worker answers the settles of `queue` taken before the park (the step of the park
/// is theirs) and the orders it took with the park and had not done yet as it answers those
/// that come to the queue after them; one that does not park leaves them.
pub(super) fn park(
    life: &Lifecycle,
    shared: &Shared,
    done: &SyncSender<Parked>,
    queue: &mut Queue,
) -> Parked {
    let closed = shared.closed.load(Ordering::SeqCst);
    let ready = closed && life.quiet_for_handover();
    let answer = match ready {
        true => Parked::Parked,
        false if closed && life.holds_unadopted() => Parked::Holding,
        false => Parked::Busy,
    };
    let _ = done.send(answer);
    if ready {
        // A parked worker is never inside an order or a step: it is not stalled.
        shared.busy_until.store(0, Ordering::SeqCst);
        let settled = std::mem::take(&mut queue.settled).into_iter();
        let taken = std::mem::take(&mut queue.orders).into_iter();
        for order in settled.map(Order::Settle).chain(taken).chain(&queue.inbox) {
            match order {
                Order::Settle(done) => {
                    let _ = done.send(());
                }
                Order::Park { done, .. } => {
                    let _ = done.send(Parked::Parked);
                }
                _ => {}
            }
        }
    }
    answer
}
