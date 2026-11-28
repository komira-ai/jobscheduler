//! What a job read costs over a real Postgres store, as the server counts it by call: the
//! statements a `GetJob` sends and its hand-offs to the pool for blocking calls
//! (`js_request_statements_total` and `js_request_blocking_tasks_total` under `GetJob`). The
//! figures are today's: a change that cuts what a job read costs changes them here with it.
//!
//! The test needs a server (`KBF_TEST_POSTGRES_URL` names it) and fails without one. No
//! assertion depends on elapsed time.

use std::collections::BTreeMap;
use std::sync::Arc;

use js_jobs::{JobState, NewJob};
use js_proto::v1::GetJobRequest;
use js_proto::v1::job_service_server::JobService;
use js_registry::{PoolConfig, Registry, SequentialSessions};
use js_state::Store;
use js_state::postgres::{PostgresConfig, PostgresStore, test_database};
use js_types::{ManualClock, ProviderId, ResourceClass, Resources, Shape, Timestamp};
use tonic::Request;

use super::read::{Ctx, silence::Silence};
use super::roles::Caller;
use super::{JobApi, read_tests::tables};
use crate::agent_api::job_rig::{BOOKED, placed, spec};
use crate::clock::SharedClock;
use crate::config::Role;
use crate::metrics::{Meter, NoMetrics, Recorder, rendered};

/// A registry of one pool, the source of the hosts' graces a job read judges silence by.
fn registry(clock: &SharedClock) -> Registry {
    let resources = Resources::new(8000, 16 << 30, 0, None).unwrap();
    let shape = Shape::new(resources, BTreeMap::new());
    let provider = ProviderId::new("farm").unwrap();
    let pool = PoolConfig::new(provider, ResourceClass::gpu_host(), shape, 4);
    let placer = Arc::new(crate::sched::place::SchedPlacer::new(
        crate::sched::engine::Settings::default(),
        clock.clone(),
    ));
    let pools = (pool, Vec::new());
    Registry::with_pools(pools, clock.clone(), SequentialSessions::new(), placer).unwrap()
}

/// A `GetJob` of `job` as an operator, as the bearer layer hands it to the service.
fn get(job: &str) -> Request<GetJobRequest> {
    let mut request = Request::new(GetJobRequest {
        job_id: job.to_owned(),
    });
    let caller = Caller {
        name: js_jobs::ClientName::default_client(),
        role: Role::Operator,
    };
    request.extensions_mut().insert(caller);
    request
}

/// Asserts what two job reads cost over Postgres, as the server counts them under `GetJob`: a
/// queued job's read sends one statement (the job's row) on one hand-off, and a running job's
/// three on two (the job's row; then the store's clock and the row of its host, read for the
/// host's silence), so four statements on three hand-offs for the two. It catches a job read
/// that sends a statement more than these, and a call not counted under its name.
#[test]
fn a_job_read_is_counted_under_get_job_with_its_statements_and_hand_offs() {
    let database = test_database();
    let config = PostgresConfig::parse(&database.url()).unwrap();
    let store: Arc<dyn Store> = Arc::new(PostgresStore::open(&config).unwrap());
    let jobs = tables(store);
    let queued = NewJob {
        id: Some(js_jobs::JobId::parse("pg-queued").unwrap()),
        spec: spec(),
        priority: 0,
        client: None,
    };
    jobs.insert_queued(queued).unwrap();
    let running = placed(&jobs, "pg-running", "host-a", spec(), BOOKED).0.id;
    jobs.transition(&running, JobState::Placed, JobState::Starting)
        .unwrap();
    jobs.transition(&running, JobState::Starting, JobState::Running)
        .unwrap();
    let clock = SharedClock::new(ManualClock::new(Timestamp::from_millis(0)));
    let read = Ctx::default().with_silence(Silence::of(registry(&clock)));
    let recorder = Arc::new(Recorder::default());
    let meter = Meter::new(recorder.clone(), Arc::new(NoMetrics));
    let api = JobApi::new(jobs, clock).with_read(read).with_meter(meter);
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .build()
        .unwrap();
    runtime.block_on(async {
        for job in ["pg-queued", "pg-running"] {
            let answer = api.get_job(get(job)).await.unwrap().into_inner();
            assert_eq!(answer.job.unwrap().id, job);
        }
    });
    let text = rendered(&recorder);
    let counted: Vec<&str> = text
        .lines()
        .filter(|line| line.contains("{route=\"GetJob\"}") && !line.contains("duration"))
        .collect();
    assert_eq!(
        counted,
        [
            "js_requests_total{route=\"GetJob\"} 2",
            "js_request_statements_total{route=\"GetJob\"} 4",
            "js_request_blocking_tasks_total{route=\"GetJob\"} 3",
        ]
    );
}
