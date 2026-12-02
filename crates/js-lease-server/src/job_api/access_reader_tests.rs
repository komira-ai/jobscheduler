//! The role `reader` over the transports, in one process: a reader reads every job (`GetJob`,
//! `GetResult`, `GetLogs`, `ListJobs`) and is refused every other call by name, while a
//! `client` and an `operator` keep the rights they had. No socket is bound and nothing sleeps.

use axum::http::StatusCode;
use js_proto::v1::{
    GetJobRequest, GetJobResponse, GetResultRequest, GetResultResponse, SubmitJobRequest,
};
use serde_json::json;
use tonic::Code;
use tracing::Level;

use super::access_tests::{
    CI, Call, Events, OPS, READER, answer, at, cancel_asked, info, job_ended, line, listed,
    recorded, served,
};
use super::read_tests::json_of;
use super::writes_rig::{Writes, id as job_id, rows, to_json, wire};

/// The fleet calls, every one of which only an operator may make.
const FLEET: [Call; 8] = [
    Call::ListHosts,
    Call::Cordon,
    Call::Uncordon,
    Call::ClearTaint,
    Call::Retire,
    Call::ListPools,
    Call::ListProviders,
    Call::GetUsage,
];

/// The client `GetJob` of `id` answers `token` with, `None` when it answers no job.
async fn client_of(rig: &Writes, token: &str, id: &str) -> Option<String> {
    let request = GetJobRequest {
        job_id: id.to_owned(),
    };
    let answer: GetJobResponse = rig
        .grpc_as(token, "GetJob", request)
        .await
        .expect("the job is read");
    answer.job.expect("an answer carries the job").client
}

/// The service of [`served`] holding the queued jobs `kbf-job` and `kbf-two` of `kbf`,
/// `ci-job` of `ci`, `none-job` recorded with no client, and `kbf-done`, a job of `kbf` that
/// an operator cancelled while it was queued, so it has ended with a result.
async fn with_jobs() -> Writes {
    let rig = served().await;
    recorded(&rig, "ci-job", Some("ci"));
    recorded(&rig, "kbf-done", Some("kbf"));
    recorded(&rig, "kbf-job", Some("kbf"));
    recorded(&rig, "kbf-two", Some("kbf"));
    recorded(&rig, "none-job", None);
    let cancelled = answer(&rig, OPS, Call::Cancel("kbf-done")).await;
    assert_eq!(cancelled, (Code::Ok, String::new()));
    assert!(job_ended(&rig, "kbf-done"));
    rig
}

/// Asserts that the reader `bridge` reads jobs it did not submit: `GetJob`, `GetResult` and
/// `GetLogs` of another client's job and of a job with no client answer as they answer an
/// operator (the job, its result once it has ended, `not-finished` before), `GetJob` shows
/// the job's own client, `ListJobs` lists every job and keeps the `client` filter, and a job
/// with no row is still `unknown-job`; while on the same jobs the client `ci` still reads and
/// lists only its own (another client's job is `unknown-job`, as one with no row) and the
/// operator `ops` still reads and lists every job. Catches a reader held to its own jobs as a
/// client is, a reader whose listing is cut to its name, a reader answered a job that does not
/// exist, and a reader role that widens what a client reads.
#[tokio::test]
async fn a_reader_reads_every_job_and_lists_all_jobs() {
    let rig = with_jobs().await;
    let ok = (Code::Ok, String::new());
    let unknown = (Code::NotFound, "unknown-job".to_owned());
    let not_finished = (Code::FailedPrecondition, "not-finished".to_owned());
    let reads = [
        (Call::Get("kbf-job"), ok.clone(), unknown.clone()),
        (Call::Get("ci-job"), ok.clone(), ok.clone()),
        (Call::Get("none-job"), ok.clone(), unknown.clone()),
        (Call::Result("kbf-done"), ok.clone(), unknown.clone()),
        (
            Call::Result("kbf-job"),
            not_finished.clone(),
            unknown.clone(),
        ),
        (
            Call::Result("none-job"),
            not_finished.clone(),
            unknown.clone(),
        ),
        (Call::Logs("kbf-done"), ok.clone(), unknown.clone()),
        (Call::Logs("kbf-job"), ok.clone(), unknown.clone()),
        (Call::Logs("none-job"), ok.clone(), unknown.clone()),
        (Call::Get("no-such-job"), unknown.clone(), unknown.clone()),
        (
            Call::Result("no-such-job"),
            unknown.clone(),
            unknown.clone(),
        ),
        (Call::Logs("no-such-job"), unknown.clone(), unknown.clone()),
        (Call::List, ok.clone(), ok.clone()),
    ];
    for (call, by_reader, by_client) in reads {
        let by_operator = answer(&rig, OPS, call).await;
        assert_eq!(
            answer(&rig, READER, call).await,
            by_reader,
            "reader {call:?}"
        );
        assert_eq!(by_operator, by_reader, "operator {call:?}");
        assert_eq!(answer(&rig, CI, call).await, by_client, "client {call:?}");
    }
    let result: GetResultResponse = rig
        .grpc_as(
            READER,
            "GetResult",
            GetResultRequest {
                job_id: "kbf-done".to_owned(),
            },
        )
        .await
        .expect("the result is read");
    assert!(result.result.is_some(), "{result:?}");
    assert_eq!(
        client_of(&rig, READER, "kbf-job").await.as_deref(),
        Some("kbf")
    );
    assert_eq!(client_of(&rig, READER, "none-job").await, None);
    let every = ["ci-job", "kbf-done", "kbf-job", "kbf-two", "none-job"];
    assert_eq!(listed(&rig, READER, None).await, every);
    assert_eq!(listed(&rig, OPS, None).await, every);
    assert_eq!(listed(&rig, CI, None).await, ["ci-job"]);
    let of_kbf = ["kbf-done", "kbf-job", "kbf-two"];
    assert_eq!(listed(&rig, READER, Some("kbf")).await, of_kbf);
    assert_eq!(listed(&rig, CI, Some("kbf")).await, Vec::<String>::new());
    assert_eq!(
        listed(&rig, READER, Some("bridge")).await,
        Vec::<String>::new()
    );
}

/// Asserts that the reader `bridge` is refused every call that is not a read, by name:
/// `SubmitJob` of a new job, of an id another client's job holds and of a job that would not
/// validate, and `CancelJob` of another client's job, of a job with no client and of an id
/// with no row, are each `PERMISSION_DENIED` `read-only`, and record and cancel nothing; and
/// each fleet call is `PERMISSION_DENIED` `operator-only`; while the client `ci` still submits
/// and cancels its own job and the operator `ops` still cancels any job and makes every fleet
/// call. Catches a reader that submits or cancels, a refusal that differs between a job that
/// exists and one that does not (and so tells a reader which ids are taken), a refusal that
/// still commits, a reader let through the fleet gate, and a gate that also stops a client or
/// an operator.
#[tokio::test]
async fn a_reader_is_refused_every_write_and_every_fleet_call() {
    let rig = with_jobs().await;
    let ok = (Code::Ok, String::new());
    let read_only = (Code::PermissionDenied, "read-only".to_owned());
    let operator_only = (Code::PermissionDenied, "operator-only".to_owned());
    let before = rows(&rig.jobs);
    for call in [
        Call::Submit("bridge-job"),
        Call::Submit("kbf-job"),
        Call::Submit("bad~id"),
        Call::Cancel("kbf-job"),
        Call::Cancel("none-job"),
        Call::Cancel("ci-job"),
        Call::Cancel("no-such-job"),
    ] {
        assert_eq!(
            answer(&rig, READER, call).await,
            read_only,
            "reader {call:?}"
        );
    }
    for call in FLEET {
        let refused = answer(&rig, READER, call).await;
        assert_eq!(refused, operator_only, "reader {call:?}");
    }
    assert_eq!(
        rows(&rig.jobs),
        before,
        "a reader's refused submit recorded a job"
    );
    let missing = rig.jobs.get_job(&job_id("bridge-job")).expect("read");
    assert!(missing.is_none(), "{missing:?}");
    for id in ["kbf-job", "none-job", "ci-job"] {
        assert!(
            !cancel_asked(&rig, id),
            "a reader's refused cancel of {id} committed"
        );
    }

    assert_eq!(answer(&rig, CI, Call::Submit("ci-new")).await, ok);
    assert_eq!(answer(&rig, CI, Call::Cancel("ci-new")).await, ok);
    assert!(
        job_ended(&rig, "ci-new"),
        "a client's cancel of its own job ends it"
    );
    assert_eq!(answer(&rig, OPS, Call::Cancel("kbf-job")).await, ok);
    assert!(
        job_ended(&rig, "kbf-job"),
        "an operator's cancel of any job ends it"
    );
    for call in FLEET {
        assert_eq!(answer(&rig, OPS, call).await, ok, "operator {call:?}");
    }
}

/// Asserts that over the gateway the reader `bridge` reads another client's job (200, with
/// the job's own client) and its result, and lists every job, and that its submit and its
/// cancel are 403 `read-only` and its fleet call 403 `operator-only`, the exact bodies. Catches
/// a reader's refusal the gateway answers with another status or body, and a reader that the
/// gateway holds to its own jobs.
#[tokio::test]
async fn the_gateway_answers_a_reader_its_reads_and_refuses_its_writes_403() {
    let rig = with_jobs().await;
    let job = rig.http_as(READER, "GET", "/v1/jobs/kbf-job", None).await;
    assert_eq!(job.0, StatusCode::OK);
    let job = json_of(&job.1);
    assert_eq!(
        (&job["job"]["id"], &job["job"]["client"]),
        (&json!("kbf-job"), &json!("kbf"))
    );
    let result = rig
        .http_as(READER, "GET", "/v1/jobs/kbf-done/result", None)
        .await;
    assert_eq!(result.0, StatusCode::OK);
    let list = rig.http_as(READER, "GET", "/v1/jobs", None).await;
    assert_eq!(list.0, StatusCode::OK);
    let ids: Vec<_> = json_of(&list.1)["jobs"]
        .as_array()
        .expect("a listing")
        .iter()
        .map(|job| job["id"].clone())
        .collect();
    let every = ["ci-job", "kbf-done", "kbf-job", "kbf-two", "none-job"];
    assert_eq!(ids, every.map(|id| json!(id)));

    let submit = SubmitJobRequest {
        spec: Some(wire("bridge-job")),
    };
    let body = to_json("SubmitJobRequest", &submit);
    let refused = [
        rig.http_as(READER, "POST", "/v1/jobs", Some(&body)).await,
        rig.http_as(READER, "POST", "/v1/jobs/kbf-job:cancel", Some(&json!({})))
            .await,
    ];
    for (status, body) in refused {
        assert_eq!(status, StatusCode::FORBIDDEN);
        assert_eq!(json_of(&body), json!({ "error": "read-only" }));
    }
    let hosts = rig.http_as(READER, "GET", "/v1/hosts", None).await;
    assert_eq!(hosts.0, StatusCode::FORBIDDEN);
    assert_eq!(json_of(&hosts.1), json!({ "error": "operator-only" }));
}

/// Asserts the one log line of a reader's calls: a read of another client's job that answered
/// is at debug with the role `reader` and the outcome `ok`, and a refused submit, cancel and
/// fleet call each write exactly one info line with the role `reader` and the outcome
/// `denied`; no field of any event holds the reader's token. Catches a reader's call logged
/// under another role, a reader's refusal logged as a success or not at all, and a token in a
/// log.
#[tokio::test]
async fn a_readers_calls_log_their_role_and_how_they_ended() {
    let (events, _scope) = Events::scoped();
    let rig = with_jobs().await;
    let mut seen = events.take();
    answer(&rig, READER, Call::Get("kbf-job")).await;
    let taken = events.take();
    assert!(info(&taken).is_empty(), "{taken:#?}");
    let calls: Vec<_> = at(Level::DEBUG, &taken)
        .into_iter()
        .filter(|event| {
            event
                .fields
                .get("message")
                .is_some_and(|m| m == "job service call")
        })
        .collect();
    assert_eq!(calls.len(), 1, "{taken:#?}");
    let wants = line("GetJob", "bridge", "reader", "kbf-job", "ok", "Ok");
    assert_eq!(calls[0].fields, wants);
    seen.extend(taken);
    let denied = |call: &str, target: &str| {
        line(
            call,
            "bridge",
            "reader",
            target,
            "denied",
            "PermissionDenied",
        )
    };
    let cases = [
        (
            Call::Submit("bridge-job"),
            denied("SubmitJob", "bridge-job"),
        ),
        (Call::Cancel("kbf-job"), denied("CancelJob", "kbf-job")),
        (Call::Cordon, denied("CordonHost", "h1")),
        (Call::ListHosts, denied("ListHosts", "")),
    ];
    for (call, wants) in cases {
        answer(&rig, READER, call).await;
        let taken = events.take();
        let lines = info(&taken);
        assert_eq!(lines.len(), 1, "{call:?}: {lines:#?}");
        assert_eq!(lines[0].fields, wants, "{call:?}");
        seen.extend(taken);
    }
    for event in &seen {
        for value in event.fields.values() {
            assert!(!value.contains(READER), "{event:?}");
        }
    }
}
