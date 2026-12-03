//! The starts a host's agent refused, end to end over the agent and job ports and the metrics
//! listener: each refusal is counted under its host and its code on `/metrics`, and the job
//! keeps the agent's detail whole, the reason after the code included, so a burst of failed
//! starts can be counted and explained from the server alone.

use std::collections::BTreeSet;
use std::ffi::OsString;

use serde_json::{Value, json};

use crate::job_hosts::{cpu_hello, placing_args};
use crate::jobs_support::{
    JobBody, beat_with, commands, job_agent, job_of, left_the_queue, submit_body,
};
use crate::support::{Harness, Kept, Scratch, request};

/// The refusals the test drives, one job each: the job's id, the detail its agent sends, the
/// code it is counted under, and the start failure the job ends with, or `None` for a refusal
/// that sends the job back to the queue. An agent of this release sends `input-unavailable`
/// with its reason, `provider-wait: ...` for a provider that did not mount a source in time;
/// one from before sends the code alone.
const REFUSALS: [(&str, &str, &str, Option<&str>); 6] = [
    (
        "refused-missing-path",
        "input-unavailable: <path>: No such file or directory (os error 2)",
        "input-unavailable",
        Some("START_FAILURE_CODE_INPUT_UNAVAILABLE"),
    ),
    (
        "refused-bare",
        "input-unavailable",
        "input-unavailable",
        Some("START_FAILURE_CODE_INPUT_UNAVAILABLE"),
    ),
    (
        "refused-provider-wait",
        "input-unavailable: provider-wait: connection refused",
        "input-unavailable",
        None,
    ),
    (
        "refused-by-provider",
        "provider-refused: ref cas/l/abc cannot be read",
        "provider-refused",
        Some("START_FAILURE_CODE_AGENT_REFUSED"),
    ),
    (
        "failed-by-provider",
        "provider-failed: tree list not supported: missing_sidecar",
        "provider-failed",
        Some("START_FAILURE_CODE_AGENT_REFUSED"),
    ),
    (
        "not-allowed",
        "input-not-allowed",
        "input-not-allowed",
        Some("START_FAILURE_CODE_AGENT_REFUSED"),
    ),
];

/// The flags of a server that places jobs on CPU hosts with the metrics on a loopback port.
fn args(scratch: &Scratch) -> Vec<OsString> {
    let mut args = placing_args(scratch, Kept::Files);
    args.extend(["--metrics-listen", "127.0.0.1:0"].map(OsString::from));
    args
}

/// The metrics `h` serves now.
async fn scrape(h: &Harness) -> String {
    let addr = h.running.metrics_addr().expect("the metrics are on");
    let scraped = request(addr, "GET", "/metrics", None, None).await;
    assert_eq!(scraped.status, 200, "{}", scraped.body);
    scraped.body
}

/// The value of the sample `series` (its name and labels) in `body`, or `None` when the body
/// has no such line.
fn sample(body: &str, series: &str) -> Option<String> {
    let line = format!("\n{series} ");
    let at = body.find(&line)?;
    let rest = &body[at + line.len()..];
    Some(rest[..rest.find('\n').unwrap_or(rest.len())].to_owned())
}

/// The listing of the job `id`, ended under `allocation` with its start refused with `detail`.
fn refused(id: &str, allocation: &str, detail: &str) -> Value {
    json!({
        "job_id": id,
        "state": "exited_unacked",
        "result": {
            "job_id": id,
            "allocation_id": allocation,
            "outcome": "failed_to_start",
            "detail": detail,
        },
    })
}

/// Asserts that each start an agent refused is counted once on `/metrics` as
/// `js_agent_start_refusals_total{host="burst-1",code="<code>"}`, the code being the part of
/// the detail before its first `:`: three `input-unavailable` refusals (one with a host path's
/// reason, one with the code alone, one `provider-wait` that sends its job back to the queue)
/// count 3 under `input-unavailable` (not `other`), and `provider-refused`, `provider-failed`
/// and `input-not-allowed` count 1 each; `js_job_start_failures_total`, which counts the jobs
/// that ended, counts 2 as `input-unavailable` and 3 as `agent-refused`. Before any refusal the
/// host has no line. Each job that ended is failed to start with its start failure and its
/// detail as the agent sent it, reason included; the `provider-wait` one is queued again. It
/// catches a refusal of the host's input read as the agent's once its reason follows the code,
/// a reason counted as a code of its own (one series per distinct text), a requeued refusal
/// left out of the count, and a reason the job's record does not keep.
#[tokio::test]
async fn each_refused_start_is_counted_by_host_and_code_and_keeps_its_reason() {
    let scratch = Scratch::new("start_refusals_counted");
    let flags = args(&scratch);
    let h = Harness::with(scratch, flags).await;
    let agent = job_agent(&h, &cpu_hello("burst-1")).await;
    let before = scrape(&h).await;
    assert!(
        before.contains("# TYPE js_agent_start_refusals_total counter\n"),
        "{before}"
    );
    assert!(
        !before.contains("js_agent_start_refusals_total{"),
        "{before}"
    );

    for (id, ..) in REFUSALS {
        // One attempt: a job with no policy would be requeued by the farm's requeue after a
        // refusal of the host's cause, and the test reads each job's end.
        let mut body = JobBody::new(id).needs(500, 1 << 28).json();
        body["spec"]["retry"] = json!({ "maxAttempts": 1 });
        let queued = submit_body(&h, &body).await;
        assert_eq!(queued.status, 201, "{}", queued.body);
        assert_eq!(left_the_queue(&h, id).await["state"], "JOB_STATE_PLACED");
    }
    let (starts, stops) = commands(&beat_with(&h, &agent, &[]).await);
    assert!(stops.is_empty(), "{stops:?}");
    let started: BTreeSet<&str> = starts.iter().map(|(job, _)| job.as_str()).collect();
    let all: BTreeSet<&str> = REFUSALS.iter().map(|(id, ..)| *id).collect();
    assert_eq!(started, all);

    let listings: Vec<Value> = starts
        .iter()
        .map(|(job, allocation)| {
            let (_, detail, ..) = REFUSALS.iter().find(|(id, ..)| id == job).unwrap();
            refused(job, allocation, detail)
        })
        .collect();
    let ended = beat_with(&h, &agent, &listings).await;
    let acks: BTreeSet<(&str, &str)> = ended["job_acks"]
        .as_array()
        .unwrap()
        .iter()
        .map(|ack| {
            (
                ack["job_id"].as_str().unwrap(),
                ack["ack"].as_str().unwrap(),
            )
        })
        .collect();
    let accepted: BTreeSet<(&str, &str)> = all.iter().map(|id| (*id, "ACCEPTED")).collect();
    assert_eq!(acks, accepted, "{ended}");

    let after = scrape(&h).await;
    let counted = |code: &str| {
        let series = format!("js_agent_start_refusals_total{{host=\"burst-1\",code=\"{code}\"}}");
        sample(&after, &series)
    };
    assert_eq!(
        counted("input-unavailable").as_deref(),
        Some("3"),
        "{after}"
    );
    for code in ["provider-refused", "provider-failed", "input-not-allowed"] {
        assert_eq!(counted(code).as_deref(), Some("1"), "{code}: {after}");
    }
    assert_eq!(counted("other"), None, "{after}");
    let failed = |code: &str| {
        sample(
            &after,
            &format!("js_job_start_failures_total{{code=\"{code}\"}}"),
        )
    };
    assert_eq!(failed("input-unavailable").as_deref(), Some("2"), "{after}");
    assert_eq!(failed("agent-refused").as_deref(), Some("3"), "{after}");

    for (id, detail, _, failure) in REFUSALS {
        let read = job_of(&h, id).await;
        assert_eq!(read.status, 200, "{}", read.body);
        let job = &read.json()["job"];
        let Some(failure) = failure else {
            assert_eq!(job["state"], "JOB_STATE_QUEUED", "{id}: {job}");
            continue;
        };
        assert_eq!(job["state"], "JOB_STATE_FAILED_TO_START", "{id}: {job}");
        assert_eq!(job["startFailure"], failure, "{id}: {job}");
        assert_eq!(job["startFailureDetail"], detail, "{id}: {job}");
    }
}
