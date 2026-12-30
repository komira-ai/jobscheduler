//! What a request is billed: the statements a real Postgres store sends for it on the task that
//! serves it and on the pool for blocking calls, its hand-offs to that pool, and nothing that
//! another request or no request sent. The meter's clock moves 5 ms at each reading, so a
//! request took exactly 5 ms, and nothing here sleeps.

use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use axum::Router;
use axum::body::Body;
use axum::http::{Request, StatusCode};
use axum::middleware::from_fn_with_state;
use axum::routing::get;
use js_state::Store;
use js_state::postgres::{PostgresConfig, PostgresStore, TestDatabase, test_database};
use js_types::Monotonic;
use tower::ServiceExt;

use super::*;
use crate::metrics::{Recorder, rendered};
use crate::util::blocking;

/// The meter's clock: each reading is 5 ms after the one before it.
#[derive(Debug, Default)]
struct Stepping(Mutex<Duration>);

impl Monotonic for Stepping {
    fn reading(&self) -> Duration {
        let mut at = self.0.lock().unwrap();
        *at += Duration::from_millis(5);
        *at
    }
}

/// A store over a database of its own, with one read made so that its connection is open and
/// a later read sends one statement and nothing else; the database's guard, bound first, is
/// dropped after the store.
fn store() -> (TestDatabase, Arc<PostgresStore>) {
    let database = test_database();
    let config = PostgresConfig::parse(&database.url()).unwrap();
    let store = PostgresStore::open(&config).unwrap();
    assert_eq!(store.get("cost/warm").unwrap(), None);
    (database, Arc::new(store))
}

/// A runtime as the program builds: several workers and a pool for blocking calls, where a
/// store call made on a task runs in place on the worker.
fn runtime() -> tokio::runtime::Runtime {
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .build()
        .unwrap()
}

/// Asserts that a request is billed the statement its task sent in place and the two its work
/// handed to the pool for blocking calls sent there, with that one hand-off, and that the bills
/// add up to what the store counted. It catches a bill that counts only the polling thread (it
/// would miss the pool's two) or only the pool (it would miss the one in place), and a hand-off
/// not counted.
#[test]
fn a_request_is_billed_what_it_sends_on_its_task_and_on_the_pool() {
    let (_database, store) = store();
    runtime().block_on(async {
        let sent = store.statements();
        let ((), in_place) = metered(async {
            assert_eq!(store.get("cost/here").unwrap(), None);
        })
        .await;
        let pooled = Arc::clone(&store);
        let ((), handed) = metered(blocking(move || {
            assert_eq!(pooled.get("cost/a").unwrap(), None);
            assert_eq!(pooled.get("cost/b").unwrap(), None);
        }))
        .await;
        let billed = Bill {
            statements: 1,
            hand_offs: 0,
        };
        assert_eq!(in_place, billed);
        let billed = Bill {
            statements: 2,
            hand_offs: 1,
        };
        assert_eq!(handed, billed);
        assert_eq!(store.statements() - sent, 3);
    });
}

/// Asserts that two requests polled by one task in turn are each billed their own statements
/// and hand-offs and not the other's, and that a hand-off made outside any request is billed to
/// none, though the store counts its statement: the two bills and that one statement add up to
/// what the store counted, whichever request dialled a second connection. It catches a count left open on a thread past
/// the poll that opened it, which would bill one request the other's work, and a hand-off that
/// takes up the count of whatever ran on its thread before.
#[test]
fn a_request_is_billed_its_own_work_and_no_one_elses() {
    let (_database, store) = store();
    runtime().block_on(async {
        let sent = store.statements();
        let outside = Arc::clone(&store);
        let read = blocking(move || outside.get("cost/outside").unwrap()).await;
        assert_eq!(read, None);
        let (first, second) = (Arc::clone(&store), Arc::clone(&store));
        let two = async move {
            let again = Arc::clone(&first);
            blocking(move || first.get("cost/one").unwrap()).await;
            tokio::task::yield_now().await;
            blocking(move || again.get("cost/two").unwrap()).await;
        };
        let one = async move {
            tokio::task::yield_now().await;
            second.get("cost/three").unwrap();
        };
        let (((), two), ((), one)) = tokio::join!(metered(two), metered(one));
        // A read that finds the one idle connection lent to the other request dials another,
        // and is billed that connection's setup too, so the bills are read against what the
        // store counted: with the read made outside any request, they add up to it exactly.
        assert_eq!((two.hand_offs, one.hand_offs), (2, 0));
        assert!(
            two.statements >= 2 && one.statements >= 1,
            "{two:?} {one:?}"
        );
        let counted = store.statements() - sent;
        assert_eq!(1 + two.statements + one.statements, counted);
    });
}

/// Asserts that a count opened inside another is the thread's until it closes, and the outer
/// one is open again after it; that none is open once the outer one closes; and that a count
/// whose work panicked is closed all the same. It catches a guard that leaves the thread
/// working for a request after it closed, which would bill that request whatever ran on the
/// thread next.
#[test]
fn a_count_inside_another_reopens_the_outer_and_a_panic_closes_it() {
    let outer = Arc::new(Spent::default());
    {
        let _outer = open(Some(Arc::clone(&outer)));
        {
            let _none = open(None);
            assert!(handing_off().is_none());
        }
        assert!(handing_off().is_some());
    }
    assert!(handing_off().is_none());
    let billed = Bill {
        statements: 0,
        hand_offs: 1,
    };
    assert_eq!(outer.bill(), billed);
    let failing = Arc::new(Spent::default());
    let failed = catch_unwind(AssertUnwindSafe(|| {
        let _open = open(Some(Arc::clone(&failing)));
        panic!("the work fails");
    }));
    assert!(failed.is_err());
    assert!(handing_off().is_none());
}

/// A recorder, and a meter that counts on it with [`Stepping`].
fn meter() -> (Arc<Recorder>, Meter) {
    let recorder = Arc::new(Recorder::default());
    let meter = Meter::new(recorder.clone(), Arc::new(Stepping::default()));
    (recorder, meter)
}

/// The lines of `text` that hold `route`'s series of the request families, in order.
fn route_lines<'a>(text: &'a str, route: &str) -> Vec<&'a str> {
    let label = format!("{{route=\"{route}\"}}");
    let lines = text.lines().filter(|line| line.contains(&label));
    lines.collect()
}

/// Asserts that a request served under a route gives what its work gave and is counted under
/// that route: one request of 5 ms, no statement and one hand-off. It catches a request that
/// is not told to the meter, told under another route, or told without its bill.
#[test]
fn a_served_request_is_told_to_the_meter_with_its_route_time_and_bill() {
    let (recorder, meter) = meter();
    let gave = runtime().block_on(served(&meter, "/v1/test", async { blocking(|| 7).await }));
    assert_eq!(gave, 7);
    let text = rendered(&recorder);
    assert_eq!(
        route_lines(&text, "/v1/test"),
        [
            "js_requests_total{route=\"/v1/test\"} 1",
            "js_request_duration_seconds_sum{route=\"/v1/test\"} 0.005",
            "js_request_duration_seconds_count{route=\"/v1/test\"} 1",
            "js_request_statements_total{route=\"/v1/test\"} 0",
            "js_request_blocking_tasks_total{route=\"/v1/test\"} 1",
        ]
    );
}

/// Asserts that the route layer counts each request of a route under its path template, two
/// requests of two paths of one template under that one template, and no request that no route
/// matched. It catches a layer that labels a request by its path (a value of the client's
/// choosing, without bound) and one that counts the fallback's answers.
#[test]
fn the_route_layer_counts_a_route_by_its_template_and_not_the_unmatched() {
    let (recorder, meter) = meter();
    let app = Router::new()
        .route("/v1/things/{thing}", get(|| async { "thing" }))
        .fallback(|| async { StatusCode::NOT_FOUND })
        .route_layer(from_fn_with_state(meter, route));
    runtime().block_on(async {
        for path in ["/v1/things/a", "/v1/things/b", "/nowhere"] {
            let request = Request::get(path).body(Body::empty()).unwrap();
            let answer = app.clone().oneshot(request).await.unwrap();
            let expected = match path {
                "/nowhere" => StatusCode::NOT_FOUND,
                _ => StatusCode::OK,
            };
            assert_eq!(answer.status(), expected);
        }
    });
    let text = rendered(&recorder);
    let template = route_lines(&text, "/v1/things/{thing}");
    assert_eq!(
        template[0],
        "js_requests_total{route=\"/v1/things/{thing}\"} 2"
    );
    assert!(!text.contains("/nowhere"), "{text}");
    assert!(!text.contains("/v1/things/a"), "{text}");
}

/// Asserts that a request dropped before its answer (its client went away) is timed under its
/// route as abandoned, for how long it had run, and is not counted as served. It catches a
/// meter that never hears of such a request: a host's own call that the agent's limit cut
/// short would then leave no trace on the metrics page.
#[test]
fn a_request_dropped_before_its_answer_is_timed_as_abandoned_under_its_route() {
    let (recorder, meter) = meter();
    let mut cx = std::task::Context::from_waker(std::task::Waker::noop());
    let mut serving = Box::pin(served(&meter, "/v1/test", std::future::pending::<()>()));
    assert!(serving.as_mut().poll(&mut cx).is_pending());
    drop(serving);
    let text = rendered(&recorder);
    assert_eq!(
        route_lines(&text, "/v1/test"),
        [
            "js_request_abandoned_seconds_sum{route=\"/v1/test\"} 0.01",
            "js_request_abandoned_seconds_count{route=\"/v1/test\"} 1",
        ]
    );
}

/// Asserts that a request dropped before its answer under the meter that counts nothing is
/// dropped without a fault: the sink's default takes the event and counts nothing. It catches a
/// default that would fail a server that runs with metrics off when a client goes away.
#[test]
fn a_request_dropped_under_the_meter_that_counts_nothing_is_let_go() {
    let mut cx = std::task::Context::from_waker(std::task::Waker::noop());
    let mut serving = Box::pin(served(
        Meter::off(),
        "/v1/test",
        std::future::pending::<()>(),
    ));
    assert!(serving.as_mut().poll(&mut cx).is_pending());
    drop(serving);
    let gave = runtime().block_on(served(Meter::off(), "/v1/test", async { 7 }));
    assert_eq!(gave, 7);
}

/// Asserts that the route layer counts a host's own read under its template and its cordon and
/// uncordon under the template with their verb, and a verb it does not know under the template.
/// It catches a layer that counts the three calls of the update hook as one route, so that a
/// slow cordon could not be told from a quick read, and one that takes a verb from the client.
#[test]
fn a_hosts_own_cordon_and_uncordon_are_counted_apart_from_its_read() {
    let (recorder, meter) = meter();
    let app = Router::new()
        .route(
            "/v1/hosts/{target}",
            get(|| async { "read" }).post(|| async { "done" }),
        )
        .route_layer(from_fn_with_state(meter, route));
    let calls = [
        ("GET", "/v1/hosts/a"),
        ("POST", "/v1/hosts/a:cordon"),
        ("POST", "/v1/hosts/a:uncordon"),
        ("POST", "/v1/hosts/a:other"),
    ];
    runtime().block_on(async {
        for (method, path) in calls {
            let request = Request::builder().method(method).uri(path);
            let request = request.body(Body::empty()).unwrap();
            let answer = app.clone().oneshot(request).await.unwrap();
            assert_eq!(answer.status(), StatusCode::OK, "{path}");
        }
    });
    let text = rendered(&recorder);
    let served = |route: &str| route_lines(&text, route)[0].to_owned();
    assert_eq!(
        [
            served("/v1/hosts/{target}"),
            served("/v1/hosts/{target}:cordon"),
            served("/v1/hosts/{target}:uncordon"),
        ],
        [
            "js_requests_total{route=\"/v1/hosts/{target}\"} 2",
            "js_requests_total{route=\"/v1/hosts/{target}:cordon\"} 1",
            "js_requests_total{route=\"/v1/hosts/{target}:uncordon\"} 1",
        ]
    );
    assert!(!text.contains(":other"), "{text}");
}
