//! What a host's agent says of itself, as `GET /metrics` answers it: the version and the start
//! time of its hello and the resident memory of its heartbeats' loads, through the registry and
//! the scrape, to the host's `js_host_agent_info`, `js_host_agent_start_seconds` and
//! `js_host_agent_rss_bytes` series.

use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;

use axum::body::{Body, Bytes, to_bytes};
use axum::extract::ConnectInfo;
use axum::http::{Request as HttpRequest, StatusCode};
use js_agent_wire::{Hello, LoadDrops, NodeLoad};
use js_types::HostId;
use serde_json::json;
use tower::ServiceExt;

use super::tests::shared_over;
use super::*;
use crate::agent_api::job_rig::{FakeAgent, Rig, clocked_rig, who_of};
use crate::agent_api::rows::record_hello;
use crate::job_expiry::JobLimits;

/// A load with the sequence `seq` whose agent holds `resident` bytes.
fn load(seq: u64, resident: Option<u64>) -> NodeLoad {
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
        host_swap_used_bytes: None,
        jobs_memory_bytes: None,
        nonjob_memory_bytes: None,
        agent_rss_bytes: resident,
        actions_cpu_limited: false,
        covered: Vec::new(),
        clocks: Vec::new(),
        minutes: Vec::new(),
        second_cpu_millis: Vec::new(),
        second_cpu_pressure_some_permille: Vec::new(),
        dropped: LoadDrops::default(),
    }
}

/// Registers `host` past the route, as an agent of `version` that started at `start` (none for
/// an agent that reports none).
fn register_started(rig: &mut Rig, host: &str, version: &str, start: Option<u64>) {
    let mut hello = json!({
        "host_id": host,
        "pool": "burst",
        "agent_version": version,
        "agent_process": format!("proc-{host}"),
        "shape": rig.shape(),
        "capabilities": { "per-job": "true", "arch": "x86_64" },
        "phase": "serving",
    });
    if let Some(start) = start {
        hello["agent_start_secs"] = json!(start);
    }
    let hello: Hello = serde_json::from_value(hello).unwrap();
    let mut welcome = rig.agents.registry.hello(&hello, &who_of(host)).unwrap();
    let host_id = HostId::new(host).unwrap();
    record_hello(&rig.agents, &host_id, &hello, &mut welcome).unwrap();
    rig.sessions
        .insert(host.to_owned(), (welcome.epoch, welcome.session));
}

/// The heartbeat of `host` carrying `load`, answered by the route of `rig`.
async fn beat_with(rig: &Rig, host: &str, load: NodeLoad) {
    let mut beat = rig.heartbeat(&FakeAgent::new(host), None);
    beat.load = Some(load);
    let body = Bytes::from(serde_json::to_vec(&beat).unwrap());
    rig.beat_body(body, None).await.unwrap();
}

/// The series of the three agent families in the answer of `rig`'s metrics router to a private
/// peer's `GET /metrics`.
async fn agent_series(rig: &Rig) -> Vec<String> {
    let procfs = super::process_tests::procfs("agent");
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
        .filter(|line| line.starts_with("js_host_agent_"))
        .map(str::to_owned)
        .collect()
}

/// Asserts that `GET /metrics` answers each host's agent as its hello and beats reported it: a
/// version series (value 1) for each host that said hello and a start-time series only for the
/// host whose hello gave one; no memory series before any load, the host's figure once a beat's
/// load carries it, a 0 as a figure, and none once a later beat's load has none; and no series of
/// the three once the host is silent past its grace (lost). Catches a hello's version or start
/// time that does not reach the scrape, a start time invented for a host that gave none, a
/// memory figure kept past a newer beat without one or dropped as absent when 0, and a lost
/// host's agent shown as running.
#[tokio::test]
async fn get_metrics_answers_what_each_agent_reported_of_itself() {
    let mut rig = clocked_rig("metrics_agent_route", true, JobLimits::default());
    register_started(&mut rig, "host-a", "0.1.0", Some(1_700_000_000));
    register_started(&mut rig, "host-b", "0.2.0", None);
    assert_eq!(
        agent_series(&rig).await,
        [
            "js_host_agent_info{host=\"host-a\",version=\"0.1.0\"} 1",
            "js_host_agent_info{host=\"host-b\",version=\"0.2.0\"} 1",
            "js_host_agent_start_seconds{host=\"host-a\"} 1700000000",
        ]
    );

    beat_with(&rig, "host-a", load(1, Some(50 << 20))).await;
    beat_with(&rig, "host-b", load(1, None)).await;
    let with_memory = agent_series(&rig).await;
    assert_eq!(with_memory.len(), 4, "{with_memory:?}");
    assert_eq!(
        with_memory[3],
        "js_host_agent_rss_bytes{host=\"host-a\"} 52428800"
    );

    beat_with(&rig, "host-a", load(2, Some(0))).await;
    let zero = agent_series(&rig).await;
    assert_eq!(zero[3], "js_host_agent_rss_bytes{host=\"host-a\"} 0");

    beat_with(&rig, "host-a", load(3, None)).await;
    assert_eq!(agent_series(&rig).await.len(), 3);

    beat_with(&rig, "host-a", load(4, Some(1 << 20))).await;
    assert_eq!(agent_series(&rig).await.len(), 4);
    rig.advance(Duration::from_secs(60));
    assert_eq!(agent_series(&rig).await, Vec::<String>::new());
}

/// Asserts that a version with a quote and a backslash is written escaped in the `version`
/// label, so the series stays one line of the text format. Catches a label value written raw.
#[tokio::test]
async fn a_version_with_a_quote_and_a_backslash_is_written_escaped() {
    let mut rig = clocked_rig("metrics_agent_escape", true, JobLimits::default());
    register_started(&mut rig, "host-a", "1\"x\\y", None);
    assert_eq!(
        agent_series(&rig).await,
        ["js_host_agent_info{host=\"host-a\",version=\"1\\\"x\\\\y\"} 1"]
    );
}
