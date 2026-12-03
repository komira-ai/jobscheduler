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
use js_types::{HostId, Resources};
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

/// The agent pool of up to `machines` hosts of [`CORES`] and [`MEMORY`].
fn pool(machines: usize) -> String {
    format!(
        r#"
name = "burst"
class = "burst-host"
max_machines = {machines}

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
        let dir = scratch(name);
        let config = config_of(dir.path(), &pool(machines), &[]);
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
    let spec = JobSpec {
        needs: Needs::Shape(Resources::new(cpu_millis, GIB, 0, None).unwrap()),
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
