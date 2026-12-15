//! The fake job service the skill's examples run against (`js_docs::fake`), call by call: what it records, what it answers,
//! and what it refuses, in the server's order.

use js_docs::fake::{CLIENT, FakeJobs, NOW_MS};
use js_proto::v1::job_service_server::JobService;
use js_proto::v1::{
    CancelJobRequest, GetJobRequest, GetLogsRequest, Job, JobSpec, JobState, JobTimes,
    ListJobsRequest, RefusalCode, SubmitJobRequest,
};
use tonic::{Code, Request};

/// An image pinned by digest.
const IMAGE: &str =
    "registry.example/a@sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";

/// The job `id` with `IMAGE` and a wall limit of 60 seconds.
fn spec(id: &str) -> JobSpec {
    JobSpec {
        job_id: id.to_owned(),
        image: IMAGE.to_owned(),
        wall_limit_seconds: Some(60),
        ..JobSpec::default()
    }
}

async fn submit(jobs: &FakeJobs, spec: Option<JobSpec>) -> Result<Job, (Code, String)> {
    jobs.submit_job(Request::new(SubmitJobRequest { spec }))
        .await
        .map(|answer| answer.into_inner().job.expect("a job"))
        .map_err(|status| (status.code(), status.message().to_owned()))
}

async fn get(jobs: &FakeJobs, id: &str) -> Result<Job, Code> {
    let request = GetJobRequest {
        job_id: id.to_owned(),
    };
    jobs.get_job(Request::new(request))
        .await
        .map(|answer| answer.into_inner().job.expect("a job"))
        .map_err(|status| status.code())
}

async fn cancel(jobs: &FakeJobs, id: &str) -> Result<Job, Code> {
    let request = CancelJobRequest {
        job_id: id.to_owned(),
    };
    jobs.cancel_job(Request::new(request))
        .await
        .map(|answer| answer.into_inner().job.expect("a job"))
        .map_err(|status| status.code())
}

async fn list(jobs: &FakeJobs, states: &[JobState]) -> Vec<String> {
    let request = ListJobsRequest {
        states: states.iter().map(|state| i32::from(*state)).collect(),
        ..ListJobsRequest::default()
    };
    let answer = jobs
        .list_jobs(Request::new(request))
        .await
        .expect("a list")
        .into_inner();
    assert_eq!(answer.next_page_token, "");
    answer.jobs.into_iter().map(|job| job.id).collect()
}

/// Asserts that a submit records the job as queued at the fixed instant for the client `default`, in its first attempt, and
/// that a read answers it as it was recorded. Catches a fake whose answers move with a clock.
#[tokio::test]
async fn a_submit_records_a_queued_job_that_a_read_answers() {
    let jobs = FakeJobs::new();
    let job = submit(&jobs, Some(spec("a-1"))).await.expect("recorded");
    let expected = Job {
        id: "a-1".to_owned(),
        spec: Some(spec("a-1")),
        state: JobState::Queued.into(),
        times: Some(JobTimes {
            queued_at_ms: NOW_MS,
            ..JobTimes::default()
        }),
        client: Some(CLIENT.to_owned()),
        attempt: 1,
        ..Job::default()
    };
    assert_eq!(job, expected);
    assert_eq!(get(&jobs, "a-1").await, Ok(expected));
    assert_eq!(get(&jobs, "a-2").await, Err(Code::NotFound));
}

/// Asserts that the same id with the same job (the priority aside) answers the job already recorded, and with another job is
/// refused `job-id-conflict` and leaves the recorded job as it was. Catches a resubmit that replaces a job.
#[tokio::test]
async fn a_resubmit_answers_the_same_job_and_another_job_is_a_conflict() {
    let jobs = FakeJobs::new();
    let first = submit(&jobs, Some(spec("a-1"))).await.expect("recorded");
    let again = JobSpec {
        priority: 5,
        ..spec("a-1")
    };
    assert_eq!(submit(&jobs, Some(again)).await, Ok(first.clone()));
    let other = JobSpec {
        args: vec!["other".to_owned()],
        ..spec("a-1")
    };
    let refused = submit(&jobs, Some(other)).await;
    let code = RefusalCode::JobIdConflict.grpc_code();
    assert_eq!(
        refused,
        Err((code, "the job id names a different job".to_owned()))
    );
    assert_eq!(get(&jobs, "a-1").await, Ok(first));
}

/// Asserts the refusals of a submit in the server's order, none of which records a job: no job; an image with no digest, a
/// digest with no name, a digest that is short, upper case or not hex; and a wall limit absent or 0, refused
/// `wall-time-not-positive`. Catches a fake that admits a job the server refuses.
#[tokio::test]
async fn a_submit_the_server_refuses_records_nothing() {
    let jobs = FakeJobs::new();
    let invalid = |field: &str| Err((Code::InvalidArgument, format!("field: {field}")));
    assert_eq!(submit(&jobs, None).await, invalid("spec"));
    let hex = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";
    let images = [
        "registry.example/a:1".to_owned(),
        format!("@sha256:{hex}"),
        format!("r.example/a@sha256:{}", &hex[1..]),
        format!("r.example/a@sha256:{}", hex.to_uppercase()),
        format!("r.example/a@sha256:{}g", &hex[1..]),
    ];
    for image in images {
        let job = JobSpec {
            image: image.clone(),
            ..spec("a-1")
        };
        assert_eq!(
            submit(&jobs, Some(job)).await,
            invalid("spec.image"),
            "{image}"
        );
    }
    let wall = Err((
        RefusalCode::WallTimeNotPositive.grpc_code(),
        "the job has no wall limit, or one of 0".to_owned(),
    ));
    for limit in [None, Some(0)] {
        let job = JobSpec {
            wall_limit_seconds: limit,
            ..spec("a-1")
        };
        assert_eq!(submit(&jobs, Some(job)).await, wall);
    }
    assert_eq!(list(&jobs, &[]).await, Vec::<String>::new());
}

/// Asserts that a cancel ends a queued job cancelled at the fixed instant, that a second cancel answers the ended job as it
/// is, and that an unknown id is `NOT_FOUND`. Catches a cancel that moves an ended job.
#[tokio::test]
async fn a_cancel_ends_a_queued_job_once() {
    let jobs = FakeJobs::new();
    let queued = submit(&jobs, Some(spec("a-1"))).await.expect("recorded");
    let cancelled = cancel(&jobs, "a-1").await.expect("cancelled");
    let expected = Job {
        state: JobState::Cancelled.into(),
        times: Some(JobTimes {
            queued_at_ms: NOW_MS,
            ended_at_ms: Some(NOW_MS),
            ..JobTimes::default()
        }),
        ..queued
    };
    assert_eq!(cancelled, expected);
    assert_eq!(cancel(&jobs, "a-1").await, Ok(expected));
    assert_eq!(cancel(&jobs, "a-2").await, Err(Code::NotFound));
}

/// Asserts that a list answers every job in the order of their ids with no state named, and only the jobs in a state named
/// otherwise, in one page. Catches a filter that is ignored.
#[tokio::test]
async fn a_list_answers_the_jobs_of_the_states_named() {
    let jobs = FakeJobs::new();
    for id in ["b-2", "a-1", "c-3"] {
        submit(&jobs, Some(spec(id))).await.expect("recorded");
    }
    cancel(&jobs, "b-2").await.expect("cancelled");
    assert_eq!(list(&jobs, &[]).await, ["a-1", "b-2", "c-3"]);
    assert_eq!(list(&jobs, &[JobState::Queued]).await, ["a-1", "c-3"]);
    assert_eq!(
        list(&jobs, &[JobState::Cancelled, JobState::Running]).await,
        ["b-2"]
    );
    assert_eq!(
        list(&jobs, &[JobState::Running]).await,
        Vec::<String>::new()
    );
}

/// Asserts that a call the fake does not serve answers `UNIMPLEMENTED`, as the generated server's default does.
#[tokio::test]
async fn a_call_the_fake_does_not_serve_is_unimplemented() {
    let jobs = FakeJobs::new();
    let answer = jobs.get_logs(Request::new(GetLogsRequest::default())).await;
    assert_eq!(
        answer.map(|_| ()).map_err(|status| status.code()),
        Err(Code::Unimplemented)
    );
}
