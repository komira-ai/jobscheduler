//! The orders that wait in the worker's queue, taken together before one step.
//!
//! A step of the lifecycle goes over every job of the host (its poll, its cleanup, the
//! records it writes), and the worker used to make one after every order it took. So `n`
//! orders queued behind a long step cost `n` steps, a reply that waited at the back of the
//! queue waited for all of them, and every reply, ring and resent start that arrived meanwhile
//! added one more. The worker now takes every order that waits when it takes one (at most
//! [`QUEUE`] more), applies them in the order they came, and steps once: a start in the queue
//! waits for the step under way and the applies of the orders before it, whatever the number
//! of orders queued.

use std::collections::VecDeque;
use std::sync::mpsc::{Receiver, SyncSender};

use super::{CALLS_PER_START, Order, QUEUE, Shared};

/// The worker's queue, the orders it took from it and has not done, and the settles it holds
/// until its step. The worker's thread makes it before its end mark, so a worker that dies
/// drops it after the mark: its receiver first, which a sender then finds gone, then the
/// orders it took, each as an order left in the queue was dropped. A caller whose order the
/// dead worker never answered finds the mark set and the queue gone.
pub(super) struct Queue {
    /// Where the session's orders arrive.
    pub(super) inbox: Receiver<Order>,
    /// The orders taken and not done yet, in the order they came.
    pub(super) orders: VecDeque<Order>,
    /// The settles of the orders done, answered after the step that follows them.
    pub(super) settled: Vec<SyncSender<()>>,
}

impl Queue {
    /// The queue whose orders arrive at `inbox`, with nothing taken.
    pub(super) fn new(inbox: Receiver<Order>) -> Self {
        Self {
            inbox,
            orders: VecDeque::new(),
            settled: Vec::new(),
        }
    }

    /// Takes `first`, the order the worker's wait took (none when the wait ended without
    /// one), and every order waiting behind it, at most [`QUEUE`], in the order they came.
    /// Each one taken made room in the queue, which the waiters for room hear (module
    /// `delivery`).
    pub(super) fn take(&mut self, first: Option<Order>, shared: &Shared) {
        let inbox = &self.inbox;
        let waiting = std::iter::from_fn(|| inbox.try_recv().ok()).take(QUEUE);
        let taken = first.into_iter().chain(waiting);
        self.orders.extend(taken.inspect(|_| shared.took(true)));
    }
}

/// The calls to the runtime `order` may make: [`CALLS_PER_START`] for each command of a
/// reply, none for any other order.
pub(super) fn calls(order: &Order) -> usize {
    match order {
        Order::Reply { reply, .. } => reply.commands.len().saturating_mul(CALLS_PER_START),
        _ => 0,
    }
}
