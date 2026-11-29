//! The priority class `SubmitJob` records for a job (`submit.rs`, step 4): the class the
//! configuration gives the caller's client, whatever the request says, over both transports,
//! read back from the job tables. The tables and the service read one manual clock; nothing
//! sleeps.

use std::collections::BTreeMap;
use std::sync::Arc;
use std::time::Duration;

use js_jobs::{ClientName, JobClass, JobRecord, Retention};
use js_proto::v1::{self, SubmitJobRequest, SubmitJobResponse};
use js_state::ManualClock;

use super::Ctx;
use crate::agent_api::job_rig::{OneClock, START_MS, tables_on};
use crate::clock::SharedClock;
use crate::job_api::JobApi;
use crate::job_api::access_tests::{CI, clients};
use crate::job_api::writes_rig::{CEILING, Fixed, Via, Writes, id, wire};

/// The service behind the bearer layer of the clients `default` and `ci` (token [`CI`]), `ci`
/// of `class` and `default` of none.
async fn served(class: JobClass) -> Writes {
    let clock = Arc::new(ManualClock::default());
    clock.advance(Duration::from_millis(START_MS));
    let (_, jobs) = tables_on(Arc::clone(&clock), Retention::DEFAULT);
    let shared = SharedClock::new(OneClock(clock));
    let classes = BTreeMap::from([(ClientName::parse("ci").expect("a name"), class)]);
    let submit = Ctx::served(CEILING, Fixed::new(true));
    let api = JobApi::new(Arc::new(jobs), shared)
        .with_submit(submit)
        .classing(classes);
    Writes::over(api, clients()).await
}

/// The job `named` as the tables hold it.
fn stored(writes: &Writes, named: &str) -> JobRecord {
    writes
        .jobs
        .get_job(&id(named))
        .expect("the tables read")
        .expect("the job is recorded")
}

/// The job `named`, asking in every way a request can for more than its client's class: a
/// label naming a class and a priority above 0.
fn asking_for_release(named: &str) -> v1::JobSpec {
    v1::JobSpec {
        labels: BTreeMap::from([
            ("class".to_owned(), "release".to_owned()),
            ("qos".to_owned(), "release".to_owned()),
        ]),
        ..wire(named)
    }
}

/// Asserts that a job of the client `ci`, which the configuration puts in a class, is recorded
/// in that class, for each class, and that a job of the client `default`, which has none, is
/// recorded in the default class over gRPC and over JSON even when its request names `release`
/// in its labels. Catches a class not recorded, a class taken from the request (any bearer could
/// then raise its jobs), and a client given another client's class.
#[tokio::test]
async fn a_job_is_recorded_in_its_clients_class_and_no_request_raises_it() {
    for class in [JobClass::PrCheck, JobClass::Release] {
        let writes = served(class).await;
        let request = SubmitJobRequest {
            spec: Some(wire("ci-job")),
        };
        let answer: SubmitJobResponse = writes
            .grpc_as(CI, "SubmitJob", request)
            .await
            .expect("the job is accepted");
        assert!(answer.job.is_some(), "{class:?}");
        assert_eq!(stored(&writes, "ci-job").class, class);
        for (via, named) in [(Via::Grpc, "plain-grpc"), (Via::Json, "plain-json")] {
            writes
                .submit(via, &asking_for_release(named))
                .await
                .expect("the job is accepted");
            assert_eq!(
                stored(&writes, named).class,
                JobClass::Default,
                "{class:?} {via:?}"
            );
        }
    }
}

/// Asserts that a client's job is recorded at priority 0 whatever priority its request asks for,
/// so it cannot outrank the class the configuration gives it: `ci`, of the class `pr-check`,
/// asks for priority 5, is recorded at 0, and a release job recorded after it is ahead of it in
/// the queue; while the `default` client, an operator, keeps the priority it sets. Catches a
/// request's priority taken from a client, which orders before the class, so that any bearer
/// could put a check ahead of every release.
#[tokio::test]
async fn a_clients_priority_is_ignored_so_it_cannot_outrank_its_class() {
    let writes = served(JobClass::PrCheck).await;
    let raised = v1::JobSpec {
        priority: 5,
        ..wire("ci-raised")
    };
    let request = SubmitJobRequest { spec: Some(raised) };
    let _: SubmitJobResponse = writes
        .grpc_as(CI, "SubmitJob", request)
        .await
        .expect("the job is accepted");
    assert_eq!(stored(&writes, "ci-raised").priority, 0);
    let release = js_jobs::NewJob {
        id: Some(id("release")),
        spec: stored(&writes, "ci-raised").spec,
        priority: 0,
        client: None,
    };
    writes
        .jobs
        .insert_queued_classed(release, JobClass::Release, None)
        .expect("recorded");
    let queue: Vec<String> = writes
        .jobs
        .queued()
        .expect("the queue reads")
        .iter()
        .map(|job| job.id.to_string())
        .collect();
    assert_eq!(queue, ["release", "ci-raised"]);
    let operator = v1::JobSpec {
        priority: 2,
        ..wire("operator-job")
    };
    writes
        .submit(Via::Grpc, &operator)
        .await
        .expect("the job is accepted");
    assert_eq!(stored(&writes, "operator-job").priority, 2);
}
