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

use std::sync::mpsc::Receiver;

use super::{CALLS_PER_START, Order, QUEUE, Shared};

/// `first`, the order the worker's wait took (none when the wait ended without one), and
/// every order waiting in `inbox` behind it, at most [`QUEUE`], in the order they came. Each
/// one taken made room in the queue, which the waiters for room hear (module `delivery`).
pub(super) fn with_waiting(
    first: Option<Order>,
    inbox: &Receiver<Order>,
    shared: &Shared,
) -> Vec<Order> {
    let waiting = std::iter::from_fn(|| inbox.try_recv().ok()).take(QUEUE);
    first
        .into_iter()
        .chain(waiting)
        .inspect(|_| shared.took(true))
        .collect()
}

/// The calls to the runtime `order` may make: [`CALLS_PER_START`] for each command of a
/// reply, none for any other order.
pub(super) fn calls(order: &Order) -> usize {
    match order {
        Order::Reply { reply, .. } => reply.commands.len().saturating_mul(CALLS_PER_START),
        _ => 0,
    }
}
