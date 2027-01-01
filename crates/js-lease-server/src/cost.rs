//! What one request costs the server: the store statements it sent and the hand-offs it made to
//! the runtime's pool for blocking calls, counted as it is served ([`metered`]), and the route
//! layer and wrapper that serve a request under a count and tell the meter what it cost
//! ([`route`], [`served`]).
//!
//! A request is counted on whichever thread runs its part: while its future is polled, the
//! statements sent on the polling thread are its own (a poll runs one task on its thread), and
//! a call of [`crate::util::blocking`] made while it is polled hands the count on with the work,
//! so the statements the work sends on the pool's thread are its own too and the hand-off is
//! counted. Statements are counted as the Postgres store counts them
//! ([`js_state::postgres::sent_on_this_thread`]); a SQLite store counts none. Work a request
//! starts as a task of its own (a poke of the placement poller, a wake of a held beat) is not
//! the request's: it is the server's background work. A statement is counted by the same rule
//! as [`js_state::postgres::PostgresStore::statements`], over every Postgres store of the
//! process, so a request that dials a new connection is billed that connection's setup.
//!
//! A request is counted once it is answered: one whose future is dropped first (its client went
//! away, or its deadline passed) is not counted as served; the meter is told how long it had run
//! ([`crate::metrics::MetricsSink::request_abandoned`]), so a request a client's limit cut
//! short is seen. A host's own route counts a cordon and an uncordon apart from a read
//! ([`OWN_HOST_VERBS`]). A request is never served inside another's
//! count: the route layer is on the HTTP routers and the job service's calls are counted on the
//! job service's port, so no request is both.

use std::cell::RefCell;
use std::future::{Future, poll_fn};
use std::pin::pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use axum::extract::{MatchedPath, Request, State};
use axum::middleware::Next;
use axum::response::Response;
use js_state::postgres::sent_on_this_thread;

use crate::metrics::Meter;

/// What a request has spent so far.
#[derive(Debug, Default)]
pub(crate) struct Spent {
    statements: AtomicU64,
    hand_offs: AtomicU64,
}

/// What a request spent, read once it was answered.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(crate) struct Bill {
    /// The store statements it sent, each a round trip.
    pub(crate) statements: u64,
    /// The tasks it ran on the runtime's pool for blocking calls.
    pub(crate) hand_offs: u64,
}

impl Spent {
    fn bill(&self) -> Bill {
        Bill {
            statements: self.statements.load(Ordering::Relaxed),
            hand_offs: self.hand_offs.load(Ordering::Relaxed),
        }
    }
}

thread_local! {
    /// The count of the request this thread is working for now, if any.
    static SPENDING: RefCell<Option<Arc<Spent>>> = const { RefCell::new(None) };
}

/// The count `spent`, open on this thread until dropped: the statements the thread sends
/// meanwhile are added to it when it closes, and the count that was open before is open again.
pub(crate) struct Open {
    spent: Option<Arc<Spent>>,
    outer: Option<Arc<Spent>>,
    sent_before: u64,
}

/// Opens `spent` on this thread; with `None`, this thread works for no request until the
/// returned guard is dropped.
pub(crate) fn open(spent: Option<Arc<Spent>>) -> Open {
    let outer = SPENDING.with(|open| open.replace(spent.clone()));
    Open {
        spent,
        outer,
        sent_before: sent_on_this_thread(),
    }
}

impl Drop for Open {
    fn drop(&mut self) {
        if let Some(spent) = &self.spent {
            let sent = sent_on_this_thread().wrapping_sub(self.sent_before);
            spent.statements.fetch_add(sent, Ordering::Relaxed);
        }
        let outer = self.outer.take();
        SPENDING.with(|open| *open.borrow_mut() = outer);
    }
}

/// The count of the request this thread works for, with one more hand-off to the pool for
/// blocking calls counted on it: for [`crate::util::blocking`], which opens it on the pool's
/// thread around the work. `None` when the thread works for no request.
pub(crate) fn handing_off() -> Option<Arc<Spent>> {
    let spent = SPENDING.with(|open| open.borrow().clone());
    if let Some(spent) = &spent {
        spent.hand_offs.fetch_add(1, Ordering::Relaxed);
    }
    spent
}

/// Awaits `work` as one request: what it gave, and what it spent.
pub(crate) async fn metered<F: Future>(work: F) -> (F::Output, Bill) {
    let spent = Arc::new(Spent::default());
    let mut work = pin!(work);
    let done = poll_fn(|cx| {
        let _open = open(Some(Arc::clone(&spent)));
        work.as_mut().poll(cx)
    })
    .await;
    (done, spent.bill())
}

/// A request being served: dropped before its answer, it tells the meter how long it had run.
struct Serving<'a> {
    meter: &'a Meter,
    route: &'a str,
    began: Duration,
    answered: bool,
}

impl Drop for Serving<'_> {
    fn drop(&mut self) {
        if !self.answered {
            let took = self.meter.reading().saturating_sub(self.began);
            self.meter.sink().request_abandoned(self.route, took);
        }
    }
}

/// Awaits `work`, a request of `route`, as one request, and tells `meter` how long it took and
/// what it spent; what it gave. Dropped before `work` is done (the client went away), it tells
/// `meter` how long the request had run.
pub(crate) async fn served<F: Future>(meter: &Meter, route: &str, work: F) -> F::Output {
    let mut serving = Serving {
        meter,
        route,
        began: meter.reading(),
        answered: false,
    };
    let ((done, bill), took) = meter.timed_await(metered(work)).await;
    serving.answered = true;
    meter.sink().request_served(route, took, bill);
    done
}

/// The template of a host's own routes, whose last path segment is the host id with a verb
/// after a colon for a cordon or an uncordon (`/v1/hosts/burst-1:cordon`).
const OWN_HOST: &str = "/v1/hosts/{target}";

/// The verbs of [`OWN_HOST`] and the routes their requests are counted under: a read keeps the
/// template.
const OWN_HOST_VERBS: [(&str, &str); 2] = [
    (":cordon", "/v1/hosts/{target}:cordon"),
    (":uncordon", "/v1/hosts/{target}:uncordon"),
];

/// The route a request of `path` that matched `template` is counted under: the template, with
/// the verb of a host's own call. Every value is written in this code, never the client's.
fn route_of<'a>(template: &'a str, path: &str) -> &'a str {
    let verb = OWN_HOST_VERBS
        .iter()
        .find(|(verb, _)| template == OWN_HOST && path.ends_with(verb));
    verb.map_or(template, |(_, route)| route)
}

/// The layer of a router's routes: serves each request of a route as one request of that
/// route, by its path template (such as `/v1/agent/heartbeat`; a host's own cordon and uncordon
/// with their verb, [`route_of`]), counted by `meter`. A request no route matched is not
/// counted (a route layer runs for matched routes alone).
pub(crate) async fn route(
    State(meter): State<Meter>,
    path: MatchedPath,
    request: Request,
    next: Next,
) -> Response {
    let route = route_of(path.as_str(), request.uri().path()).to_owned();
    served(&meter, &route, next.run(request)).await
}

#[cfg(test)]
#[path = "cost_tests.rs"]
mod tests;
