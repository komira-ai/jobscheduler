//! The place in the queue `SubmitJob` records for a job (`submit.rs`): the queue lead
//! (`spec.queueLeadSeconds`) and the earlier job it reruns (`spec.rerunOf`), over both
//! transports through the mounted handler, read back from the job tables. The tables and the
//! service read one manual clock; nothing sleeps.

use std::sync::Arc;
use std::time::Duration;

use axum::http::StatusCode;
use js_jobs::{JobEnd, JobRecord, Retention};
use js_proto::v1::{self, SubmitJobRequest, SubmitJobResponse};
use js_state::{ManualClock, StoreTime};
use js_types::HostId;
use tonic::Code;

use super::access_tests::{CI, clients};
use super::tests::TOKEN;
use super::writes_rig::{Fixed, Via, Writes, id, rows, wire};
use crate::agent_api::job_rig::{BOOKED, OneClock, START_MS, tables_on};
use crate::clock::SharedClock;

/// The service behind the bearer layer of the clients `default` (token [`TOKEN`]) and `ci`
/// (token [`CI`]), with the clock its tables read.
async fn served() -> (Arc<ManualClock>, Writes) {
    let clock = Arc::new(ManualClock::default());
    clock.advance(Duration::from_millis(START_MS));
    let (_, jobs) = tables_on(Arc::clone(&clock), Retention::DEFAULT);
    let shared = SharedClock::new(OneClock(Arc::clone(&clock)));
    let writes = Writes::with_clients(Arc::new(jobs), shared, Fixed::new(true), clients()).await;
    (clock, writes)
}

/// The job `named`, asking for `lead` seconds of queue lead and to rerun `rerun` (empty:
/// none).
fn asking(named: &str, lead: u32, rerun: &str) -> v1::JobSpec {
    v1::JobSpec {
        queue_lead_seconds: lead,
        rerun_of: rerun.to_owned(),
        ..wire(named)
    }
}

/// `SubmitJob` of `spec` over gRPC with the token `token`.
async fn submit_as(writes: &Writes, token: &str, spec: v1::JobSpec) -> v1::Job {
    let request = SubmitJobRequest { spec: Some(spec) };
    let answer: SubmitJobResponse = writes
        .grpc_as(token, "SubmitJob", request)
        .await
        .expect("the job is accepted");
    answer.job.expect("an answer carries the job")
}

/// The job `named` as the tables hold it.
fn stored(writes: &Writes, named: &str) -> JobRecord {
    writes
        .jobs
        .get_job(&id(named))
        .expect("the tables read")
        .expect("the job is recorded")
}

/// The time `secs` seconds before `at`.
fn before(at: StoreTime, secs: u64) -> StoreTime {
    StoreTime::from_duration(at.as_duration() - Duration::from_secs(secs))
}

/// Ends the job `named` as the farm's loss: placed on a host, then lost.
fn lose(writes: &Writes, named: &str) {
    let host = HostId::new("host-a").expect("a host id");
    writes
        .jobs
        .place(&id(named), host, BOOKED)
        .expect("the queued job is placed");
    writes
        .jobs
        .end_job(&id(named), JobEnd::Lost)
        .expect("the placed job is lost");
}

/// Asserts that a job asking for 900 seconds of lead, over gRPC and over JSON, is recorded with
/// a lead of 600 (the cap) and queued from 600 seconds before its submit, that a lead of 120 is
/// kept whole, that the answer shows the lead given, and that a job asking for none records a
/// lead of 0 and no queue time. Catches a lead that is not cut to the cap, one that is dropped
/// between the request and the row or the answer, one measured from another time than the job's
/// submit, and a job without a lead given a place.
#[tokio::test]
async fn a_queue_lead_is_cut_to_600_seconds_and_recorded_before_the_submit() {
    let (_, writes) = served().await;
    for (via, named, lead, kept) in [
        (Via::Grpc, "lead-grpc", 900, 600),
        (Via::Json, "lead-json", 900, 600),
        (Via::Grpc, "lead-120", 120, 120),
    ] {
        let job = writes
            .submit(via, &asking(named, lead, ""))
            .await
            .expect("the job is accepted");
        assert_eq!(job.id, named);
        let shown = job.spec.as_ref().map(|spec| spec.queue_lead_seconds);
        assert_eq!(shown, Some(kept), "{named}: the answer shows another lead");
        let record = stored(&writes, named);
        assert_eq!(record.queue_lead_secs, kept, "{named}");
        let from = before(record.submitted_at, u64::from(kept));
        assert_eq!(record.queue_from, Some(from), "{named}");
        assert_eq!(record.queued_since(), from, "{named}");
    }
    writes.submit(Via::Grpc, &wire("lead-none")).await.unwrap();
    let plain = stored(&writes, "lead-none");
    assert_eq!((plain.queue_lead_secs, plain.queue_from), (0, None));
    assert_eq!(plain.queued_since(), plain.submitted_at);
}

/// Asserts that a job that reruns a job the same client submitted and the farm lost is queued
/// from the lost job's submit, not its own, and keeps that place beside a queue lead (the
/// earlier of the two); and that a job that reruns a job of another client, whose job the farm
/// lost too, is queued at its own submit with no place taken; and that a second rerun of the
/// same lost job is queued at its own submit. Catches a rerun that is ignored, one that takes a
/// place the client does not own, one that is queued after the jobs submitted since the lost
/// job, and a lost job that hands its place to more than one rerun.
#[tokio::test]
async fn a_rerun_of_the_clients_lost_job_takes_its_place_and_another_clients_does_not() {
    let (clock, writes) = served().await;
    submit_as(&writes, CI, wire("ci-first")).await;
    submit_as(&writes, CI, wire("ci-second")).await;
    submit_as(&writes, TOKEN, wire("default-first")).await;
    let first = stored(&writes, "ci-first").submitted_at;
    assert_eq!(stored(&writes, "ci-second").submitted_at, first);
    clock.advance(Duration::from_secs(100));
    submit_as(&writes, CI, wire("ci-later")).await;
    lose(&writes, "ci-first");
    lose(&writes, "ci-second");
    lose(&writes, "default-first");
    clock.advance(Duration::from_secs(100));

    submit_as(&writes, CI, asking("ci-again", 0, "ci-first")).await;
    let again = stored(&writes, "ci-again");
    assert_eq!(again.queue_from, Some(first));
    assert_eq!(again.queued_since(), first);
    assert!(again.submitted_at > first);
    assert_eq!(again.queue_lead_secs, 0);

    submit_as(&writes, CI, asking("ci-twice", 0, "ci-first")).await;
    let twice = stored(&writes, "ci-twice");
    assert_eq!(
        twice.queue_from, None,
        "a lost job's place is handed over twice"
    );

    submit_as(&writes, CI, asking("ci-led", 30, "ci-second")).await;
    let led = stored(&writes, "ci-led");
    assert_eq!(led.queue_from, Some(first), "the earlier place wins");
    assert_eq!(led.queue_lead_secs, 30);

    submit_as(&writes, CI, asking("ci-theirs", 0, "default-first")).await;
    let theirs = stored(&writes, "ci-theirs");
    assert_eq!(theirs.queue_from, None);
    assert_eq!(theirs.queued_since(), theirs.submitted_at);

    submit_as(&writes, CI, asking("ci-live", 0, "ci-later")).await;
    let live = stored(&writes, "ci-live");
    assert_eq!(live.queue_from, None, "a job still live hands nothing over");

    submit_as(&writes, CI, asking("ci-unknown", 0, "no-such-job")).await;
    assert_eq!(stored(&writes, "ci-unknown").queue_from, None);
}

/// Asserts that a rerun id that is not a job id is refused `INVALID_ARGUMENT` with the message
/// `field: spec.rerunOf` over gRPC and 400 with the field `spec.rerunOf` over JSON, that no
/// answer repeats the offered text, and that nothing is recorded. Catches a rerun id that is
/// accepted as text, a refusal that names `spec.jobId` or no field, and a job recorded with
/// the rerun dropped.
#[tokio::test]
async fn a_rerun_id_that_is_no_job_id_is_refused_naming_the_field_and_records_nothing() {
    let (_, writes) = served().await;
    for bad in ["a b", "a/b"] {
        let spec = asking("rerun-bad", 0, bad);
        let status = writes.submit_grpc(&spec).await.unwrap_err();
        assert_eq!(status.code(), Code::InvalidArgument, "{bad:?}");
        assert_eq!(status.message(), "field: spec.rerunOf", "{bad:?}");
        let (http, body) = writes.submit(Via::Json, &spec).await.unwrap_err();
        assert_eq!(http, StatusCode::BAD_REQUEST, "{bad:?}");
        assert_eq!(body["field"], "spec.rerunOf", "{bad:?}");
        assert!(!body.to_string().contains(bad), "{body}");
    }
    assert_eq!(rows(&writes.jobs), 0);
}

/// Asserts that a resubmit of an id with another queue lead and another rerun is answered with
/// the stored job (the same answer, one row), and that the job's lead, queue time and submit
/// are the first submit's. Catches a resubmit that moves a job's place, one that is refused as
/// another job (`job-id-conflict`), and one that records a second row.
#[tokio::test]
async fn a_resubmit_with_another_queue_lead_answers_the_stored_job_and_keeps_its_place() {
    let (clock, writes) = served().await;
    submit_as(&writes, TOKEN, wire("older")).await;
    lose(&writes, "older");
    let first = submit_as(&writes, TOKEN, asking("again", 300, "")).await;
    let recorded = stored(&writes, "again");
    assert_eq!(recorded.queue_lead_secs, 300);
    clock.advance(Duration::from_secs(10));
    for via in Via::BOTH {
        let retry = asking("again", 600, "older");
        let answer = writes.submit(via, &retry).await.expect("answered");
        assert_eq!(answer, first, "{via:?}");
        let now = stored(&writes, "again");
        assert_eq!(now.queue_lead_secs, 300, "{via:?}");
        assert_eq!(now.queue_from, recorded.queue_from, "{via:?}");
        assert_eq!(now.submitted_at, recorded.submitted_at, "{via:?}");
    }
    assert_eq!(rows(&writes.jobs), 2);
}
