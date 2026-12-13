//! The memory shadow's records of what was held against what was predicted
//! (`js_host_memory_held_*`, `js_job_memory_held_*`), as GET /metrics answers them over a server
//! whose placer is at `on`: the readings and job reports go to the placer as the registry tells
//! it, and a pass of the server walks them.

use std::collections::BTreeMap;
use std::sync::Arc;
use std::time::Duration;

use axum::body::{Body, to_bytes};
use axum::extract::ConnectInfo;
use axum::http::{Request as HttpRequest, StatusCode};
use js_jobs::JobState;
use js_registry::Placer as _;
use js_types::HostId;
use js_types::sched::usage::NodeLoad;
use tower::ServiceExt;

use super::tests::shared_over;
use super::*;
use crate::agent_api::job_rig::clocked_curve_rig;

const GIB: u64 = 1 << 30;

/// A reading numbered `seq` showing `used` bytes in use.
fn load(seq: u64, used: u64) -> NodeLoad {
    NodeLoad {
        seq,
        mono_usec: seq * 5_000_000,
        memory_working_set_bytes: used,
        ..NodeLoad::default()
    }
}

/// The lines of a histogram `name` of `labels` holding one pair of `ratio`, written as
/// `/metrics` writes the ratio, each bucket's count cumulative.
fn one_pair(name: &str, labels: &str, ratio: &str) -> Vec<String> {
    let bounds = [
        ("0.25", 250),
        ("0.5", 500),
        ("0.75", 750),
        ("1", 1_000),
        ("1.25", 1_250),
        ("1.5", 1_500),
        ("2", 2_000),
        ("3", 3_000),
        ("5", 5_000),
    ];
    let permille: u64 = match ratio {
        "1.5" => 1_500,
        _ => 500,
    };
    let mut lines: Vec<String> = bounds
        .iter()
        .map(|(le, bound)| {
            let below = u64::from(permille <= *bound);
            format!("{name}_bucket{{{labels},le=\"{le}\"}} {below}")
        })
        .collect();
    lines.push(format!("{name}_bucket{{{labels},le=\"+Inf\"}} 1"));
    lines.push(format!("{name}_sum{{{labels}}} {ratio}"));
    lines.push(format!("{name}_count{{{labels}}} 1"));
    lines
}

/// Asserts the held records through the mounted route, over a server whose placer is at `on`
/// with two hosts. A job running on `host-a`, which has no reading and so no charge, is
/// predicted its flat booking of 1 GiB at every slot by both charges; `host-b`, holding no job,
/// reads 2 GiB at the pass, so both charges predict it 2 GiB at every slot. Two seconds after the
/// pass `host-b` reads 3 GiB and the job reports 512 MiB: GET /metrics answers, at slot 0 and by
/// each charge, `host-b`'s pair (held over predicted 1.5, one pair above by 1 GiB) under
/// `js_host_memory_held_*` and the job's (0.5, none above) under `js_job_memory_held_*` with
/// `host-a`'s label, slot 8 (16 s ahead) has no pair yet, and no host line names `host-a`.
/// Catches a route whose scrape leaves out the placer's held records, and records the readings
/// or reports that reach the placer from the server never fill.
#[tokio::test]
async fn get_metrics_answers_each_hosts_and_jobs_held_pairs_by_slot_and_charge() {
    let mut rig = clocked_curve_rig("metrics_held_route");
    rig.register("host-a", true);
    rig.register("host-b", true);
    let job = rig.place("held-job", "host-a");
    let jobs = &rig.jobs;
    jobs.transition(&job, JobState::Placed, JobState::Starting)
        .unwrap();
    jobs.transition(&job, JobState::Starting, JobState::Running)
        .unwrap();
    rig.advance(Duration::from_secs(1));
    let placer = rig.agents.placer.clone().unwrap();
    let (a, b) = (
        HostId::new("host-a").unwrap(),
        HostId::new("host-b").unwrap(),
    );
    placer.heard(&b, Some(&load(1, 2 * GIB)));
    rig.tick();
    rig.advance(Duration::from_secs(2));
    placer.heard(&b, Some(&load(2, 3 * GIB)));
    let reported = BTreeMap::from([("held-job".to_owned(), GIB / 2)]);
    placer.jobs_memory(&a, &reported);

    let procfs = super::process_tests::procfs("held_route");
    let app = router(
        shared_over(&rig),
        Arc::new(Recorder::default()),
        Process::start(&procfs),
    );
    let mut request = HttpRequest::get("/metrics").body(Body::empty()).unwrap();
    let peer: std::net::SocketAddr = "10.0.0.9:4000".parse().unwrap();
    request.extensions_mut().insert(ConnectInfo(peer));
    let reply = app.oneshot(request).await.unwrap();
    assert_eq!(reply.status(), StatusCode::OK);
    let body = to_bytes(reply.into_body(), 1 << 22).await.unwrap();
    let body = String::from_utf8(body.to_vec()).unwrap();
    let lines = |prefix: &str, labels: &str| -> Vec<String> {
        body.lines()
            .filter(|line| line.starts_with(prefix) && line.contains(labels))
            .map(str::to_owned)
            .collect()
    };
    for charge in ["today", "mean"] {
        let host = format!("host=\"host-b\",slot=\"0\",charge=\"{charge}\"");
        let mut expected = one_pair("js_host_memory_held_over_predicted", &host, "1.5");
        expected.push(format!("js_host_memory_held_above_total{{{host}}} 1"));
        expected.push(format!(
            "js_host_memory_held_above_bytes_total{{{host}}} 1073741824"
        ));
        assert_eq!(lines("js_host_memory_held_", &host), expected, "{body}");
        let job = format!("host=\"host-a\",slot=\"0\",charge=\"{charge}\"");
        let mut expected = one_pair("js_job_memory_held_over_predicted", &job, "0.5");
        expected.push(format!("js_job_memory_held_above_total{{{job}}} 0"));
        expected.push(format!("js_job_memory_held_above_bytes_total{{{job}}} 0"));
        assert_eq!(lines("js_job_memory_held_", &job), expected, "{body}");
        let later = format!("host=\"host-b\",slot=\"8\",charge=\"{charge}\"");
        assert_eq!(
            lines("js_host_memory_held_over_predicted_count", &later),
            [format!(
                "js_host_memory_held_over_predicted_count{{{later}}} 0"
            )]
        );
    }
    assert_eq!(
        lines("js_host_memory_held_", "host=\"host-a\""),
        Vec::<String>::new()
    );
}
