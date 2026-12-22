//! What each host's predictions of its sums later met (`js_host_sum_prediction_*`), as GET /metrics
//! answers it over a server whose placer is at `on`: the readings go to the placer as the registry
//! tells it, and a pass of the server walks them.

use std::sync::Arc;
use std::time::Duration;

use axum::body::{Body, to_bytes};
use axum::extract::ConnectInfo;
use axum::http::{Request as HttpRequest, StatusCode};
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

/// Asserts the records through the mounted route, over a server whose placer is at `on` with two
/// hosts. `host-b`, holding no job, reads 2 GiB at the pass, which is its own memory and no job's,
/// so its memory sum predicts 0 at each offset by both definitions; `host-a` has no reading and so
/// no sum. Two seconds after the pass `host-b` reads 3 GiB: GET /metrics answers, for `host-b`'s
/// memory at offset 0 and by each definition, one pair with the reading 3 GiB above the prediction
/// (the signed and the absolute sum 3221225472), the pair counts at the later offsets are 0, and no
/// line names `host-a`.
/// Catches a route whose scrape leaves out the placer's records, and readings that reach the
/// placer from the server and never fill them.
#[tokio::test]
async fn get_metrics_answers_each_hosts_pairs_by_resource_offset_and_definition() {
    let mut rig = clocked_curve_rig("metrics_prediction_route");
    rig.register("host-a", true);
    rig.register("host-b", true);
    rig.advance(Duration::from_secs(1));
    let placer = rig.agents.placer.clone().unwrap();
    let b = HostId::new("host-b").unwrap();
    placer.heard(&b, Some(&load(1, 2 * GIB)));
    rig.tick();
    rig.advance(Duration::from_secs(2));
    placer.heard(&b, Some(&load(2, 3 * GIB)));

    let procfs = super::process_tests::procfs("prediction_route");
    let app = router(
        shared_over(&rig),
        Arc::new(Recorder::default()),
        Process::start(&procfs),
    );
    let mut request = HttpRequest::get("/metrics").body(Body::empty()).unwrap();
    let peer: std::net::SocketAddr = "127.0.0.1:1".parse().unwrap();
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
    let signed = "js_host_sum_prediction_error_signed_sum";
    let absolute = "js_host_sum_prediction_error_abs_sum_total";
    let pairs = "js_host_sum_predictions_total";
    for definition in ["ended0", "survivor"] {
        let at = |offset: &str| {
            format!(
                "host=\"host-b\",resource=\"memory\",offset_seconds=\"{offset}\",definition=\"{definition}\""
            )
        };
        let (now, later) = (at("0"), at("60"));
        let one = |name: &str, labels: &str, value: &str| {
            let found = lines(&format!("{name}{{"), labels);
            assert_eq!(found, [format!("{name}{{{labels}}} {value}")], "{body}");
        };
        one(signed, &now, "3221225472");
        one(absolute, &now, "3221225472");
        one(pairs, &now, "1");
        one(pairs, &later, "0");
    }
    assert_eq!(
        lines("js_host_sum_prediction", "host=\"host-a\""),
        Vec::<String>::new()
    );
}
