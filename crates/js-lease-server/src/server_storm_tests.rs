//! The server as the farm runs it, over Postgres: a multi-thread runtime as the program builds,
//! ten per-job hosts, a queue of two thousand jobs, and the farm's flags (`--tick 1s`,
//! `--placement-curves shadow`, `--boot resume` and the cold bookings). Every store call the
//! server makes runs on the runtime's pool for blocking calls; what the test counts is what the
//! store counts of its own work ([`crate::store::ServerStore::tally`]): the statements it sent
//! and the threads it started for its calls, for the hellos, for the heartbeats and for each
//! tick, and what the server serves of it on `/metrics` at the end, with the queue statuses its
//! passes wrote. It also prints the process's voluntary context switches (`getrusage`) beside
//! them, the figure the farm's control host showed; that figure is read, not asserted, since
//! it depends on the scheduler.
//!
//! Nothing here waits on time: the ticks are stepped (the store's clock moved a second before
//! each, as the farm's moves), each heartbeat is answered at once (the hosts do not hold their
//! beats), and the counts are taken between steps.

use std::net::SocketAddr;
use std::path::Path;
use std::sync::Arc;

use js_jobs::JobId;
use js_testkit::dir::TestDir;
use js_types::ManualClock;
use nix::sys::resource::{UsageWho, getrusage};
use serde_json::{Value, json};

use super::listen_tests::{database, other_server, post, queued};
use super::{Running, start};
use crate::clock::SharedClock;
use crate::config::{Cli, Config};
use crate::store::StoreTally;
use crate::ticker::{TickHandle, channel_ticker};

/// The hosts, as many as the farm's.
const HOSTS: usize = 10;

/// The queued jobs when the server starts: a deep queue, as the farm's was.
const QUEUED: usize = 2_000;

/// The ticks stepped.
const TICKS: usize = 5;

/// The ticks after which the queue's statuses stand: the first passes write each queued job's
/// status, first with no host open and again once the hosts are, and later ones write none.
const SETTLING: usize = 2;

/// The heartbeats each host sends.
const BEATS: u64 = 3;

/// The hosts' pool: ten hosts of 8 cores and 16 GiB, all of it bookable
/// (`memory_schedulable_percent = 100`, so the cold booking of 16 GiB fits a host), each with room
/// for a few of the queued jobs, so the queue stays deep.
const POOL: &str = "name = \"farm\"\nclass = \"build-host\"\nmax_machines = 10\nmemory_schedulable_percent = 100\n[shape]\ncpu_millis = 8000\nmemory_bytes = 17179869184\n[capabilities]\narch = \"x86_64\"\nisa = \"x86-64-v3\"\n";

/// A server over the database of `url` with the farm's flags, its agent routes on a port of
/// their own and its ticks stepped by the handle returned; its job store reads `store_clock`.
async fn farm_server(
    url: &str,
    store_clock: Arc<js_state::ManualClock>,
) -> (Running, TickHandle, TestDir) {
    let dir = TestDir::under(
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../../target/server_storm"),
        "farm",
    );
    let write = |file: &str, text: &str, mode: u32| {
        use std::os::unix::fs::PermissionsExt;
        let path = dir.path().join(file);
        std::fs::write(&path, text).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(mode)).unwrap();
        path.display().to_string()
    };
    let args = [
        ("--listen", "127.0.0.1:0".to_owned()),
        ("--boot", "resume".to_owned()),
        ("--tick", "1s".to_owned()),
        ("--placement-curves", "shadow".to_owned()),
        ("--cold-cpu-millis", "4000".to_owned()),
        ("--cold-memory-bytes", "17179869184".to_owned()),
        ("--cold-cpu-millis-on", "macos=1500".to_owned()),
        ("--cold-memory-bytes-on", "macos=6442450944".to_owned()),
        ("--job-listen", "127.0.0.1:0".to_owned()),
        ("--metrics-listen", "127.0.0.1:0".to_owned()),
        (
            "--state-file",
            dir.path().join("state").display().to_string(),
        ),
        (
            "--token-file",
            write("token", "test-token-0123456789-abcdefghijkl", 0o600),
        ),
        ("--agent-pool-config", write("agent-pool.toml", POOL, 0o644)),
        ("--store", write("store", &format!("{url}\n"), 0o600)),
    ];
    let args = std::iter::once("js-lease-server".to_owned()).chain(
        args.into_iter()
            .flat_map(|(flag, value)| [flag.to_owned(), value]),
    );
    let mut config = Config::from_cli(Cli::try_parse_from(args).unwrap())
        .unwrap()
        .with_job_sources(store_clock, Arc::new(js_jobs::RandomIds));
    config.agent_listen = Some("127.0.0.1:0".parse().unwrap());
    let (ticks, ticker) = channel_ticker();
    let clock = SharedClock::new(ManualClock::default());
    let running = start(config, clock, ticker).await.unwrap();
    (running, ticks, dir)
}

/// The hello of the host `n` of the pool, at the agent routes `agents`, as a per-job host; its
/// welcome.
async fn hello(agents: &axum::Router, n: usize) -> Value {
    let host_id = format!("farm-{n}");
    let hello = json!({
        "host_id": host_id,
        "pool": "farm",
        "agent_version": "0.1.0",
        "shape": { "cpu_millis": 8000, "memory_bytes": 17179869184u64, "gpus": 0 },
        "capabilities": { "per-job": "true", "arch": "x86_64", "isa": "x86-64-v3" },
        "phase": "serving",
    });
    let (status, welcome) = post(agents, "/v1/agent/hello", &hello).await;
    assert_eq!(status, 200, "{welcome}");
    welcome
}

/// The host `n`, welcomed `welcome`, sends [`BEATS`] heartbeats to `agents`, each as soon as the
/// last was answered, listing nothing.
async fn beats(agents: axum::Router, n: usize, welcome: Value) {
    let host_id = format!("farm-{n}");
    for seq in 1..=BEATS {
        let beat = json!({
            "host_id": host_id,
            "epoch": welcome["epoch"],
            "session": welcome["session"],
            "phase": "serving",
            "seq": seq,
        });
        let (status, reply): (u16, Value) = post(&agents, "/v1/agent/heartbeat", &beat).await;
        assert_eq!(status, 200, "{reply}");
    }
}

/// What the server's store has counted so far.
fn tally(running: &Running) -> StoreTally {
    let store = running.shared.server_store().unwrap();
    store.tally().unwrap()
}

/// The voluntary context switches of the whole process so far, ended threads included.
fn switches() -> i64 {
    getrusage(UsageWho::RUSAGE_SELF)
        .unwrap()
        .voluntary_context_switches()
}

/// The value of the counter `name` in the `/metrics` text `text`.
fn served(text: &str, name: &str) -> u64 {
    let prefix = format!("{name} ");
    let value = text.lines().find_map(|line| line.strip_prefix(&prefix));
    value
        .and_then(|value| value.parse().ok())
        .unwrap_or_else(|| panic!("{name} is not served:\n{text}"))
}

/// The `/metrics` text the server at `addr` serves.
async fn scrape(addr: SocketAddr) -> String {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let mut stream = tokio::net::TcpStream::connect(addr).await.unwrap();
    let ask = "GET /metrics HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n";
    stream.write_all(ask.as_bytes()).await.unwrap();
    let mut raw = String::new();
    stream.read_to_string(&mut raw).await.unwrap();
    let (head, body) = raw.split_once("\r\n\r\n").unwrap();
    assert!(head.starts_with("HTTP/1.1 200"), "{head}");
    body.to_owned()
}

/// What a window of the run cost: the store's counts and the process's switches over it.
struct Cost {
    statements: u64,
    threads: u64,
    switches: i64,
}

/// Runs `window` and returns what it cost.
async fn cost(running: &Running, window: impl std::future::Future<Output = ()>) -> Cost {
    let (before, switched) = (tally(running), switches());
    window.await;
    let after = tally(running);
    Cost {
        statements: after.statements - before.statements,
        threads: after.threads - before.threads,
        switches: switches() - switched,
    }
}

/// Catches a server whose store starts a thread for each call it makes: under the farm's load
/// that is thousands of threads started and ended a second, and every thread of the process
/// is woken by them (the start and end of a thread take the process's memory map lock, which
/// the page faults of every other thread wait on). With ten hosts saying hello and beating and
/// the ticks of a two-thousand-job queue stepped, the store sends statements and starts no
/// thread for any of them, and `/metrics` says so: each call runs on the thread of the pool for
/// blocking calls that makes it. Catches as well a tick whose statements grow with the queue:
/// once the queue's statuses stand, a tick sends fewer statements than there are queued jobs.
/// And catches a request not counted under its route, or counted twice: `/metrics` counts each
/// hello and each heartbeat once by route, each billed some of the statements its window sent
/// and never more (the rest are the placement passes their pokes ran). And catches a hello's or
/// a heartbeat's row write not held under its name: `js_store_head_hold_seconds` counts at least
/// one hold of `hello-row` for each hello and of `heartbeat-row` for each heartbeat.
#[test]
fn a_farm_shaped_server_starts_no_thread_for_a_store_call() {
    let (_database, url) = database();
    let store_clock = Arc::new(js_state::ManualClock::default());
    let other = other_server(&url, Arc::clone(&store_clock));
    // The queue, written before the server starts, as the farm's was when its server started
    // over it (`--boot resume`).
    for n in 0..QUEUED {
        let id = JobId::parse(&format!("job-{n}")).unwrap();
        other.insert_queued(queued(&id, 1500)).unwrap();
    }
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap();
    runtime.block_on(async {
        let (running, ticks, _dir) = farm_server(&url, Arc::clone(&store_clock)).await;
        let agents = crate::api::agent_router(&running.shared);
        let mut welcomes = Vec::new();
        let hellos = cost(&running, async {
            for n in 1..=HOSTS {
                welcomes.push(hello(&agents, n).await);
            }
        })
        .await;
        let beaten = cost(&running, async {
            let mut hosts = tokio::task::JoinSet::new();
            for (n, welcome) in (1..=HOSTS).zip(welcomes) {
                let _ = hosts.spawn(beats(agents.clone(), n, welcome));
            }
            hosts.join_all().await;
        })
        .await;
        let mut stepped = Vec::new();
        for _ in 0..TICKS {
            store_clock.advance(std::time::Duration::from_secs(1));
            stepped.push(cost(&running, ticks.step()).await);
        }
        let text = scrape(running.metrics_addr().unwrap()).await;
        let beats_sent = u64::try_from(HOSTS).unwrap() * BEATS;
        let each = |cost: &Cost| {
            format!(
                "{} statements, {} threads, {} voluntary switches",
                cost.statements, cost.threads, cost.switches
            )
        };
        eprintln!("{HOSTS} hosts, {QUEUED} queued");
        eprintln!("{HOSTS} hellos: {}", each(&hellos));
        eprintln!("{beats_sent} heartbeats: {}", each(&beaten));
        for (n, tick) in stepped.iter().enumerate() {
            eprintln!("tick {}: {}", n + 1, each(tick));
        }
        let (statements, threads, writes) = (
            served(&text, "js_store_statements_total"),
            served(&text, "js_store_call_threads_total"),
            served(&text, "js_queue_status_writes_total"),
        );
        eprintln!(
            "served: js_store_statements_total {statements}, js_store_call_threads_total \
             {threads}, js_queue_status_writes_total {writes}"
        );
        let route =
            |family: &str, route: &str| served(&text, &format!("{family}{{route=\"{route}\"}}"));
        let (hello_route, beat_route) = ("/v1/agent/hello", "/v1/agent/heartbeat");
        let billed = |route_name: &str| {
            (
                route("js_requests_total", route_name),
                route("js_request_statements_total", route_name),
                route("js_request_blocking_tasks_total", route_name),
            )
        };
        let (hellos_counted, hello_statements, hello_tasks) = billed(hello_route);
        let (beats_counted, beat_statements, beat_tasks) = billed(beat_route);
        eprintln!(
            "by route: {hellos_counted} hellos, {hello_statements} statements, {hello_tasks} \
             blocking tasks; {beats_counted} heartbeats, {beat_statements} statements, \
             {beat_tasks} blocking tasks"
        );
        // Each request is counted once under its route. What a window cost the store holds the
        // requests' own statements and the passes their pokes ran, so a route is billed some of
        // its window's statements and never more.
        assert_eq!(hellos_counted, u64::try_from(HOSTS).unwrap());
        assert_eq!(beats_counted, beats_sent);
        // Each hello and each heartbeat writes its host's row, a transaction that takes the
        // commit head, under the name the server gives it (a deadlock's run again counts again).
        let held = |txn: &str| {
            served(
                &text,
                &format!("js_store_head_hold_seconds_count{{txn=\"{txn}\"}}"),
            )
        };
        assert!(held("hello-row") >= u64::try_from(HOSTS).unwrap(), "{text}");
        assert!(held("heartbeat-row") >= beats_sent, "{text}");
        assert!(hello_statements > 0 && hello_statements <= hellos.statements);
        assert!(beat_statements > 0 && beat_statements <= beaten.statements);
        assert!(hello_tasks > 0 && beat_tasks > 0);
        assert!(hellos.statements > 0 && beaten.statements > 0);
        let windows = [&hellos, &beaten].into_iter().chain(&stepped);
        assert_eq!(windows.map(|cost| cost.threads).sum::<u64>(), 0);
        assert_eq!(threads, 0);
        let queued = u64::try_from(QUEUED).unwrap();
        for (n, tick) in stepped.iter().enumerate().skip(SETTLING) {
            assert!(tick.statements < queued, "tick {}: {}", n + 1, each(tick));
        }
        running.shutdown().await.unwrap();
    });
}
