//! A host's own calls (`GET /v1/hosts/{id}`, `:cordon`, `:uncordon`) on a server whose store is
//! as busy as a farm's: every connection of the store's pool in use by other work and the
//! runtime's pool for blocking calls taken. The agent's update hook makes these calls with a
//! limit of its own (ten seconds); they must be answered whatever the server's other work
//! holds.
//!
//! The test needs a Postgres server (`KBF_TEST_POSTGRES_URL` names it) and fails without one.
//! Nothing waits on time: the store's work is held by a lock a monitoring connection keeps,
//! seen held through `pg_stat_activity`, and the runtime's one blocking thread by a channel the
//! test closes once the calls are answered. The bounds below only end a failing run.

use std::collections::BTreeMap;
use std::path::Path as FilePath;
use std::sync::mpsc;
use std::thread;
use std::time::Duration;

use js_jobs::JobStore;
use js_registry::{PoolConfig, Registry, SequentialSessions};
use js_state::postgres::{PostgresConfig, PostgresStore, Timeouts, test_database};
use js_state::{Cond, Store, Txn};
use js_testkit::dir::TestDir;
use js_types::{ManualClock, ProviderId, ResourceClass, Resources, Shape, Timestamp};
use postgres::{Client, NoTls};
use serde_json::{Value, json};
use tower::ServiceExt;

use super::*;
use crate::agent_api::job_rig::OneClock;
use crate::clock::SharedClock;
use crate::job_store::ServerIds;

/// The application name the busy server's store connects under.
const BUSY: &str = "own-host-busy";

/// The key the other work of the busy server writes, which the monitoring connection locks.
const HELD: &str = "busy/held";

/// When the clocks start, in milliseconds.
const START_MS: u64 = 5_000_000;

/// How long a call waits for a connection of the busy server's pool: past it the call fails,
/// so a call that waits for one fails here instead of hanging.
const CHECKOUT: Duration = Duration::from_secs(1);

/// The longest the runtime's blocking thread stays taken when the test does not let it go
/// first: the bound of a failing run, which a passing one never reaches.
const TAKEN: Duration = Duration::from_secs(5);

/// The body of a hello of `host` in the pool `burst`.
fn hello_body(host: &str) -> Bytes {
    let hello = json!({
        "host_id": host,
        "pool": "burst",
        "agent_version": "0.1.0",
        "instance": { "provider": "lambdalabs", "instance_id": "i-1" },
        "shape": {
            "cpu_millis": 8000,
            "memory_bytes": 17179869184u64,
            "gpus": 1,
            "gpu_class": "nvidia-a100",
        },
        "capabilities": { "arch": "x86_64" },
        "phase": "serving",
    });
    Bytes::from(hello.to_string())
}

/// A server's agent side over the pool `burst`, its bindings and job tables in `store`, on
/// the clock `clock` the store reads too.
fn server(
    name: &str,
    store: Arc<dyn Store>,
    clock: &Arc<js_state::ManualClock>,
) -> (Arc<Agents>, TestDir) {
    let resources = Resources::new(8000, 17179869184, 1, Some("nvidia-a100".to_string())).unwrap();
    let shape = Shape::new(
        resources,
        BTreeMap::from([("arch".to_string(), "x86_64".to_string())]),
    );
    let pool = PoolConfig::new(
        ProviderId::new("burst").unwrap(),
        ResourceClass::gpu_host(),
        shape,
        4,
    );
    let registry_clock = ManualClock::new(Timestamp::from_millis(START_MS));
    let registry = Registry::with_sessions(
        pool,
        registry_clock,
        SequentialSessions::new(),
        Arc::new(js_sched_placer::place::SchedPlacer::default()),
    );
    let shared = SharedClock::new(OneClock(Arc::clone(clock)));
    let root = FilePath::new(env!("CARGO_MANIFEST_DIR")).join("../../target/own_host_busy");
    let dir = TestDir::under(root, name);
    let jobs = JobStore::new(Arc::new(Arc::clone(&store)), ServerIds::random()).unwrap();
    let agents = Agents::over(registry, &shared, dir.path())
        .kept_in(store)
        .with_jobs(Arc::new(jobs));
    (Arc::new(agents), dir)
}

/// `timeouts` with the checkout wait [`CHECKOUT`].
fn checkout(mut timeouts: Timeouts) -> Timeouts {
    timeouts.checkout = CHECKOUT;
    timeouts
}

/// A Postgres store on `config`, judging time by `clock`.
fn store_on(config: &PostgresConfig, clock: &Arc<js_state::ManualClock>) -> Arc<dyn Store> {
    let clock: Arc<dyn js_state::Clock> = clock.clone();
    Arc::new(PostgresStore::open(config).unwrap().with_clock(clock))
}

/// A request of `host`'s own route `path`, with the certificate of `host`.
fn own(method: &str, path: &str, host: &str) -> axum::http::Request<axum::body::Body> {
    let mut request = axum::http::Request::builder()
        .method(method)
        .uri(path)
        .body(axum::body::Body::empty())
        .unwrap();
    let certified = crate::host_cert::CertHost(HostId::new(host).unwrap());
    request.extensions_mut().insert(certified);
    request
}

/// The status and the JSON body of `request`, answered by `app`.
async fn answer(app: &Router, request: axum::http::Request<axum::body::Body>) -> (u16, Value) {
    let answered = app.clone().oneshot(request).await.unwrap();
    let status = answered.status().as_u16();
    let bytes = axum::body::to_bytes(answered.into_body(), 1 << 16)
        .await
        .unwrap();
    (
        status,
        serde_json::from_slice(&bytes).unwrap_or(Value::Null),
    )
}

/// How many connections named [`BUSY`] wait on a lock.
fn waiting(monitor: &mut Client) -> i64 {
    monitor
        .query_one(
            "SELECT count(*) FROM pg_stat_activity \
             WHERE application_name = $1 AND wait_event_type = 'Lock'",
            &[&BUSY],
        )
        .unwrap()
        .get(0)
}

/// Asserts that a host's read of itself, its cordon and its uncordon are each answered (200,
/// the cordon placed and then lifted) by a server whose store's every connection is in use by
/// other work, as a placement pass and the heartbeats held them on the farm, and whose
/// runtime's pool for blocking calls is taken, as the calls waiting for a connection took it
/// there. The host said hello to another server over the same store, so the server reads it
/// from the store's rows first, as it does for a host after a restart or an update.
///
/// It catches a server that runs these calls' store work on the shared pool for blocking calls
/// or takes their connections from the store's shared pool: such a server answers each of
/// them, after the wait for a connection, 503 `cordon-unsaved`, and the update hook, whose
/// limit is shorter than a busy farm's wait, fails its drain or its resume.
#[test]
fn a_hosts_read_cordon_and_uncordon_are_answered_while_other_work_holds_the_store() {
    let database = test_database();
    let clock = Arc::new(js_state::ManualClock::default());
    clock.advance(Duration::from_millis(START_MS));
    let config = PostgresConfig::parse(&database.url()).unwrap();
    let (other, _other_dir) = server("other", store_on(&config, &clock), &clock);

    let busy_config = config
        .clone()
        .with_application_name(BUSY)
        .with_max_connections(1)
        .with_timeouts(checkout(Timeouts::default()));
    let busy_store = store_on(&busy_config, &clock);
    let (busy, _busy_dir) = server("busy", Arc::clone(&busy_store), &clock);
    let app = super::router(Arc::clone(&busy));

    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .max_blocking_threads(1)
        .enable_all()
        .build()
        .unwrap();
    runtime.block_on(async {
        let said = serve_hello(&other, "host-a", Ok(hello_body("host-a")), &|| ());
        let _welcome = said.await.unwrap();
    });
    let put = Txn::new().put(HELD.to_owned(), "0".to_owned(), Cond::Any);
    busy_store.txn(put).unwrap().unwrap();

    // Other work holds the busy server's one connection: a write of the key the monitoring
    // connection has locked, waiting for the lock with its connection in hand.
    let mut monitor = Client::connect(&database.url(), NoTls).unwrap();
    let mut holder = Client::connect(&database.url(), NoTls).unwrap();
    let mut lock = holder.transaction().unwrap();
    let schema = PostgresConfig::DEFAULT_SCHEMA;
    let row = format!("SELECT 1 FROM {schema}.kv WHERE key = $1 FOR UPDATE");
    assert_eq!(lock.query(row.as_str(), &[&HELD]).unwrap().len(), 1);
    let writer = {
        let store = Arc::clone(&busy_store);
        thread::spawn(move || {
            let put = Txn::new().put(HELD.to_owned(), "1".to_owned(), Cond::Any);
            store.txn(put).map(drop)
        })
    };
    let mut polls = 0_u32;
    while waiting(&mut monitor) == 0 {
        polls += 1;
        assert!(polls < 1_000_000, "the other work never waited on the lock");
        thread::yield_now();
    }

    // The runtime's one thread for blocking calls is taken.
    let (release, released) = mpsc::channel::<()>();
    let (started, began) = mpsc::channel::<()>();
    let taken = runtime.spawn_blocking(move || {
        started.send(()).unwrap();
        let _ = released.recv_timeout(TAKEN);
    });
    began.recv().unwrap();

    let answers = runtime.block_on(async {
        let read = answer(&app, own("GET", "/v1/hosts/host-a", "host-a")).await;
        let cordon = own("POST", "/v1/hosts/host-a:cordon", "host-a");
        let cordoned = answer(&app, cordon).await;
        let uncordon = own("POST", "/v1/hosts/host-a:uncordon", "host-a");
        let uncordoned = answer(&app, uncordon).await;
        [read, cordoned, uncordoned]
    });

    drop(release);
    runtime.block_on(taken).unwrap();
    lock.rollback().unwrap();
    writer.join().unwrap().unwrap();

    let statuses: Vec<(u16, Value)> = answers
        .iter()
        .map(|(status, body)| (*status, body["error"].clone()))
        .collect();
    assert_eq!(
        statuses,
        [(200, Value::Null), (200, Value::Null), (200, Value::Null)]
    );
    let [read, cordoned, uncordoned] = answers;
    assert_eq!(read.1["id"], "host-a");
    assert_eq!(read.1["cordon"], Value::Null, "not cordoned before");
    assert_eq!(cordoned.1["already_cordoned"], false);
    assert!(
        cordoned.1["cordon"]["expires_at_ms"].is_u64(),
        "{cordoned:?}"
    );
    assert_eq!(uncordoned.1["lifted"], true);
    assert_eq!(uncordoned.1["cordon"], Value::Null, "lifted");
}
