//! The operator's settlement of a host with no `node/` row, asked through the server's router
//! with the client token, over a server holding the job tables on one manual clock while the
//! brake on mass absence holds. Nothing sleeps.

use std::sync::Arc;

use axum::body::{Body, to_bytes};
use axum::http::{Request, StatusCode, header};
use js_jobs::{AllocationStep, EndReason, JobSpec, JobState};
use js_types::{HostId, RetryPolicy};
use serde_json::{Value, json};
use tower::ServiceExt;

use crate::agent_api::job_rig::{self, BOOKED, Rig, clocked_rig, placed, spec};
use crate::api::{Shared, router};
use crate::config::parse_token;
use crate::job_expiry::JobLimits;

/// The client token of the servers here.
const TOKEN: [u8; 40] = [b'q'; 40];

/// What the router over `rig`'s agent side answers a settlement of `host` asked with
/// `authorization`: the status and the JSON body (`null` for an empty one).
async fn settle(rig: &Rig, host: &str, authorization: Option<String>) -> (StatusCode, Value) {
    let shared = Arc::new(Shared::new(
        parse_token(&TOKEN).unwrap(),
        Arc::clone(&rig.agents),
    ));
    let mut request = Request::post(format!("/v1/hosts/{host}/absent/settle"));
    if let Some(value) = authorization {
        request = request.header(header::AUTHORIZATION, value);
    }
    let answer = router(shared, false)
        .oneshot(request.body(Body::empty()).unwrap())
        .await
        .unwrap();
    let status = answer.status();
    let bytes = to_bytes(answer.into_body(), 1 << 20).await.unwrap();
    let body = serde_json::from_slice(&bytes).unwrap_or(Value::Null);
    (status, body)
}

/// The spec of the tests' jobs: a retry policy of one attempt, the opt-out of the farm's
/// default requeue, so a job whose host is settled is lost rather than queued again.
fn once() -> JobSpec {
    let one = RetryPolicy {
        max_attempts: 1,
        initial_backoff: None,
        max_backoff: None,
    };
    JobSpec {
        retry: Some(one),
        ..spec()
    }
}

/// The client token as a bearer.
fn bearer() -> Option<String> {
    Some(format!(
        "Bearer {}",
        String::from_utf8(TOKEN.to_vec()).unwrap()
    ))
}

// Three hosts hold a job each and none has a row, so the brake holds and the pass ends
// nothing. The operator settles `host-1` by name: its job is lost, its allocation freed for
// the host's absence, and the answer names it; the other two keep theirs, and the next pass
// still holds them (two of two remaining are absent). Asking again answers that nothing is
// held. Catches an operator's call that the brake holds back, one that settles every held
// host, and one that settles a host twice.
#[tokio::test]
async fn an_operator_settles_a_named_host_under_the_brake() {
    let rig = clocked_rig("absent_settle", false, JobLimits::DEFAULT);
    let ids: Vec<_> = (0..3)
        .map(|at| {
            let (id, host) = (format!("job-{at}"), format!("host-{at}"));
            placed(&rig.jobs, &id, &host, once(), BOOKED).0.id
        })
        .collect();
    rig.agents.job_pass();
    let placed = (JobState::Placed, AllocationStep::Booked);
    assert!(ids.iter().all(|id| rig.states(id) == placed));

    let answer = settle(&rig, "host-1", bearer()).await;
    let lost = json!({"host": "host-1", "lost": [ids[1].to_string()]});
    assert_eq!(answer, (StatusCode::OK, lost));
    assert_eq!(rig.states(&ids[1]), (JobState::Lost, AllocationStep::Freed));
    assert_eq!(
        rig.allocation(&ids[1]).end_reason,
        Some(EndReason::HostAbsent)
    );
    rig.agents.job_pass();
    for id in [&ids[0], &ids[2]] {
        assert_eq!(rig.states(id), placed);
    }

    let again = settle(&rig, "host-1", bearer()).await;
    let nothing = json!({"error": "nothing-held"});
    assert_eq!(again, (StatusCode::NOT_FOUND, nothing));
}

// Every refusal of the route, each writing nothing: no token is a 401; a name that is no host
// id is a 404 `unknown-host`; a host with a row is a 409 `host-present`; a store that fails is
// a 503 `state-write-failed`; a server without the job service is a 404 `unknown-host`.
// Catches a settlement of a present host, a route open without the token, and a store failure
// answered as a settlement.
#[tokio::test]
async fn the_route_refuses_without_writing() {
    let mut rig = clocked_rig("absent_refusals", false, JobLimits::DEFAULT);
    rig.register("host-a", true);
    let on_a = rig.place("job-a", "host-a");
    let absent = rig.place("job-b", "host-b");
    let placed = (JobState::Placed, AllocationStep::Booked);

    assert_eq!(
        settle(&rig, "host-b", None).await.0,
        StatusCode::UNAUTHORIZED
    );
    let unknown = json!({"error": "unknown-host"});
    assert_eq!(
        settle(&rig, "Host-B", bearer()).await,
        (StatusCode::NOT_FOUND, unknown.clone())
    );
    let present = json!({"error": "host-present"});
    assert_eq!(
        settle(&rig, "host-a", bearer()).await,
        (StatusCode::CONFLICT, present)
    );
    rig.store.fail_read_after(0);
    let failed = json!({"error": "state-write-failed"});
    assert_eq!(
        settle(&rig, "host-b", bearer()).await,
        (StatusCode::SERVICE_UNAVAILABLE, failed)
    );
    assert_eq!(rig.states(&on_a), placed);
    assert_eq!(rig.states(&absent), placed);

    let without = job_rig::rig("absent_no_tables", false);
    assert_eq!(
        settle(&without, "host-b", bearer()).await,
        (StatusCode::NOT_FOUND, unknown)
    );
}

// A hello of the host lands between the settlement's read of its row and its first commit:
// the commit checks the row still absent, so it conflicts, the answer is 409 `row-moved`, and
// the host's job is kept for its first listing to judge. Catches a settlement whose commits do
// not check the host's row.
#[tokio::test]
async fn a_hello_during_the_settlement_is_a_moved_row() {
    let rig = clocked_rig("absent_moved", false, JobLimits::DEFAULT);
    let id = rig.place("job-a", "host-a");
    let inner: Arc<dyn js_state::Store> = rig.store.inner();
    let other =
        js_jobs::JobStore::new(Arc::new(inner), crate::job_store::ServerIds::random()).unwrap();
    let host = HostId::new("host-a").unwrap();
    rig.store.before_next(move || {
        let hello = js_jobs::NodeHello {
            session: None,
            pool: "burst".to_owned(),
            claim: None,
            shape: None,
            labels: std::collections::BTreeMap::new(),
            phase: js_agent_wire::Phase::Serving,
            agent_process: None,
            agent_version: None,
            swap_bytes: None,
            agent_start_secs: None,
            silence_limit_ms: None,
        };
        other.hello_node(&host, &hello).unwrap();
    });
    let moved = json!({"error": "row-moved"});
    assert_eq!(
        settle(&rig, "host-a", bearer()).await,
        (StatusCode::CONFLICT, moved)
    );
    assert_eq!(rig.states(&id), (JobState::Placed, AllocationStep::Booked));
}
