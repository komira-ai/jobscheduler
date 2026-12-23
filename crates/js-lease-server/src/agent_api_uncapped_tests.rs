//! A pool file that leaves `max_machines` out, over servers that hold the job tables: the pool
//! is bounded by what its hosts report, so no count of rows over every server's hellos refuses a
//! new host, and the operator's retirement of a lost host id works as in a capped pool. Two
//! servers share one store and one manual clock; hellos go through the route; nothing sleeps.

use std::sync::Arc;
use std::time::Duration;

use js_agent_wire::Welcome;
use js_jobs::Retention;
use js_registry::{Registry, SequentialSessions};
use js_state::ManualClock as StoreClock;
use js_testkit::dir::TestDir;
use js_types::HostId;
use serde_json::json;

use super::job_rig::{OneClock, START_MS, tables_on};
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

/// A server named `name` over `tables` on `clock`.
fn server(name: &str, (store, jobs): &Tables, clock: &Arc<StoreClock>) -> Server {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../target/agent_uncapped");
    let dir = TestDir::under(root, name);
    let shared = SharedClock::new(OneClock(Arc::clone(clock)));
    let pool = parse(POOL).unwrap();
    let placer = Arc::new(js_sched_placer::place::SchedPlacer::default());
    let registry = Registry::with_sessions(pool, shared.clone(), SequentialSessions::new(), placer);
    let agents =
        Agents::over(registry, &shared, dir.path()).with_jobs_over(Arc::clone(jobs), store);
    Server {
        agents: Arc::new(agents),
        _dir: dir,
    }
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
        "capabilities": { "arch": "x86_64" },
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
