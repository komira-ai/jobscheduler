//! A pool file that leaves `max_machines` out, over servers that hold the job tables: the pool
//! is bounded by what its hosts report, so no count of rows over every server's hellos refuses a
//! new host, and the operator's retirement of a lost host id works as in a capped pool. A
//! whole-node pool file loads without the key too, and its whole hosts are bounded by the hosts
//! that joined, counted when the pass over the queued jobs decides. Servers share one store and
//! one manual clock; hellos go through the route; nothing sleeps.

use std::sync::Arc;
use std::time::Duration;

use js_agent_wire::Welcome;
use js_jobs::Retention;
use js_registry::{Registry, SequentialSessions};
use js_state::ManualClock as StoreClock;
use js_testkit::dir::TestDir;
use js_types::HostId;
use serde_json::json;

use js_jobs::{AllocationStep, Booked, JobId, JobSpec, JobState, Needs, NewJob};

use super::job_rig::{OneClock, START_MS, spec, tables_on};
use super::{Agents, Bytes, Refused, serve_hello};
use crate::agent_pool::parse;
use crate::clock::SharedClock;
use crate::job_store::ServerJobs;

/// The pool file of the servers: no `max_machines`, so the pool has no machine cap.
const POOL: &str = "name = \"farm\"\nclass = \"build-host\"\n\n\
                    [shape]\ncpu_millis = 8000\nmemory_bytes = 17179869184\n\n\
                    [capabilities]\narch = \"x86_64\"\n";

/// A server holding the job tables, whose one pool is [`POOL`] as the pool file loads it, and
/// the directory its agent side keeps its files in.
struct Server {
    agents: Arc<Agents>,
    _dir: TestDir,
}

type Tables = (
    Arc<js_jobs::interfere::Interfere<js_state::fake::Fake>>,
    Arc<ServerJobs>,
);

/// The pool file of a whole-node pool with no `max_machines`, and `extra` lines after its
/// class (a whole-node key).
fn whole_pool(extra: &str) -> String {
    let class = "class = \"build-host\"\n";
    POOL.replace(class, &format!("class = \"whole-node\"\n{extra}\n"))
}

/// A server named `name` over `tables` on `clock`.
fn server(name: &str, tables: &Tables, clock: &Arc<StoreClock>) -> Server {
    server_of(name, POOL, tables, clock)
}

/// A server named `name` whose one pool is the file `pool`, over `tables` on `clock`, that
/// places the queued jobs with `js-sched` when the tests run its pass ([`Server::tick`]).
fn server_of(name: &str, pool: &str, (store, jobs): &Tables, clock: &Arc<StoreClock>) -> Server {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../target/agent_uncapped");
    let dir = TestDir::under(root, name);
    let shared = SharedClock::new(OneClock(Arc::clone(clock)));
    let pool = parse(pool).unwrap();
    let settings = crate::sched::engine::Settings::default();
    let placer = Arc::new(crate::sched::place::SchedPlacer::new(
        settings,
        shared.clone(),
    ));
    let sessions = SequentialSessions::new();
    let registry = Registry::with_sessions(pool, shared.clone(), sessions, placer.clone());
    let agents = Agents::over(registry, &shared, dir.path())
        .with_jobs_over(Arc::clone(jobs), store)
        .with_placer(placer);
    Server {
        agents: Arc::new(agents),
        _dir: dir,
    }
}

impl Server {
    /// The job half of the server's tick, twice: the first pass may only queue a job in the
    /// engine and the second grant it a host.
    fn tick(&self) {
        for _ in 0..2 {
            self.agents.job_pass();
            self.agents.registry.advance();
            self.agents.place_jobs();
        }
    }
}

/// One server named `name` whose one pool is the file `pool`, over a fresh store at
/// [`START_MS`], and its tables.
fn one_server(name: &str, pool: &str) -> (Server, Tables) {
    let clock = Arc::new(StoreClock::default());
    clock.advance(Duration::from_millis(START_MS));
    let (store, jobs) = tables_on(Arc::clone(&clock), Retention::DEFAULT);
    let tables = (store, Arc::new(jobs));
    (server_of(name, pool, &tables, &clock), tables)
}

/// Two servers named after `name` over one fresh store and one clock, at [`START_MS`].
fn two_servers(name: &str) -> (Server, Server, Tables, Arc<StoreClock>) {
    let clock = Arc::new(StoreClock::default());
    clock.advance(Duration::from_millis(START_MS));
    let (store, jobs) = tables_on(Arc::clone(&clock), Retention::DEFAULT);
    let tables = (store, Arc::new(jobs));
    let first = server(&format!("{name}_first"), &tables, &clock);
    let second = server(&format!("{name}_second"), &tables, &clock);
    (first, second, tables, clock)
}

/// The hello of `name` into the pool `farm` through the route of `server`, with the certificate
/// of `name`.
async fn hello(server: &Server, name: &str) -> Result<Welcome, Refused> {
    let said = json!({
        "host_id": name,
        "pool": "farm",
        "agent_version": "0.1.0",
        "shape": { "cpu_millis": 16000, "memory_bytes": 34359738368u64, "gpus": 0 },
        "capabilities": { "arch": "x86_64", "per-job": "true" },
        "phase": "serving",
    });
    let body = Ok(Bytes::from(said.to_string()));
    let sent = serve_hello(&server.agents, name, body, &|| ());
    sent.await.map(|axum::Json(welcome)| welcome)
}

fn host(name: &str) -> HostId {
    HostId::new(name).unwrap()
}

/// Asserts that a pool file without `max_machines` gives a pool whose hosts are counted by no
/// cap over the job store's rows: eight new hosts, four through each of two servers, are each
/// admitted at epoch 1 with a row, the store then holds eight rows, and a ninth is admitted
/// too; each row holds the shape the host's own hello reported, not the pool's. It catches an
/// absent cap read as zero (the first hello refused), as the six of the old farm pool (the
/// seventh refused `pool-full`), or counted over one server's own hosts only.
#[tokio::test]
async fn a_pool_without_max_machines_admits_a_seventh_and_an_eighth_host_over_the_rows() {
    let (first, second, (_, jobs), _clock) = two_servers("uncapped_rows");
    assert_eq!(first.agents.registry.pool_cap("farm"), None);
    for n in 1..=8 {
        let server = [&first, &second][n % 2];
        let name = format!("host-{n}");
        let welcome = hello(server, &name).await.unwrap();
        assert_eq!(welcome.epoch, 1, "{name}");
    }
    assert_eq!(jobs.nodes().unwrap().1.len(), 8);
    assert_eq!(hello(&first, "host-9").await.unwrap().epoch, 1);
    let row = jobs.read_node(&host("host-8")).unwrap().unwrap();
    let shape = row.record.shape.unwrap();
    assert_eq!(shape.resources().cpu_millis(), 16000);
}

/// Asserts that the retirement of a host id of a pool without `max_machines` is refused while
/// the host is live, then, once it is lost, deletes its row and the server's record of it, and
/// that a repeat answers `false`. It catches a retirement that needs a cap to count the host out
/// of, which would leave a lost host's row in the store for good.
#[tokio::test]
async fn a_lost_host_of_a_pool_without_max_machines_is_retired() {
    let (first, _second, (_, jobs), clock) = two_servers("uncapped_retire");
    hello(&first, "host-1").await.unwrap();
    let old = host("host-1");
    let live = first.agents.retire(&old).await;
    assert_eq!(
        live,
        Err(crate::agents::retire::RetireFault::Kept(
            js_jobs::Kept::Live
        ))
    );
    let grace = first.agents.registry.longest_grace();
    clock.advance(grace + Duration::from_secs(1));
    assert_eq!(first.agents.retire(&old).await, Ok(true));
    assert_eq!(jobs.read_node(&old).unwrap(), None, "the row");
    assert!(first.agents.registry.own_host(&old).is_none(), "the record");
    assert_eq!(first.agents.retire(&old).await, Ok(false), "a repeat");
}

/// Records the job `id`, which needs the whole host and may run ten minutes, queued.
fn queue_whole(jobs: &ServerJobs, id: &str) -> JobId {
    let id = JobId::parse(id).unwrap();
    let spec = JobSpec {
        needs: Needs::WholeHost,
        wall_limit_secs: 600,
        ..spec()
    };
    let new = NewJob {
        id: Some(id.clone()),
        spec,
        priority: 0,
        client: None,
    };
    jobs.insert_queued(new).unwrap();
    id
}

/// The jobs of `ids` that hold a whole host: placed, their allocation booking the whole host.
fn whole_held(jobs: &ServerJobs, ids: &[JobId]) -> Vec<JobId> {
    let held = |id: &&JobId| {
        let placed = jobs.get_job(id).unwrap().unwrap().state == JobState::Placed;
        let booked = jobs.get_allocation(id).unwrap();
        let whole = booked
            .is_some_and(|a| (a.step, a.booked) == (AllocationStep::Booked, Booked::WholeHost));
        placed && whole
    };
    ids.iter().filter(held).cloned().collect()
}

/// Asserts that a whole-node pool file without `max_machines` loads, and that over it a 13th,
/// 14th and 15th host is admitted at epoch 1 through the route, none refused `pool-full`, the
/// pool's cap reading as none. It catches the old refusal of the file at load, and a whole-node
/// pool given a machine count of its own (twelve, say) that would refuse the farm's thirteenth
/// host.
#[tokio::test]
async fn a_whole_node_pool_without_max_machines_admits_a_13th_14th_and_15th_host() {
    let (first, _tables) = one_server("uncapped_whole_hosts", &whole_pool(""));
    assert_eq!(first.agents.registry.pool_cap("farm"), None);
    for n in 1..=15 {
        let name = format!("host-{n}");
        let welcome = hello(&first, &name).await.unwrap();
        assert_eq!(welcome.epoch, 1, "{name}");
    }
    assert_eq!(first.agents.registry.hosts().len(), 15);
}

/// Asserts that over a whole-node pool file without `max_machines` and three hosts joined,
/// four whole-host jobs queued yield three placed, one on each host, and the fourth waits
/// queued; a fourth host joining then lets the next pass place it there. It catches a pool with
/// no machine count that lets more hosts be whole than joined, one that lets none be whole (an
/// absent count read as zero), and a bound read once at load rather than from the hosts joined
/// when the pass decides.
#[tokio::test]
async fn over_an_uncapped_whole_pool_at_most_the_joined_hosts_are_whole() {
    let (first, (_, jobs)) = one_server("uncapped_whole_cap", &whole_pool(""));
    for n in 1..=3 {
        hello(&first, &format!("host-{n}")).await.unwrap();
    }
    let ids: Vec<JobId> = (1..=4)
        .map(|n| queue_whole(&jobs, &format!("job-w{n}")))
        .collect();
    first.tick();
    let held = whole_held(&jobs, &ids);
    assert_eq!(held.len(), 3, "{held:?}");
    let hosts: std::collections::BTreeSet<String> = held
        .iter()
        .map(|id| jobs.get_allocation(id).unwrap().unwrap().host.to_string())
        .collect();
    assert_eq!(hosts.len(), 3, "{hosts:?}");
    let waiting: Vec<&JobId> = ids.iter().filter(|id| !held.contains(id)).collect();
    let [waiting] = waiting.as_slice() else {
        panic!("one job waits: {waiting:?}");
    };
    assert_eq!(
        jobs.get_job(waiting).unwrap().unwrap().state,
        JobState::Queued
    );
    hello(&first, "host-4").await.unwrap();
    first.tick();
    assert_eq!(whole_held(&jobs, &ids).len(), 4);
    let placed = jobs.get_allocation(waiting).unwrap().unwrap().host;
    assert_eq!(placed.as_str(), "host-4");
}

/// Asserts that `max_whole_node = 2` in a whole-node pool file without `max_machines` still caps
/// the whole hosts at two with four hosts joined: of three whole-host jobs, two are placed and
/// the third waits queued. It catches the file's key dropped when the machine count is absent,
/// so that the joined hosts alone bound the pool.
#[tokio::test]
async fn max_whole_node_still_caps_an_uncapped_whole_pool() {
    let pool = whole_pool("max_whole_node = 2");
    let (first, (_, jobs)) = one_server("uncapped_whole_two", &pool);
    for n in 1..=4 {
        hello(&first, &format!("host-{n}")).await.unwrap();
    }
    let ids: Vec<JobId> = (1..=3)
        .map(|n| queue_whole(&jobs, &format!("job-w{n}")))
        .collect();
    first.tick();
    assert_eq!(whole_held(&jobs, &ids).len(), 2);
    let queued = ids
        .iter()
        .filter(|id| jobs.get_job(id).unwrap().unwrap().state == JobState::Queued);
    assert_eq!(queued.count(), 1);
}
