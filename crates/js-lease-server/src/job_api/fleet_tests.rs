//! The fleet calls over the server's own state: a registry on a manual clock with hosts
//! that said hello, the agent side that saves the bindings into a scratch directory, and the job tables over the in-memory store on a manual clock of its
//! own. The pools and the history come from the server's own status, usage sink and job
//! store, or from fakes where a test needs a view the server would take a provider to make. Nothing
//! here opens a socket or sleeps: gRPC runs over an in-memory stream.

use std::collections::{BTreeMap, BTreeSet};
use std::future::{Ready, ready};
use std::io;
use std::path::Path;
use std::task::{Context, Poll};

use axum::http::Uri;
use hyper_util::rt::TokioIo;
use js_agent_wire::{Hello, Phase as AgentPhase, Taint};
use js_jobs::interfere::Interfere;
use js_jobs::{DeclaredPort, EndReason, JobId, JobSpec, JobState, JobStore, Needs, NewJob};
use js_proto::FILE_DESCRIPTOR_SET;
use js_registry::{Credential, HostView, PoolConfig, Registry, SequentialSessions};
use js_scaler::Phase;
use js_state::Store;
use js_state::fake::{Fake, Flaw};
use js_testkit::dir::TestDir;
use js_types::{ManualClock, Timestamp};
use js_types::{MemoryHeadroom, ProviderId};
use js_types::{ResourceClass, Resources, Shape};
use js_usage::{Booked as UsageBooked, Used};
use prost_types::FileDescriptorSet;
use serde_json::{Value, json};
use tokio::io::DuplexStream;
use tonic::Code;
use tonic::codegen::tokio_stream;
use tonic::transport::{Channel, Endpoint, Server as GrpcServer};
use tonic_prost::prost::Message;
use tower::Service;

use super::*;
use crate::agent_api::job_rig::{BOOKED, placed, spec};
use crate::agents::Agents;
use crate::clock::SharedClock;
use crate::config::parse_token;
use crate::job_store::ServerJobs;
use crate::pool::{NextLaunch, NoOffer};
use crate::status::{Instances, LaunchView, OrphanView};
use crate::usage_js::{NodeUsage, no_names};

#[path = "fleet_hosts_tests.rs"]
mod hosts;
#[path = "fleet_pools_tests.rs"]
mod pools;
#[path = "fleet_providers_tests.rs"]
mod providers;
#[path = "fleet_usage_tests.rs"]
mod usage;

/// When the registry's clock starts, in milliseconds since the Unix epoch.
const T0: u64 = 1_800_000_000_000;

/// The shape the pool books and every host says hello with: 8 cores, 16 GiB, one GPU.
fn resources() -> Resources {
    Resources::new(8000, 16 << 30, 1, Some("nvidia-a100".to_owned())).unwrap()
}

/// The server under test: its shared state, the job service over it, and the handles a
/// test reads the state through.
struct Server {
    shared: Arc<Shared>,
    api: JobApi,
    registry: Registry,
    clock: ManualClock,
    store_clock: Arc<js_state::ManualClock>,
    store: Arc<Interfere<Fake>>,
    jobs: Arc<ServerJobs>,
    usage: Arc<Fake>,
    sink: Arc<NodeUsage>,
    dir: TestDir,
}

/// A server named `name`, with its agent side.
fn server(name: &str) -> Server {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../target/fleet_calls");
    let dir = TestDir::under(root, name);
    let clock = ManualClock::new(Timestamp::from_millis(T0));
    let shared_clock = SharedClock::new(clock.clone());
    let shape = Shape::new(
        resources(),
        BTreeMap::from([("arch".to_string(), "x86_64".to_string())]),
    );
    let pool = PoolConfig::new(
        ProviderId::new("burst").unwrap(),
        ResourceClass::gpu_host(),
        shape,
        4,
    );
    let placer = Arc::new(js_sched_placer::place::SchedPlacer::new(
        js_sched_placer::engine::Settings::default(),
        clock.clone(),
    ));
    let registry = Registry::with_sessions(
        pool,
        clock.clone(),
        SequentialSessions::new(),
        placer.clone(),
    );
    let store_clock = Arc::new(js_state::ManualClock::default());
    let store = Arc::new(Interfere::new(Fake::with_flaw(
        store_clock.clone(),
        Flaw::None,
    )));
    let dynamic: Arc<dyn Store> = store.clone();
    let job_history: Arc<dyn History> = Arc::new(StoreHistory(dynamic.clone()));
    let jobs =
        Arc::new(JobStore::new(Arc::new(dynamic), crate::job_store::ServerIds::random()).unwrap());
    let side = Agents::over(registry.clone(), &shared_clock, dir.path())
        .with_jobs(jobs.clone())
        .with_placer(placer);
    let token = parse_token(&[b'c'; 40]).unwrap();
    let shared = Arc::new(Shared::new(token, Arc::new(side)));
    let usage = Arc::new(Fake::with_flaw(Arc::default(), Flaw::None));
    let usage_store: Arc<dyn Store> = usage.clone();
    let sink = Arc::new(NodeUsage::over(usage_store, 1 << 20, 0, no_names()).unwrap());
    let status = PoolStatus::new(None, None, Vec::new(), shared_clock.clone());
    let history: Arc<dyn History> = Arc::new(SinkHistory(sink.clone()));
    let fleet = Ctx::served(shared.clone(), Arc::new(status), Some(history))
        .with_job_history(Some(job_history));
    let api = JobApi::new(jobs.clone(), shared_clock).with_fleet(fleet);
    Server {
        shared,
        api,
        registry,
        clock,
        store_clock,
        store,
        jobs,
        usage,
        sink,
        dir,
    }
}

impl Server {
    /// Says hello for `host`, serving, with the pool's shape.
    fn register(&self, host: &str) {
        let hello: Hello = serde_json::from_value(json!({
            "host_id": host,
            "pool": "burst",
            "agent_version": "0.1.0",
            "shape": {
                "cpu_millis": 8000,
                "memory_bytes": 17179869184u64,
                "gpus": 1,
                "gpu_class": "nvidia-a100",
            },
            "capabilities": { "arch": "x86_64" },
            "phase": "serving",
        }))
        .unwrap();
        self.registry
            .hello(&hello, &Credential::of_token(host))
            .unwrap();
    }

    /// The bindings file the agent side writes, if it has written one.
    fn bindings_file(&self) -> Option<String> {
        std::fs::read_to_string(self.dir.path().join("bindings")).ok()
    }
}

async fn list(api: &JobApi) -> Vec<wire::Host> {
    let listed = list_hosts(api, Request::new(ListHostsRequest {})).await;
    listed.unwrap().into_inner().hosts
}

fn find<'a>(hosts: &'a [wire::Host], id: &str) -> &'a wire::Host {
    hosts.iter().find(|host| host.id == id).unwrap()
}

async fn cordon(api: &JobApi, host: &str, secs: Option<u32>) -> Result<CordonHostResponse, Status> {
    let request = CordonHostRequest {
        host_id: host.to_owned(),
        cordon_secs: secs,
    };
    let answer = cordon_host(api, Request::new(request)).await;
    answer.map(Response::into_inner)
}

async fn uncordon(api: &JobApi, host: &str) -> Result<UncordonHostResponse, Status> {
    let request = UncordonHostRequest {
        host_id: host.to_owned(),
    };
    let answer = uncordon_host(api, Request::new(request)).await;
    answer.map(Response::into_inner)
}

async fn clear_taint(api: &JobApi, host: &str) -> Result<ClearHostTaintResponse, Status> {
    let request = ClearHostTaintRequest {
        host_id: host.to_owned(),
    };
    let answer = clear_host_taint(api, Request::new(request)).await;
    answer.map(Response::into_inner)
}

async fn retire(api: &JobApi, host: &str) -> Result<RetireHostResponse, Status> {
    let request = RetireHostRequest {
        host_id: host.to_owned(),
    };
    let answer = retire_host(api, Request::new(request)).await;
    answer.map(Response::into_inner)
}

/// A taint of reason `residue` that the check `daemonised-child` found after the run `run-1`.
fn residue() -> Taint {
    Taint {
        reason: "residue".to_owned(),
        run_id: Some("run-1".to_owned()),
        check: Some("daemonised-child".to_owned()),
    }
}

fn refused<T: fmt::Debug>(answer: Result<T, Status>) -> (Code, String) {
    let status = answer.unwrap_err();
    (status.code(), status.message().to_owned())
}

fn booking(
    job: &str,
    cpu: u64,
    memory: u64,
    disk: u64,
    gpus: u32,
    ports: &[u32],
) -> wire::HostBooking {
    wire::HostBooking {
        job_id: job.to_owned(),
        cpu_millis: cpu,
        memory_bytes: memory,
        disk_bytes: disk,
        gpus,
        host_ports: ports.to_vec(),
    }
}

/// The whole shape of `host` as one booking of `job`.
fn whole(host: &wire::Host, job: &str) -> wire::HostBooking {
    let shape = host.shape.as_ref().unwrap();
    let disk = shape.disk_bytes.unwrap_or(0);
    booking(
        job,
        shape.cpu_millis,
        shape.memory_bytes,
        disk,
        shape.gpus,
        &[],
    )
}

/// Asserts that each host lists exactly what is booked on it: on `h1` a whole-host job (as
/// the host's whole shape) and an ordinary job (its share and its declared host port), in
/// the order they were booked, not in job id order; on `h2` and `h3` nothing. A releasing
/// allocation (its cancel asked, its stop not confirmed) is still listed, and once it is
/// freed it is gone. It catches bookings read from the jobs instead of the allocations, a
/// releasing allocation dropped, and bookings on the wrong host.
#[tokio::test]
async fn the_host_list_shows_booked_resources() {
    let s = server("booked");
    s.register("h2");
    s.register("h1");
    s.register("h3");
    let whole_spec = JobSpec {
        needs: Needs::WholeHost,
        ..spec()
    };
    placed(&s.jobs, "job-w", "h1", whole_spec, Booked::WholeHost);
    s.store_clock.advance(Duration::from_secs(1));
    let ported = JobSpec {
        ports: vec![DeclaredPort {
            host: 8080,
            container: 80,
        }],
        ..spec()
    };
    let (job, _) = placed(&s.jobs, "job-a", "h1", ported, BOOKED);
    let hosts = list(&s.api).await;
    let ids: Vec<&str> = hosts.iter().map(|host| host.id.as_str()).collect();
    assert_eq!(ids, ["h1", "h2", "h3"]);
    let h1 = find(&hosts, "h1");
    let share = booking("job-a", 1500, 1 << 30, 2 << 30, 0, &[8080]);
    assert_eq!(h1.booked, [whole(h1, "job-w"), share.clone()]);
    assert!(find(&hosts, "h2").booked.is_empty());
    assert!(find(&hosts, "h3").booked.is_empty());

    s.jobs.request_cancel(&job.id).unwrap();
    s.jobs.mark_releasing(&job.id).unwrap();
    let hosts = list(&s.api).await;
    let h1 = find(&hosts, "h1");
    assert_eq!(h1.booked, [whole(h1, "job-w"), share]);
    s.jobs.free(&job.id, EndReason::Cancelled).unwrap();
    let hosts = list(&s.api).await;
    let h1 = find(&hosts, "h1");
    assert_eq!(h1.booked, [whole(h1, "job-w")]);
}

/// Asserts that a host listing that cannot read the job tables is `UNAVAILABLE`
/// `store-unavailable`, not a listing with nothing booked, and that a cordon whose job store
/// cannot be read is `UNAVAILABLE` `cordon-unsaved`: the job store keeps the cordon, so none
/// was placed. It catches a failed read taken as no booking, and a cordon acknowledged that no
/// server would keep the host out for.
#[tokio::test]
async fn a_listing_that_cannot_read_the_job_tables_is_unavailable() {
    let s = server("store-down");
    s.register("h1");
    let unavailable = (Code::Unavailable, STORE_UNAVAILABLE.to_owned());
    // The listing reads the rows' three tables first (rows, marks, taints; a failure of those is
    // logged and the registry's hosts are listed alone); the booking read after them fails.
    s.store.fail_read_after(3);
    let answer = list_hosts(&s.api, Request::new(ListHostsRequest {})).await;
    assert_eq!(refused(answer), unavailable);
    s.store.fail_read_after(0);
    let unsaved = (Code::Unavailable, CORDON_UNSAVED.to_owned());
    assert_eq!(refused(cordon(&s.api, "h1", Some(60)).await), unsaved);
    assert_eq!(list(&s.api).await.len(), 1);
}

/// Asserts that a second cordon of the same length with the clock unmoved reports the host
/// already cordoned and leaves its expiry and the one cordon saved as they were, that a
/// shorter one does not shorten it, and that the first uncordon lifts it and the second
/// succeeds lifting nothing. It catches a repeat that stacks, extends past the request,
/// shortens, or errors.
#[tokio::test]
async fn cordon_twice_is_cordon_once() {
    let s = server("cordon-twice");
    s.register("h1");
    let expires = Some(T0 + 600_000);
    let first = cordon(&s.api, "h1", Some(600)).await.unwrap();
    assert!(!first.already_cordoned);
    assert_eq!(first.host.unwrap().cordon_expires_at_ms, expires);
    let second = cordon(&s.api, "h1", Some(600)).await.unwrap();
    assert!(second.already_cordoned);
    assert_eq!(second.host.unwrap().cordon_expires_at_ms, expires);
    let bound = s.registry.bindings();
    let cordoned: Vec<_> = bound
        .values()
        .filter_map(|binding| binding.cordon_until_ms())
        .collect();
    assert_eq!(cordoned, [T0 + 600_000]);
    let saved = s.bindings_file().unwrap();
    assert_eq!(saved.matches("cordon_until_ms").count(), 1, "{saved}");
    let shorter = cordon(&s.api, "h1", Some(60)).await.unwrap();
    assert!(shorter.already_cordoned);
    assert_eq!(shorter.host.unwrap().cordon_expires_at_ms, expires);

    let lifted = uncordon(&s.api, "h1").await.unwrap();
    assert!(lifted.lifted);
    assert_eq!(lifted.host.unwrap().cordon_expires_at_ms, None);
    let again = uncordon(&s.api, "h1").await.unwrap();
    assert!(!again.lifted);
    assert_eq!(again.host.unwrap().cordon_expires_at_ms, None);
    assert!(!s.bindings_file().unwrap().contains("cordon_until_ms"));
}

/// Asserts the length of an operator's cordon: 48 hours is kept whole (an operator's cordon
/// is not renewed, so it is not cut to the host route's hour), a length past seven days is cut
/// to seven days, no length is 300 s, and zero is `INVALID_ARGUMENT` `invalid-cordon` and
/// places nothing. It catches an operator's cordon that lapses after an hour, so a host taken
/// out for two days goes back into placement with no one asking.
#[tokio::test]
async fn cordon_is_clamped_and_zero_is_refused() {
    let s = server("cordon-clamp");
    s.register("h1");
    let two_days = cordon(&s.api, "h1", Some(48 * 3600)).await.unwrap();
    let until = two_days.host.unwrap().cordon_expires_at_ms;
    assert_eq!(until, Some(T0 + 48 * 3_600_000));
    uncordon(&s.api, "h1").await.unwrap();
    let cut = cordon(&s.api, "h1", Some(8 * 24 * 3600)).await.unwrap();
    let week = T0 + 7 * 24 * 3_600_000;
    assert_eq!(cut.host.unwrap().cordon_expires_at_ms, Some(week));
    uncordon(&s.api, "h1").await.unwrap();
    let default = cordon(&s.api, "h1", None).await.unwrap();
    assert_eq!(
        default.host.unwrap().cordon_expires_at_ms,
        Some(T0 + 300_000)
    );
    uncordon(&s.api, "h1").await.unwrap();
    let zero = cordon(&s.api, "h1", Some(0)).await;
    assert_eq!(
        refused(zero),
        (Code::InvalidArgument, INVALID_CORDON.to_owned())
    );
    let own = s.registry.own_host(&HostId::new("h1").unwrap()).unwrap();
    assert_eq!(own.cordon_until, None);
}

/// Asserts that a cordon or an uncordon of a host the registry does not hold (one that never
/// said hello, or an id no host can have) is `NOT_FOUND` `unknown-host` and writes nothing.
/// It catches an unknown host answered as cordoned.
#[tokio::test]
async fn cordon_of_an_unknown_host_is_not_found() {
    let unknown = (Code::NotFound, UNKNOWN_HOST.to_owned());
    let s = server("cordon-unknown");
    s.register("h1");
    for host in ["h9", "Not A Host!", ""] {
        assert_eq!(refused(cordon(&s.api, host, Some(60)).await), unknown);
        assert_eq!(refused(uncordon(&s.api, host).await), unknown);
    }
    assert_eq!(s.bindings_file(), None);
}

/// Asserts that a cordon placed by the call keeps a queued job off the host, and that once
/// the call lifts it the next pass places the job there. It shows the call reaches the
/// registry's own cordon, the one placement reads, and not a copy of it.
#[tokio::test]
async fn a_cordoned_host_takes_no_job() {
    let s = server("cordon-placement");
    s.register("h1");
    let agents = s.shared.agents();
    let id = JobId::parse("job-q").unwrap();
    let new = NewJob {
        id: Some(id.clone()),
        spec: spec(),
        priority: 0,
        client: None,
    };
    s.jobs.insert_queued(new).unwrap();
    cordon(&s.api, "h1", Some(600)).await.unwrap();
    agents.place_jobs();
    assert_eq!(
        s.jobs.get_job(&id).unwrap().unwrap().state,
        JobState::Queued
    );
    uncordon(&s.api, "h1").await.unwrap();
    agents.place_jobs();
    assert_eq!(
        s.jobs.get_job(&id).unwrap().unwrap().state,
        JobState::Placed
    );
}

/// Asserts that a cordon and an uncordon whose bindings cannot be written are `UNAVAILABLE`
/// `cordon-unsaved`, that each holds on this server all the same, and that the same call
/// repeated once the write works is the retry. It catches an unsaved cordon acknowledged,
/// and one rolled back.
#[tokio::test]
async fn cordon_unsaved_is_unavailable_but_holds() {
    let s = server("cordon-unsaved");
    s.register("h1");
    let blocker = s.dir.path().join("bindings.tmp");
    std::fs::create_dir(&blocker).unwrap();
    let unsaved = (Code::Unavailable, CORDON_UNSAVED.to_owned());
    assert_eq!(refused(cordon(&s.api, "h1", Some(600)).await), unsaved);
    let id = HostId::new("h1").unwrap();
    let held = s.registry.own_host(&id).unwrap().cordon_until;
    assert_eq!(held, Some(Timestamp::from_millis(T0 + 600_000)));
    assert_eq!(s.shared.agent_errors(), 1);
    assert_eq!(refused(uncordon(&s.api, "h1").await), unsaved);
    assert_eq!(s.registry.own_host(&id).unwrap().cordon_until, None);
    std::fs::remove_dir(&blocker).unwrap();
    let retried = cordon(&s.api, "h1", Some(600)).await.unwrap();
    assert!(!retried.already_cordoned);
    assert!(s.bindings_file().unwrap().contains("cordon_until_ms"));
}

/// Asserts `RetireHost` over the server's own state (bindings in the file): a live host is
/// refused `FAILED_PRECONDITION` `host-live` and stays held; once it is lost, a retirement whose
/// bindings file cannot be written is `UNAVAILABLE` `retire-unsaved`, the registry having
/// forgotten the host; the same call once the file can be written answers `retired` false and
/// leaves a bindings file without the host, and the listing no longer holds it. Catches a live
/// host retired, an unsaved retirement acknowledged, and a repeat that cannot finish the save
/// (a restart would put the host back from the file).
#[tokio::test]
async fn a_retire_refuses_a_live_host_and_its_repeat_finishes_an_unsaved_one() {
    let s = server("retire-unsaved");
    s.register("h1");
    assert!(s.shared.agents().save_bindings().await);
    assert!(s.bindings_file().unwrap().contains("h1"));
    let id = HostId::new("h1").unwrap();
    let live = (Code::FailedPrecondition, HOST_LIVE.to_owned());
    assert_eq!(refused(retire(&s.api, "h1").await), live);
    assert!(
        s.registry.own_host(&id).is_some(),
        "a live host was forgotten"
    );

    let past_grace = js_agent_wire::DEFAULT_GRACE_MS + 1;
    s.clock.advance(Duration::from_millis(past_grace));
    let blocker = s.dir.path().join("bindings.tmp");
    std::fs::create_dir(&blocker).unwrap();
    let unsaved = (Code::Unavailable, RETIRE_UNSAVED.to_owned());
    assert_eq!(refused(retire(&s.api, "h1").await), unsaved);
    assert!(s.registry.own_host(&id).is_none());
    assert!(
        s.bindings_file().unwrap().contains("h1"),
        "the file was written"
    );
    std::fs::remove_dir(&blocker).unwrap();
    assert!(!retire(&s.api, "h1").await.unwrap().retired);
    assert!(!s.bindings_file().unwrap().contains("h1"));
    assert!(list(&s.api).await.iter().all(|host| host.id != "h1"));
}

/// Asserts the operator's clear end to end over the server's own state: a tainted host (its
/// taint in the registry and in the bindings file) takes no queued job and `ListHosts` shows
/// its reason; the call answers `cleared` with the reason, `ListHosts` and the host in the
/// answer show no taint, the bindings file holds none, and the next pass places the queued job
/// on it; a second call answers `cleared` false and, with the file removed first, writes no
/// file. It catches a clear that forgets the taint in memory only (the file would bring it
/// back), one that leaves placement refusing the host, and a repeat that writes or claims a
/// clear.
#[tokio::test]
async fn a_cleared_taint_is_gone_from_the_listing_the_file_and_placement() {
    let s = server("taint-clear");
    s.register("h1");
    let id = HostId::new("h1").unwrap();
    assert!(s.registry.taint_host(&id, residue()));
    let agents = s.shared.agents();
    assert!(agents.save_bindings().await);
    assert_eq!(find(&list(&s.api).await, "h1").taint_reason, "residue");
    assert!(s.bindings_file().unwrap().contains("taint_reason"));
    let job = JobId::parse("job-t").unwrap();
    let new = NewJob {
        id: Some(job.clone()),
        spec: spec(),
        priority: 0,
        client: None,
    };
    s.jobs.insert_queued(new).unwrap();
    agents.place_jobs();
    let state = s.jobs.get_job(&job).unwrap().unwrap().state;
    assert_eq!(state, JobState::Queued);

    let cleared = clear_taint(&s.api, "h1").await.unwrap();
    assert!(cleared.cleared);
    assert_eq!(cleared.cleared_reason, "residue");
    assert_eq!(cleared.host.unwrap().taint_reason, "");
    assert_eq!(find(&list(&s.api).await, "h1").taint_reason, "");
    assert!(!s.bindings_file().unwrap().contains("taint_reason"));
    agents.place_jobs();
    let state = s.jobs.get_job(&job).unwrap().unwrap().state;
    assert_eq!(state, JobState::Placed);

    std::fs::remove_file(s.dir.path().join("bindings")).unwrap();
    let again = clear_taint(&s.api, "h1").await.unwrap();
    assert!(!again.cleared);
    assert_eq!(again.cleared_reason, "");
    assert_eq!(again.host.unwrap().id, "h1");
    assert_eq!(s.bindings_file(), None);
}

/// Asserts that a clear of a host the registry does not hold (one that never said hello, or
/// an id no host can have) is `NOT_FOUND` `unknown-host` and writes nothing, and that a clear
/// of a host with no taint answers `cleared` false and leaves no taint in the bindings (it
/// saves bindings that were never saved, which is the retry of an earlier failed save). It
/// catches an unknown host answered as cleared or written, and a clean host's clear that
/// writes a taint.
#[tokio::test]
async fn clearing_an_unknown_host_is_not_found_and_a_clean_host_writes_nothing() {
    let unknown = (Code::NotFound, UNKNOWN_HOST.to_owned());
    let s = server("taint-clear-unknown");
    s.register("h1");
    for host in ["h9", "Not A Host!", ""] {
        assert_eq!(refused(clear_taint(&s.api, host).await), unknown);
    }
    assert_eq!(s.bindings_file(), None);
    let clean = clear_taint(&s.api, "h1").await.unwrap();
    assert!(!clean.cleared);
    assert_eq!(clean.cleared_reason, "");
    let saved = s.bindings_file().unwrap_or_default();
    assert!(!saved.contains("taint"), "{saved}");
    assert_eq!(s.shared.agent_errors(), 0);
}

/// Asserts that a clear whose bindings file cannot be written is `UNAVAILABLE`
/// `taint-unsaved` (not the cordon's code), counts the failed write, and holds on this
/// server all the same: the listing shows no taint afterwards. A repeat once the write works
/// answers `cleared` false and saves the file without the taint. It catches an unsaved clear
/// acknowledged as saved, one rolled back, and a repeat that never retries the save.
#[tokio::test]
async fn an_unsaved_clear_is_unavailable_with_its_own_code_but_holds() {
    let s = server("taint-unsaved");
    s.register("h1");
    assert!(
        s.registry
            .taint_host(&HostId::new("h1").unwrap(), residue())
    );
    let blocker = s.dir.path().join("bindings.tmp");
    std::fs::create_dir(&blocker).unwrap();
    let unsaved = (Code::Unavailable, TAINT_UNSAVED.to_owned());
    assert_eq!(refused(clear_taint(&s.api, "h1").await), unsaved);
    assert_eq!(s.shared.agent_errors(), 1);
    assert_eq!(find(&list(&s.api).await, "h1").taint_reason, "");
    std::fs::remove_dir(&blocker).unwrap();
    let retried = clear_taint(&s.api, "h1").await.unwrap();
    assert!(!retried.cleared);
    let saved = s.bindings_file().unwrap();
    assert!(!saved.contains("taint_reason"), "{saved}");
}

/// An ended booking of `id`, ending at `end`.
fn ended(id: &str, end: u64) -> EndedRow {
    EndedRow {
        id: AllocationId::parse(id).unwrap(),
        profile: None,
        host: None,
        booked: None,
        queued_ms: None,
        run_ms: None,
        ended_reason: EndedReason::Released,
        drain_outcome: DrainOutcome::None,
        give_up_outcome: None,
        estimated_end: None,
        actual_end: end,
        error_ms: None,
        used: None,
        cpu_series: None,
        class: Default::default(),
        attempt: None,
        memory_series: None,
        started_ms: None,
        prediction: None,
    }
}

/// Everything the reads could change: the registry's hosts, the bindings file, the job
/// tables, the usage rows, and the counters of failed writes and of the sink.
type Snapshot = (
    Vec<HostView>,
    Option<String>,
    Vec<(String, js_state::Versioned)>,
    Vec<(String, js_state::Versioned)>,
    u64,
    crate::usage::SinkCounters,
);

fn snapshot(s: &Server) -> Snapshot {
    (
        s.registry.hosts(),
        s.bindings_file(),
        s.store.scan_prefix("").unwrap(),
        s.usage.scan_prefix("").unwrap(),
        s.shared.agent_errors(),
        s.sink.counters(),
    )
}

/// Asserts that ten rounds of every read (the hosts, the pools, the providers and the
/// usage), with the clock moving between them, leave the registry, the bindings, the job
/// tables, the usage rows and every counter as they were. It catches a read that records,
/// expires, books or counts anything.
#[tokio::test]
async fn reads_change_nothing() {
    let s = server("reads");
    s.register("h2");
    s.register("h1");
    placed(&s.jobs, "job-a", "h1", spec(), BOOKED);
    cordon(&s.api, "h1", Some(600)).await.unwrap();
    for end in [10, 20, 30] {
        s.sink
            .allocation_ended(&ended(&format!("u{end}"), end))
            .unwrap();
    }
    let before = snapshot(&s);
    for _ in 0..10 {
        s.clock.advance(Duration::from_millis(1));
        s.store_clock.advance(Duration::from_millis(1));
        assert_eq!(list(&s.api).await.len(), 2);
        let pools = list_pools(&s.api, Request::new(ListPoolsRequest {})).await;
        assert!(pools.unwrap().into_inner().pools.is_empty());
        let providers = list_providers(&s.api, Request::new(ListProvidersRequest {})).await;
        assert!(providers.unwrap().into_inner().providers.is_empty());
        let usage = get_usage(&s.api, Request::new(GetUsageRequest::default())).await;
        assert_eq!(usage.unwrap().into_inner().records.len(), 3);
    }
    assert_eq!(snapshot(&s), before);
}

/// A job service whose fleet group is served over `hosts`, `pools` and `history`, over job
/// tables of its own.
fn api_over(
    hosts: Arc<dyn Hosts>,
    pools: Arc<dyn Pools>,
    history: Option<Arc<dyn History>>,
) -> JobApi {
    let store: Arc<dyn Store> = Arc::new(Fake::with_flaw(Arc::default(), Flaw::None));
    let jobs =
        Arc::new(JobStore::new(Arc::new(store), crate::job_store::ServerIds::random()).unwrap());
    let clock = SharedClock::new(ManualClock::new(Timestamp::from_millis(T0)));
    JobApi::new(jobs, clock).with_fleet(Ctx::served(hosts, pools, history))
}

/// The hosts of a fake: listed from these registry views, as the server lists them, and
/// answering every cordon, uncordon and clear of a taint with `answer` (a clear that `answer`
/// accepts cleared a taint of reason `residue`), and every retirement with `retired`, noting
/// the host each one named in `retire_asked`.
struct FakeHosts {
    views: Vec<HostView>,
    answer: Result<bool, Refused>,
    retired: Result<bool, Refused>,
    retire_asked: std::sync::Mutex<Vec<HostId>>,
}

impl FakeHosts {
    fn new() -> FakeHosts {
        FakeHosts {
            views: Vec::new(),
            answer: Ok(true),
            retired: Ok(true),
            retire_asked: std::sync::Mutex::default(),
        }
    }
}

#[tonic::async_trait]
impl Hosts for FakeHosts {
    async fn hosts(&self) -> HostList {
        HostList::of(self.views.clone())
    }

    async fn cordon(&self, _: &HostId, _: Duration) -> Result<bool, Refused> {
        self.answer
    }

    async fn uncordon(&self, _: &HostId) -> Result<bool, Refused> {
        self.answer
    }

    async fn clear_taint(&self, _: &HostId) -> Result<Option<String>, Refused> {
        let cleared = self.answer?;
        Ok(cleared.then(|| "residue".to_owned()))
    }

    async fn retire(&self, host: &HostId) -> Result<bool, Refused> {
        self.retire_asked.lock().unwrap().push(host.clone());
        self.retired
    }
}

/// Pools from a function that builds the view.
struct FakePools(fn() -> PoolsView);

impl Pools for FakePools {
    fn pools(&self) -> PoolsView {
        (self.0)()
    }
}

fn no_pools() -> PoolsView {
    PoolsView {
        pools: Vec::new(),
        warnings: Vec::new(),
        logs: None,
        store: None,
    }
}

/// Asserts that a context is equal to its clone and to nothing else (another context over
/// other handles, the default), and that its debug text names its handles without their
/// contents. It catches a context compared by what it holds rather than by which handles.
#[test]
fn a_context_is_equal_to_its_clone_only() {
    let hosts: Arc<dyn Hosts> = Arc::new(FakeHosts::new());
    let pools: Arc<dyn Pools> = Arc::new(FakePools(no_pools));
    let served = Ctx::served(hosts, pools.clone(), None);
    assert_eq!(served.clone(), served);
    assert_ne!(served, Ctx::default());
    let other = Ctx::served(Arc::new(FakeHosts::new()), pools, None);
    assert_ne!(served, other);
    let debug = format!("{served:?}");
    assert!(debug.contains("Handle"), "{debug}");
}

/// A connector that hands the channel one end of an in-memory stream, once.
struct InMemory(Option<DuplexStream>);

impl Service<Uri> for InMemory {
    type Response = TokioIo<DuplexStream>;
    type Error = io::Error;
    type Future = Ready<Result<Self::Response, Self::Error>>;

    fn poll_ready(&mut self, _: &mut Context<'_>) -> Poll<Result<(), Self::Error>> {
        Poll::Ready(Ok(()))
    }

    fn call(&mut self, _: Uri) -> Self::Future {
        let stream = self.0.take().map(TokioIo::new);
        ready(stream.ok_or(io::Error::from(io::ErrorKind::NotConnected)))
    }
}

/// Asserts that each of the six calls without the service's bearer token is
/// `UNAUTHENTICATED` over gRPC, the bearer layer being the only gate (no private-address
/// check is applied), and that with it the calls are served. It catches the fleet calls
/// left outside the bearer layer, or behind a gate of their own.
#[tokio::test]
async fn fleet_calls_need_the_service_token() {
    use js_proto::v1::job_service_client::JobServiceClient;
    let s = server("auth");
    s.register("h1");
    let token = parse_token(&[b'f'; 40]).unwrap();
    let token = crate::config::Clients::only(&token, "--token-file");
    let token = crate::config::LiveClients::new(token);
    let api = Arc::new(s.api);
    let (client_end, server_end) = tokio::io::duplex(64 * 1024);
    let service = super::super::grpc(api, token);
    let incoming = tokio_stream::once(Ok::<_, io::Error>(server_end));
    tokio::spawn(GrpcServer::builder().serve_with_incoming(service, incoming));
    let channel: Channel = Endpoint::from_static("http://in-process.invalid")
        .connect_with_connector(InMemory(Some(client_end)))
        .await
        .unwrap();
    let mut client = JobServiceClient::new(channel);
    let host = || "h1".to_owned();
    let codes = [
        client.list_hosts(ListHostsRequest {}).await.map(drop),
        client
            .cordon_host(CordonHostRequest {
                host_id: host(),
                cordon_secs: None,
            })
            .await
            .map(drop),
        client
            .uncordon_host(UncordonHostRequest { host_id: host() })
            .await
            .map(drop),
        client.list_pools(ListPoolsRequest {}).await.map(drop),
        client
            .list_providers(ListProvidersRequest {})
            .await
            .map(drop),
        client.get_usage(GetUsageRequest::default()).await.map(drop),
    ];
    for code in codes {
        assert_eq!(code.unwrap_err().code(), Code::Unauthenticated);
    }
    assert_eq!(
        s.registry
            .own_host(&HostId::new("h1").unwrap())
            .unwrap()
            .cordon_until,
        None
    );
    let mut request = tonic::Request::new(ListHostsRequest {});
    let bearer = format!("Bearer {}", "f".repeat(40));
    request
        .metadata_mut()
        .insert("authorization", bearer.parse().unwrap());
    let hosts = client.list_hosts(request).await.unwrap().into_inner().hosts;
    assert_eq!(hosts.len(), 1);
}

/// A prediction whose CPU and memory have the given bases and whose hosts are present or not.
fn prediction_of(
    mode: js_types::CurveMode,
    cpu: js_types::CpuBasis,
    memory: js_types::MemoryBasis,
    hosts: bool,
) -> js_types::Prediction {
    use js_types::{CpuPrediction, HostProjection, MemoryPrediction, Prediction, Slots};
    let slots = |value: u64| Slots::new(vec![value; js_types::PREDICTION_SLOTS]).unwrap();
    let host = |value: u64| HostProjection {
        charged: slots(value),
        residual: value + 1,
        limit: value + 2,
    };
    Prediction {
        at_ms: 77,
        mode,
        cpu: CpuPrediction {
            flat_millis: 1_500,
            basis: cpu,
            booked_by_curve: true,
            kind_curve: None,
        },
        memory: MemoryPrediction {
            flat_mib: 256,
            basis: memory,
        },
        host_cpu: hosts.then(|| host(10)),
        host_memory: hosts.then(|| host(20)),
    }
}

/// Asserts that an ended booking tells the curve of its job's kind when the prediction holds
/// one, whatever the basis (the kind's 65 values beside a curve basis that booked it, and
/// beside a named basis that booked nothing), and tells none when the prediction holds none.
#[test]
fn an_ended_booking_is_told_with_the_curve_of_its_kind_when_it_has_one() {
    use js_types::{CpuBasis, CurveMode, MemoryBasis, Slots};
    let slots = |value: u64| Slots::new(vec![value; js_types::PREDICTION_SLOTS]).unwrap();
    let told_cpu = |basis: CpuBasis, kind: Option<Slots>| {
        let mut prediction = prediction_of(CurveMode::On, basis, MemoryBasis::NoProfile, false);
        prediction.cpu.kind_curve = kind;
        let row = EndedRow {
            prediction: Some(prediction),
            ..ended("job-k", 9_000)
        };
        record(row).prediction.unwrap().cpu.unwrap()
    };
    let booked = told_cpu(CpuBasis::Curve(slots(6)), Some(slots(6)));
    assert_eq!(booked.kind_curve_millis, vec![6; 65]);
    let recorded = told_cpu(CpuBasis::Named, Some(slots(8)));
    assert_eq!(recorded.kind_curve_millis, vec![8; 65]);
    assert!(recorded.curve_millis.is_empty());
    let none = told_cpu(CpuBasis::Named, None);
    assert!(none.kind_curve_millis.is_empty());
}

/// Asserts that an ended booking is told with its prediction mapped field for field: both
/// modes; every basis of the CPU (a curve's 65 values, named, no profile, and a gated one with
/// the names of the checks that failed) and of the memory (a curve's 65 values, named, no
/// profile, unscored), a curve told only for a curve basis; the host projections present and
/// absent; and the start and the class name as the row holds them, present and absent.
#[test]
fn an_ended_booking_is_told_with_its_prediction_its_start_and_its_class() {
    use js_types::{CpuBasis, CurveChecks, CurveMode, MemoryBasis, Slots};
    let slots = |value: u64| Slots::new(vec![value; js_types::PREDICTION_SLOTS]).unwrap();
    let gated = CurveChecks {
        scored: true,
        shaped: false,
        calibrated: true,
        usable: false,
    };
    let told = record;
    let with = |prediction| EndedRow {
        prediction: Some(prediction),
        started_ms: Some(5_000),
        class: Some("build".to_owned()),
        ..ended("job-p", 9_000)
    };
    let first = told(with(prediction_of(
        CurveMode::On,
        CpuBasis::Curve(slots(3)),
        MemoryBasis::Curve(slots(4)),
        true,
    )));
    assert_eq!(first.started_at_ms, Some(5_000));
    assert_eq!(first.class_name.as_deref(), Some("build"));
    let p = first.prediction.unwrap();
    assert_eq!((p.at_ms, p.mode), (77, i32::from(wire::PredictionMode::On)));
    let cpu = p.cpu.unwrap();
    assert_eq!(cpu.flat_millis, 1_500);
    assert_eq!(cpu.basis, i32::from(wire::PredictionBasis::Curve));
    assert_eq!(cpu.curve_millis, vec![3; 65]);
    assert!(cpu.failed_checks.is_empty());
    assert!(cpu.judged_by_curve);
    let memory = p.memory.unwrap();
    assert_eq!(memory.flat_mib, 256);
    assert_eq!(memory.basis, i32::from(wire::PredictionBasis::Curve));
    assert_eq!(memory.curve_mib, vec![4; 65]);
    let host_cpu = p.host_cpu.unwrap();
    assert_eq!(
        (host_cpu.charged, host_cpu.residual, host_cpu.limit),
        (vec![10; 65], 11, 12)
    );
    let host_memory = p.host_memory.unwrap();
    assert_eq!(
        (host_memory.charged, host_memory.residual, host_memory.limit),
        (vec![20; 65], 21, 22)
    );

    let second = told(with(prediction_of(
        CurveMode::Shadow,
        CpuBasis::Gated(gated),
        MemoryBasis::Unscored,
        false,
    )));
    let p = second.prediction.unwrap();
    assert_eq!(p.mode, i32::from(wire::PredictionMode::Shadow));
    let cpu = p.cpu.unwrap();
    assert_eq!(cpu.basis, i32::from(wire::PredictionBasis::Gated));
    assert!(cpu.curve_millis.is_empty());
    assert_eq!(cpu.failed_checks, ["shaped", "usable"]);
    let memory = p.memory.unwrap();
    assert_eq!(memory.basis, i32::from(wire::PredictionBasis::Unscored));
    assert!(memory.curve_mib.is_empty());
    assert_eq!((p.host_cpu, p.host_memory), (None, None));

    let third = told(with(prediction_of(
        CurveMode::On,
        CpuBasis::Named,
        MemoryBasis::Named,
        false,
    )));
    let p = third.prediction.unwrap();
    let (cpu, memory) = (p.cpu.unwrap(), p.memory.unwrap());
    assert_eq!(cpu.basis, i32::from(wire::PredictionBasis::Named));
    assert_eq!(memory.basis, i32::from(wire::PredictionBasis::Named));
    assert!(cpu.curve_millis.is_empty() && memory.curve_mib.is_empty());

    let fourth = told(with(prediction_of(
        CurveMode::On,
        CpuBasis::NoProfile,
        MemoryBasis::NoProfile,
        false,
    )));
    let p = fourth.prediction.unwrap();
    let (cpu, memory) = (p.cpu.unwrap(), p.memory.unwrap());
    assert_eq!(cpu.basis, i32::from(wire::PredictionBasis::NoProfile));
    assert_eq!(memory.basis, i32::from(wire::PredictionBasis::NoProfile));

    let fifth = told(with(prediction_of(
        CurveMode::On,
        CpuBasis::Named,
        MemoryBasis::HeldOut,
        false,
    )));
    let memory = fifth.prediction.unwrap().memory.unwrap();
    assert_eq!(memory.basis, i32::from(wire::PredictionBasis::HeldOut));
    assert!(memory.curve_mib.is_empty());

    let none = told(ended("job-n", 9_000));
    assert_eq!(none.prediction, None);
    assert_eq!(none.started_at_ms, None);
    assert_eq!(none.class_name, None);
}
