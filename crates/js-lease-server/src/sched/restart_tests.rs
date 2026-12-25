//! The first passes of a server started again over the job tables of the one before it: what
//! it places of a job that has waited 700 s, with the bookings of the hosts' running jobs in the
//! store and the hosts not yet heard by the new server. Each server is the agent side assembled
//! from the flags as the server assembles it, over one store and one manual clock; the restart is
//! a second assembly over the same tables, with a new registry and a new placer. No listener is
//! bound and nothing sleeps.
//!
//! What a restart keeps and loses here: the job and allocation rows and each host's `node/` row
//! are in the store, so the new server's first pass takes every running job's booking from them
//! before it places anything; the load readings are in the old server's memory only, so each
//! host is charged by its bookings, each running job at least a core ([`js_sched`]'s unmeasured
//! floor), until it sends the new server a reading.

use std::sync::Arc;
use std::time::Duration;

use js_agent_wire::{Heartbeat, Hello, NodeLoad, Phase, Welcome};
use js_jobs::{Booked, JobId, JobSpec, JobState, Needs, NewJob, Retention};
use js_registry::Credential;
use js_state::ManualClock as StoreClock;
use js_testkit::dir::TestDir;
use js_types::{Clock, HostId, Resources};
use serde_json::json;

use super::engine_rig::{GIB, reading};
use super::wiring_tests::{JOIN, config_of, scratch};
use crate::agent_api::job_rig::{OneClock, spec, tables_on};
use crate::agent_api::rows::record_hello;
use crate::agents::{Agents, assemble_placed};
use crate::clock::SharedClock;
use crate::job_store::ServerJobs;

/// A host's cores, in millicores: 88 cores.
const CORES: u64 = 88_000;

/// A host's memory: 251 GiB.
const MEMORY: u64 = 251 * GIB;

/// How long the oldest job has waited when the new server starts.
const WAITED: Duration = Duration::from_secs(700);

/// The agent pool of up to `machines` hosts of [`CORES`] and [`MEMORY`], which sets
/// `memory_schedulable_percent = 90`.
fn pool(machines: usize) -> String {
    pool_at(machines, "memory_schedulable_percent = 90")
}

/// [`pool`] with `percent`, a `memory_schedulable_percent` line or nothing.
fn pool_at(machines: usize, percent: &str) -> String {
    format!(
        r#"
name = "burst"
class = "burst-host"
max_machines = {machines}
{percent}

[shape]
cpu_millis = {CORES}
memory_bytes = {MEMORY}

[capabilities]
arch = "x86_64"
"#
    )
}

/// The hello of `host`: its shape is the pool's, and it reports `load-admission`, so the server
/// packs it by measured load within the CPU slack once it reads it.
fn hello(host: &str) -> Hello {
    serde_json::from_value(json!({
        "host_id": host,
        "pool": "burst",
        "agent_version": "0.1.0",
        "agent_process": format!("proc-{host}"),
        "shape": { "cpu_millis": CORES, "memory_bytes": MEMORY, "gpus": 0 },
        "capabilities": { "arch": "x86_64", "load-admission": "true", "per-job": "true" },
        "labels": {},
        "phase": "serving",
    }))
    .unwrap()
}

/// One server's agent side over the job tables `jobs` and the clock `clock`, its pool of up to
/// `machines` hosts, and the directory of its files (dropped after the server).
struct Server {
    agents: Arc<Agents>,
    _dir: TestDir,
}

impl Server {
    /// The server named `name`, started now.
    fn start(name: &str, machines: usize, clock: &Arc<StoreClock>, jobs: &Arc<ServerJobs>) -> Self {
        Self::start_over(name, &pool(machines), clock, jobs)
    }

    /// The server named `name` over the agent pool `pool`, started now.
    fn start_over(name: &str, pool: &str, clock: &Arc<StoreClock>, jobs: &Arc<ServerJobs>) -> Self {
        let dir = scratch(name);
        let config = config_of(dir.path(), pool, &[]);
        let shared = SharedClock::new(OneClock(Arc::clone(clock)));
        let (agents, _) = assemble_placed(
            config.agents,
            config.usage,
            &shared,
            &config.state_file,
            None,
        )
        .unwrap();
        let agents = Arc::try_unwrap(agents).ok().unwrap();
        let agents = Arc::new(agents.with_jobs(Arc::clone(jobs)));
        Self { agents, _dir: dir }
    }

    /// `host` says hello, which writes its `node/` row as the route does: the welcome.
    fn hello(&self, host: &str) -> Welcome {
        let credential = Credential::of_token(JOIN);
        let hello = hello(host);
        let mut welcome = self.agents.registry.hello(&hello, &credential).unwrap();
        let id = HostId::new(host).unwrap();
        record_hello(&self.agents, &id, &hello, &mut welcome).unwrap();
        welcome
    }

    /// A heartbeat of `host` in the session of `welcome` carrying `load`, which the registry
    /// accepts and hands to the placer.
    fn beat(&self, host: &str, welcome: &Welcome, load: NodeLoad) {
        let beat = Heartbeat {
            seq: None,
            host_id: host.to_owned(),
            epoch: welcome.epoch,
            session: welcome.session.clone(),
            phase: Phase::Serving,
            held: Vec::new(),
            results: Vec::new(),
            taint: None,
            taint_cleared: None,
            tainted: None,
            exclusive_ready: None,
            exclusive_refused: None,
            load: Some(load),
            disk_gib: None,
            providers_down: None,
            jobs: Vec::new(),
            retired_jobs: Vec::new(),
            swap_bytes: None,
            zswap: None,
            log_grant_state: None,
        };
        let credential = Credential::of_token(JOIN);
        self.agents.registry.heartbeat(&beat, &credential).unwrap();
    }

    /// One tick's job half, in the server's order: the job pass, the registry's advance and the
    /// pass over the queued jobs.
    fn tick(&self) {
        self.agents.job_pass();
        self.agents.registry.advance();
        self.agents.place_jobs();
    }
}

/// Queues the job `id` asking for `cpu_millis` and a GiB.
fn queue(jobs: &ServerJobs, id: &str, cpu_millis: u64) -> JobId {
    queue_sized(jobs, id, cpu_millis, GIB)
}

/// Queues the job `id` asking for `cpu_millis` and `memory_bytes`.
fn queue_sized(jobs: &ServerJobs, id: &str, cpu_millis: u64, memory_bytes: u64) -> JobId {
    let spec = JobSpec {
        needs: Needs::Shape(Resources::new(cpu_millis, memory_bytes, 0, None).unwrap()),
        ..spec()
    };
    let new = NewJob {
        id: Some(JobId::parse(id).unwrap()),
        spec,
        priority: 0,
        client: None,
    };
    jobs.insert_queued(new).unwrap().record.id
}

/// The state of the job `id`.
fn state(jobs: &ServerJobs, id: &JobId) -> JobState {
    jobs.get_job(id).unwrap().unwrap().state
}

/// What the store holds when a server stops: the job tables on `clock`, the oldest job (one
/// core) queued [`WAITED`] ago, and the rows of `hosts` hosts that said hello to the server
/// before (named `host-000` on), each running jobs placed by it.
struct Stopped {
    clock: Arc<StoreClock>,
    jobs: Arc<ServerJobs>,
    oldest: JobId,
    hosts: usize,
}

impl Stopped {
    /// The store a server named `name` leaves.
    fn left(name: &str, hosts: usize, per_host: usize, cpu_millis: u64) -> Self {
        let clock = Arc::new(StoreClock::default());
        clock.advance(Duration::from_secs(5_000));
        let (_, jobs) = tables_on(Arc::clone(&clock), Retention::DEFAULT);
        let jobs = Arc::new(jobs);
        let oldest = queue(&jobs, "job-oldest", 1000);
        clock.advance(WAITED);
        let before = Server::start(name, hosts, &clock, &jobs);
        let booked = Booked::Shape {
            cpu_millis,
            memory_bytes: GIB,
            disk_bytes: 0,
            accelerators: 0,
            open_files: 0,
        };
        for h in 0..hosts {
            let host = format!("host-{h:03}");
            before.hello(&host);
            for j in 0..per_host {
                let id = queue(&jobs, &format!("run-{h:03}-{j:03}"), cpu_millis);
                jobs.place(&id, HostId::new(&host).unwrap(), booked)
                    .unwrap();
            }
        }
        Self {
            clock,
            jobs,
            oldest,
            hosts,
        }
    }

    /// The server named `name` started over these tables `gap` after the last one stopped.
    fn restart(&self, name: &str, gap: Duration) -> Server {
        self.clock.advance(gap);
        Server::start(name, self.hosts, &self.clock, &self.jobs)
    }
}

/// A server is started again one second after the one before it stopped, with 200 hosts each
/// running eight jobs of ten cores (80 of the 96.8 cores the default slack allows) and a one-core
/// job queued for 700 s; no host has said hello to it. Its first pass places the job: the hosts'
/// rows are live, and the store's bookings leave room. It catches a start that places nothing
/// before the hosts say hello again, and one that charges a host for more than the store books
/// it (the job would wait for the readings).
#[test]
fn the_first_pass_after_a_restart_places_the_oldest_job_where_the_store_shows_room() {
    let stopped = Stopped::left("restart_room", 200, 8, 10_000);
    let again = stopped.restart("restart_room_again", Duration::from_secs(1));
    assert_eq!(state(&stopped.jobs, &stopped.oldest), JobState::Queued);

    again.tick();

    assert_eq!(state(&stopped.jobs, &stopped.oldest), JobState::Placed);
}

/// The same with one host running 100 jobs of half a core (50 cores booked): until it sends the
/// new server a load reading, each of them is charged a core, 100 cores, past the 96.8 the slack
/// allows, so the first pass and the pass after its hello leave the job queued; once a reading
/// reaches the new server, each job is charged its booking and the next pass places it. It
/// catches a restart that lowers that floor (it would place on a host whose load nobody has
/// read, on the store's half cores), a hello that lifts it without a reading, and readings that
/// never reach the new placer (the job would wait for good).
#[test]
fn a_host_of_sub_core_jobs_is_closed_to_a_restarted_server_until_its_first_reading() {
    let stopped = Stopped::left("restart_floor", 1, 100, 500);
    let again = stopped.restart("restart_floor_again", Duration::from_secs(1));
    again.tick();
    assert_eq!(state(&stopped.jobs, &stopped.oldest), JobState::Queued);

    let welcome = again.hello("host-000");
    again.tick();
    assert_eq!(
        state(&stopped.jobs, &stopped.oldest),
        JobState::Queued,
        "a hello is no reading"
    );

    stopped.clock.advance(Duration::from_secs(5));
    again.beat("host-000", &welcome, reading(1, 40_000, 60 * GIB));
    again.tick();
    assert_eq!(state(&stopped.jobs, &stopped.oldest), JobState::Placed);
}

/// What 90 percent of [`MEMORY`] books, the share a pool that sets 90 books.
fn ninety() -> u64 {
    js_types::MemoryPercent::new(90).unwrap().of(MEMORY)
}

impl Server {
    /// The memory the next pass holds `host` to, the limit of both its flat booked-memory test
    /// and its memory-curve test (the room's memory capacity, read from the offer), and the
    /// memory the engine's scheduler books on it (`js_host_memory_capacity_bytes`); `None` for
    /// either the server does not have.
    fn memory_limits(&self, jobs: &ServerJobs, host: &str) -> (Option<u64>, Option<u64>) {
        let placer = self.agents.placer.as_ref().unwrap();
        let now = self.agents.clock.now();
        let offered = self.agents.offered(jobs, placer, now).unwrap();
        let host = HostId::new(host).unwrap();
        let room = offered.open.get(&host).and_then(|offer| offer.capacity);
        let engine = placer.telemetry().hosts.get(&host).cloned();
        (
            room.map(|capacity| capacity.memory_bytes),
            engine.map(|load| load.memory_capacity_bytes),
        )
    }
}

/// The job tables on a store clock 5000 s in, with no job.
fn empty_tables() -> (Arc<StoreClock>, Arc<ServerJobs>) {
    let clock = Arc::new(StoreClock::default());
    clock.advance(Duration::from_secs(5_000));
    let (_, jobs) = tables_on(Arc::clone(&clock), Retention::DEFAULT);
    (clock, Arc::new(jobs))
}

/// Asserts that a server started with its pool at `memory_schedulable_percent = 100` holds a
/// host that reports [`MEMORY`] to all of it: the room the pass holds a placement to (the limit
/// of the flat booked-memory test and of the memory-curve test) and the engine's scheduler both
/// book [`MEMORY`], and a job asking for all of it is placed. A host this server took the hello
/// of was booked so before the fix too: this guards that path while the restart tests below
/// change the room's source.
#[test]
fn a_start_at_100_percent_books_all_a_host_reports() {
    let (clock, jobs) = empty_tables();
    let server = Server::start_over(
        "share_fresh",
        &pool_at(1, "memory_schedulable_percent = 100"),
        &clock,
        &jobs,
    );
    server.hello("host-000");
    let limits = server.memory_limits(&jobs, "host-000");
    assert_eq!(limits, (Some(MEMORY), Some(MEMORY)));
    let all = queue_sized(&jobs, "job-all", 1000, MEMORY);
    server.tick();
    assert_eq!(state(&jobs, &all), JobState::Placed);
}

/// Asserts that a server started at `memory_schedulable_percent = 100` over the job tables a
/// server at 90 wrote books all of what a host reports, though the host's `node/` row was
/// written at its hello to the server at 90 and no hello has reached the new one: both the room
/// a pass holds a placement to and the engine's scheduler book [`MEMORY`], and a job asking for
/// all of it is placed. It catches the room read from the share the row was written at (90%,
/// which leaves the job queued while the scheduler books 100%).
#[test]
fn a_restart_at_100_percent_books_all_of_a_host_whose_row_a_server_at_90_wrote() {
    let (clock, jobs) = empty_tables();
    let before = Server::start_over("share_before", &pool(1), &clock, &jobs);
    before.hello("host-000");
    assert_eq!(
        before.memory_limits(&jobs, "host-000"),
        (Some(ninety()), Some(ninety()))
    );
    drop(before);
    clock.advance(Duration::from_secs(1));
    let full = pool_at(1, "memory_schedulable_percent = 100");
    let again = Server::start_over("share_again", &full, &clock, &jobs);
    let all = queue_sized(&jobs, "job-all", 1000, MEMORY);
    again.tick();
    assert_eq!(
        again.memory_limits(&jobs, "host-000"),
        (Some(MEMORY), Some(MEMORY))
    );
    assert_eq!(state(&jobs, &all), JobState::Placed);
}

/// Asserts the same of a host whose session the new server took from its row, as a server
/// started with `--boot resume` does at the host's first beat to it
/// ([`crate::agent_api::rows::refresh`]): the registry holds the host live with no hello, and
/// both limits are [`MEMORY`]. It catches the room of an adopted host read from its row's share.
#[tokio::test]
async fn a_host_adopted_from_a_row_written_at_90_is_booked_at_100() {
    let (clock, jobs) = empty_tables();
    let before = Server::start_over("share_adopt_before", &pool(1), &clock, &jobs);
    before.hello("host-000");
    drop(before);
    clock.advance(Duration::from_secs(1));
    let full = pool_at(1, "memory_schedulable_percent = 100");
    let again = Server::start_over("share_adopt_again", &full, &clock, &jobs);
    let host = HostId::new("host-000").unwrap();
    crate::agent_api::rows::refresh(&again.agents, &host)
        .await
        .unwrap();
    let held = again.agents.registry.hosts();
    assert_eq!(held.len(), 1);
    assert_eq!(held[0].state, js_registry::HostState::Live);
    assert_eq!(
        again.memory_limits(&jobs, "host-000"),
        (Some(MEMORY), Some(MEMORY))
    );
    let all = queue_sized(&jobs, "job-all", 1000, MEMORY);
    again.tick();
    assert_eq!(state(&jobs, &all), JobState::Placed);
}

/// The lines the start of a server named `name` over the agent pool `pool` logs that say the
/// share of each host's memory its placement engine books.
fn share_logged(name: &str, pool: &str) -> Vec<String> {
    let (clock, jobs) = empty_tables();
    let lines = crate::api::rig::Lines::default();
    crate::api::rig::process_sink();
    let subscriber = tracing_subscriber::fmt()
        .with_writer(lines.clone())
        .with_ansi(false)
        .finish();
    let guard = tracing::subscriber::set_default(subscriber);
    let server = Server::start_over(name, pool, &clock, &jobs);
    drop(guard);
    drop(server);
    let text = lines.take();
    let message = "the placement engine books this share of the memory each host reports";
    let logged = text.lines().filter(|line| line.contains(message));
    logged
        .map(|line| line[line.find(message).unwrap()..].to_owned())
        .collect()
}

/// Asserts that a server's start logs, once, the share of each host's memory its placement
/// engine books, as the pool sets it: 100 for a pool at `memory_schedulable_percent = 100`, 90
/// for a pool at 90, and 100 for a pool that sets none. It catches a start that does not say the
/// share, and one that says another share than the engine is given (90 where the pool sets 100,
/// or the other way round).
#[test]
fn a_start_logs_the_share_the_engine_books() {
    let message = "the placement engine books this share of the memory each host reports";
    let full = pool_at(1, "memory_schedulable_percent = 100");
    assert_eq!(
        share_logged("share_logged_full", &full),
        [format!("{message} memory_schedulable_percent=100")]
    );
    assert_eq!(
        share_logged("share_logged_ninety", &pool(1)),
        [format!("{message} memory_schedulable_percent=90")]
    );
    assert_eq!(
        share_logged("share_logged_default", &pool_at(1, "")),
        [format!("{message} memory_schedulable_percent=100")]
    );
}
