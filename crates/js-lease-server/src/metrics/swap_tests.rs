//! The swap in use a host reports in its heartbeat's load, as `GET /metrics` answers it: from
//! the beat the route took, through the registry and the scrape, to the host's
//! `js_host_swap_used_bytes` series.

use std::net::SocketAddr;
use std::sync::Arc;

use axum::body::{Body, Bytes, to_bytes};
use axum::extract::ConnectInfo;
use axum::http::{Request as HttpRequest, StatusCode};
use js_agent_wire::{LoadDrops, NodeLoad};
use tower::ServiceExt;

use super::tests::shared_over;
use super::*;
use crate::agent_api::job_rig::{FakeAgent, Rig, rig};

/// A load with the sequence `seq` whose swap in use is `swapped`.
fn load(seq: u64, swapped: Option<u64>) -> NodeLoad {
    NodeLoad {
        seq,
        mono_usec: 1_000_000 * seq,
        cpu_usage_usec: 0,
        host_cpu_usec: None,
        host_cpu_pressure_some_usec: None,
        actions_oom_events: None,
        working_set_bytes: 1 << 30,
        active_file_bytes: 0,
        host_nonfile_bytes: Some(2 << 30),
        host_swap_used_bytes: swapped,
        jobs_memory_bytes: None,
        nonjob_memory_bytes: None,
        agent_rss_bytes: None,
        actions_cpu_limited: false,
        covered: Vec::new(),
        clocks: Vec::new(),
        minutes: Vec::new(),
        second_cpu_millis: Vec::new(),
        second_cpu_pressure_some_permille: Vec::new(),
        dropped: LoadDrops::default(),
    }
}

/// The heartbeat of `host` carrying `load`, answered by the route of `rig`.
async fn beat_with(rig: &Rig, host: &str, load: NodeLoad) {
    let mut beat = rig.heartbeat(&FakeAgent::new(host), None);
    beat.load = Some(load);
    let body = Bytes::from(serde_json::to_vec(&beat).unwrap());
    rig.beat_body(body, None).await.unwrap();
}

/// The `js_host_swap_used_bytes` series of the answer of `rig`'s metrics router to a private
/// peer's `GET /metrics`.
async fn swap_series(rig: &Rig) -> Vec<String> {
    let procfs = super::process_tests::procfs("swap");
    let process = super::Process::start(&procfs);
    let app = router(shared_over(rig), Arc::new(Recorder::default()), process);
    let mut request = HttpRequest::get("/metrics").body(Body::empty()).unwrap();
    let peer: SocketAddr = "10.0.0.9:4000".parse().unwrap();
    request.extensions_mut().insert(ConnectInfo(peer));
    let reply = app.oneshot(request).await.unwrap();
    assert_eq!(reply.status(), StatusCode::OK);
    let body = to_bytes(reply.into_body(), 1 << 20).await.unwrap();
    let text = String::from_utf8(body.to_vec()).unwrap();
    text.lines()
        .filter(|line| line.starts_with("js_host_swap_used_bytes{"))
        .map(str::to_owned)
        .collect()
}

/// Asserts that `GET /metrics` answers each host's swap in use as its newest beat reported it:
/// no series before any load, 3 GiB for the host whose load said so and none for the host whose
/// load had no figure, then the newer reading's 0 once the host's swap is all free, and no series
/// once a beat carries no load. Catches a reported figure that does not reach the scrape, one
/// listed for a host that sent none, a stale reading kept past a newer one or past a beat
/// without a load, and a 0 dropped as absent.
#[tokio::test]
async fn get_metrics_answers_the_swap_in_use_each_host_reported() {
    let mut rig = rig("metrics_swap_route", true);
    rig.register("host-a", true);
    rig.register("host-b", true);
    assert_eq!(swap_series(&rig).await, Vec::<String>::new());

    beat_with(&rig, "host-a", load(1, Some(3 << 30))).await;
    beat_with(&rig, "host-b", load(1, None)).await;
    assert_eq!(
        swap_series(&rig).await,
        ["js_host_swap_used_bytes{host=\"host-a\"} 3221225472"]
    );

    beat_with(&rig, "host-a", load(2, Some(0))).await;
    assert_eq!(
        swap_series(&rig).await,
        ["js_host_swap_used_bytes{host=\"host-a\"} 0"]
    );

    rig.beat(&FakeAgent::new("host-a")).await.unwrap();
    assert_eq!(swap_series(&rig).await, Vec::<String>::new());
}
