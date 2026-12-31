//! What the server's requests cost, by route, and how long its placement passes took with the
//! queued jobs each examined and placed: the families a rate of which says where the server's
//! cores go.
//!
//! A route is the path template of an HTTP route (such as `/v1/agent/heartbeat`), or the
//! name of a job service call (such as `GetJob`, over gRPC and the HTTP/JSON gateway alike):
//! names written in the server's code, so the label never takes a value of a client's choosing.
//! Each request is counted once it is answered ([`crate::cost`]): how long it took (a held
//! heartbeat or dispatch poll includes its hold), the store statements it sent and the tasks it
//! ran on the runtime's pool for blocking calls.

use std::collections::BTreeMap;
use std::fmt::Write;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, PoisonError};
use std::time::Duration;

use super::render::{family, label, seconds};
use super::{Bound, Histogram};
use crate::cost::Bill;

/// The buckets of a request, and of a placement pass: from a millisecond to ten seconds, past
/// the longest hold of a heartbeat or a dispatch poll.
const REQUEST: &[Bound] = &[
    Bound {
        upto: Duration::from_millis(1),
        le: "0.001",
    },
    Bound {
        upto: Duration::from_micros(2_500),
        le: "0.0025",
    },
    Bound {
        upto: Duration::from_millis(5),
        le: "0.005",
    },
    Bound {
        upto: Duration::from_millis(10),
        le: "0.01",
    },
    Bound {
        upto: Duration::from_millis(25),
        le: "0.025",
    },
    Bound {
        upto: Duration::from_millis(50),
        le: "0.05",
    },
    Bound {
        upto: Duration::from_millis(100),
        le: "0.1",
    },
    Bound {
        upto: Duration::from_millis(250),
        le: "0.25",
    },
    Bound {
        upto: Duration::from_millis(500),
        le: "0.5",
    },
    Bound {
        upto: Duration::from_secs(1),
        le: "1",
    },
    Bound {
        upto: Duration::from_millis(2_500),
        le: "2.5",
    },
    Bound {
        upto: Duration::from_secs(5),
        le: "5",
    },
    Bound {
        upto: Duration::from_secs(10),
        le: "10",
    },
];

/// A placement pass: the one the tick runs whatever changed, or the one a submit's or a
/// heartbeat's poke runs, which is skipped when nothing it depends on changed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum PlacementPass {
    /// [`crate::agents::Agents::place_jobs`].
    Always,
    /// [`crate::agents::Agents::place_jobs_if_changed`].
    IfChanged,
}

/// The placement passes, in the order they are written, as the metric spells them.
const PLACEMENT_PASSES: [&str; 2] = ["always", "if-changed"];

/// The queued jobs one placement pass examined (every job the job tables it took hold queued,
/// or only the jobs queued since the last pass when it walked those alone; none for a pass that
/// was skipped or whose read failed) and placed (each placement it committed).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(crate) struct PassJobs {
    /// The queued jobs the pass examined.
    pub(crate) examined: usize,
    /// The queued jobs the pass placed.
    pub(crate) placed: usize,
}

fn pass_slot(pass: PlacementPass) -> usize {
    match pass {
        PlacementPass::Always => 0,
        PlacementPass::IfChanged => 1,
    }
}

/// What the requests of one route have cost.
#[derive(Debug)]
struct RouteSeen {
    took: Histogram,
    statements: u64,
    hand_offs: u64,
}

impl RouteSeen {
    fn count(&mut self, took: Duration, bill: Bill) {
        self.took.observe(took);
        self.statements = self.statements.saturating_add(bill.statements);
        self.hand_offs = self.hand_offs.saturating_add(bill.hand_offs);
    }
}

/// The requests counted by route, and the placement passes timed by kind, with the queued jobs
/// they examined and placed.
#[derive(Debug)]
pub(crate) struct Requests {
    routes: Mutex<BTreeMap<String, RouteSeen>>,
    /// How long the requests dropped before their answer had run, by route.
    abandoned: Mutex<BTreeMap<String, Histogram>>,
    passes: [Histogram; 2],
    examined: [AtomicU64; 2],
    placed: [AtomicU64; 2],
}

impl Default for Requests {
    fn default() -> Self {
        Self {
            routes: Mutex::default(),
            abandoned: Mutex::default(),
            passes: std::array::from_fn(|_| Histogram::new(REQUEST)),
            examined: Default::default(),
            placed: Default::default(),
        }
    }
}

/// Adds `count` to `counter`.
fn add(counter: &AtomicU64, count: usize) {
    let count = u64::try_from(count).unwrap_or(u64::MAX);
    counter.fetch_add(count, Ordering::Relaxed);
}

impl Requests {
    /// Counts a request of `route` that took `took` and spent `bill`.
    pub(crate) fn served(&self, route: &str, took: Duration, bill: Bill) {
        let mut routes = self.routes.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(seen) = routes.get_mut(route) {
            seen.count(took, bill);
            return;
        }
        let mut seen = RouteSeen {
            took: Histogram::new(REQUEST),
            statements: 0,
            hand_offs: 0,
        };
        seen.count(took, bill);
        routes.insert(route.to_owned(), seen);
    }

    /// Times a request of `route` dropped before its answer after it had run `took`.
    pub(crate) fn abandoned(&self, route: &str, took: Duration) {
        let mut routes = self
            .abandoned
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        let seen = routes.entry(route.to_owned());
        seen.or_insert_with(|| Histogram::new(REQUEST))
            .observe(took);
    }

    /// Times a placement pass of kind `pass` that took `took`, and counts the queued jobs it
    /// examined and placed, `jobs`.
    pub(crate) fn placement_pass(&self, pass: PlacementPass, took: Duration, jobs: PassJobs) {
        let slot = pass_slot(pass);
        self.passes[slot].observe(took);
        add(&self.examined[slot], jobs.examined);
        add(&self.placed[slot], jobs.placed);
    }
}

/// Writes the families of `requests` to `out`: the requests, their time, statements and
/// hand-offs by route (a route with no request yet has no series), and the placement passes'
/// time and the queued jobs they examined and placed, by kind.
pub(super) fn write(out: &mut String, requests: &Requests) {
    let routes = requests
        .routes
        .lock()
        .unwrap_or_else(PoisonError::into_inner);
    let name = "js_requests_total";
    let help = "Requests the server answered, by route (one whose client went away before its answer is not counted): an HTTP route's path template or a job service call's name (over gRPC and the HTTP/JSON gateway alike). A request no route matched is not counted.";
    family(out, name, "counter", help);
    for (route, seen) in routes.iter() {
        let count = seen.took.read().1;
        let _ = writeln!(out, "{name}{{route=\"{}\"}} {count}", label(route));
    }
    let name = "js_request_duration_seconds";
    let help = "How long each request took to answer, by route; a held heartbeat or dispatch poll includes its hold.";
    family(out, name, "histogram", help);
    for (route, seen) in routes.iter() {
        series(out, name, ("route", &label(route)), &seen.took);
    }
    let name = "js_request_statements_total";
    let help = "Store statements the requests of each route sent, each a round trip, counted by the rule of js_store_statements_total; over the requests of the route, the statements a request costs. Work a request hands to a task of its own (a placement pass it pokes) is not counted here.";
    family(out, name, "counter", help);
    for (route, seen) in routes.iter() {
        let count = seen.statements;
        let _ = writeln!(out, "{name}{{route=\"{}\"}} {count}", label(route));
    }
    let name = "js_request_blocking_tasks_total";
    let help = "Tasks the requests of each route ran on the runtime's pool for blocking calls, each a hand-off to a thread of that pool and back, counted by the rule of js_blocking_tasks_total.";
    family(out, name, "counter", help);
    for (route, seen) in routes.iter() {
        let count = seen.hand_offs;
        let _ = writeln!(out, "{name}{{route=\"{}\"}} {count}", label(route));
    }
    drop(routes);
    let name = "js_request_abandoned_seconds";
    let help = "How long each request whose client went away before its answer (it gave up waiting, or its connection ended) had run when it was dropped, by route as js_requests_total names it; such a request is counted here and not in the families above. A route with none has no series.";
    family(out, name, "histogram", help);
    let abandoned = requests
        .abandoned
        .lock()
        .unwrap_or_else(PoisonError::into_inner);
    for (route, took) in abandoned.iter() {
        series(out, name, ("route", &label(route)), took);
    }
    drop(abandoned);
    let name = "js_placement_pass_duration_seconds";
    let help = "How long each placement pass took, from the read of the hosts to its last commit, by pass: always (the tick's, run whatever changed) or if-changed (a submit's or a heartbeat's, which reads the hosts and is then skipped when nothing it depends on changed, and walks only the jobs queued since the last pass when they are all that changed).";
    family(out, name, "histogram", help);
    for (pass, histogram) in PLACEMENT_PASSES.iter().zip(&requests.passes) {
        series(out, name, ("pass", pass), histogram);
    }
    let name = "js_placement_pass_jobs_examined_total";
    let help = "Queued jobs the placement passes examined, by pass: each pass that ran counts every job queued in the job tables it took, placed or not, or, when an if-changed pass walked only the jobs queued since the last pass, those; an if-changed pass that was skipped, and a pass whose read failed, count none. Over js_placement_pass_duration_seconds_count, the queued jobs a pass examines.";
    pass_counters(out, (name, help), &requests.examined);
    let name = "js_placement_pass_jobs_placed_total";
    let help = "Queued jobs the placement passes placed, by pass: each placement a pass committed.";
    pass_counters(out, (name, help), &requests.placed);
}

/// The counter family `name`, with its help, of `counts`, one line for each placement pass.
fn pass_counters(out: &mut String, (name, help): (&str, &str), counts: &[AtomicU64; 2]) {
    family(out, name, "counter", help);
    for (pass, count) in PLACEMENT_PASSES.iter().zip(counts) {
        let count = count.load(Ordering::Relaxed);
        let _ = writeln!(out, "{name}{{pass=\"{pass}\"}} {count}");
    }
}

/// The series of `histogram` under the label `name="value"` of `(name, value)`, with no family
/// lines.
pub(super) fn series(
    out: &mut String,
    family: &str,
    (name, value): (&str, &str),
    histogram: &Histogram,
) {
    let (below, count, sum_micros) = histogram.read();
    for (le, seen) in below {
        let _ = writeln!(
            out,
            "{family}_bucket{{{name}=\"{value}\",le=\"{le}\"}} {seen}"
        );
    }
    let sum = Duration::from_micros(sum_micros);
    let _ = writeln!(
        out,
        "{family}_bucket{{{name}=\"{value}\",le=\"+Inf\"}} {count}"
    );
    let _ = writeln!(out, "{family}_sum{{{name}=\"{value}\"}} {}", seconds(sum));
    let _ = writeln!(out, "{family}_count{{{name}=\"{value}\"}} {count}");
}
