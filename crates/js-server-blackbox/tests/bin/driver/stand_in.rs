//! The stand-in agents: one thread for each host its test plays ([`Shape`]), speaking the agent
//! wire to the server as a host of those cores and memory that runs no job. Told to start a job,
//! it holds it for as long as the job's run lasts ([`Measured::wall_ms`]), listing in each beat
//! the memory the run holds at its age, and then reports the run ended with the CPU and memory it
//! measured, until the server acknowledges the result. What a job measures comes from the test's
//! [`Workload`]: the replay profile, or a part of the farm's recorded runs. Each start is handed
//! to the workload's judge as it arrives (the [`Ledger`] of the profile, the [`Placements`] of the
//! recorded part); a breach is kept on the [`Board`] for the scenario to report.
//!
//! A stand-in says hello again whenever the server refuses its session (as after the server's
//! restart), and keeps beating through a server that does not answer.

use std::collections::{BTreeMap, BTreeSet};
use std::net::SocketAddr;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use js_client::Client;
use js_server_blackbox::held::Placements;
use js_server_blackbox::measured::{Measured, Outcome};
use js_server_blackbox::profile::{
    Class, HOST_CPU_MILLIS, HOST_MEMORY_BYTES, HOSTS, JobName, Phase, Script, cpu_capacity_millis,
};
use js_server_blackbox::recorded::{Host, Plan};
use js_server_blackbox::scrape::booked_peaks_within;
use js_server_blackbox::{Booked, Ledger};
use serde_json::{Value, json};

use crate::host::http_get;
use crate::server::POOL;

/// The most bytes of job listings one heartbeat carries. The server refuses a beat over 64 KiB
/// (`js_agent_wire::limits::HEARTBEAT_BODY_BUDGET`): every job a host holds is listed (a running
/// one in about 85 bytes), and as many ended ones with their results as fit the rest, the others
/// listed running until a later beat.
const BEAT_BYTES: usize = 48_000;

/// How long a stand-in waits between beats when the server gave it no interval (before its
/// first welcome), and between hellos the server refused.
const BEAT_FALLBACK: Duration = Duration::from_secs(1);

/// A host a stand-in plays: its name and what its hello reports.
#[derive(Debug, Clone)]
pub struct Shape {
    /// Its name, the hello's `host_id`.
    pub name: String,
    /// Its cores, in thousandths.
    pub cpu_millis: u64,
    /// Its memory, in bytes.
    pub memory_bytes: u64,
    /// Its swap, in bytes.
    pub swap_bytes: u64,
    /// The memory cap it reports on its jobs.
    pub memory_cap_bytes: u64,
}

impl Shape {
    /// The three hosts of the replay profile: a farm build node's cores and memory each, with as
    /// much swap behind the jobs as memory, as the farm's Linux nodes report it (a host judged by
    /// its jobs' memory charges that reported none would be refused every job,
    /// `memory-no-swap`).
    pub fn profile() -> Vec<Shape> {
        HOSTS
            .iter()
            .map(|name| Shape {
                name: (*name).to_owned(),
                cpu_millis: HOST_CPU_MILLIS,
                memory_bytes: HOST_MEMORY_BYTES,
                swap_bytes: HOST_MEMORY_BYTES,
                memory_cap_bytes: HOST_MEMORY_BYTES,
            })
            .collect()
    }

    /// The recorded host `host`: its cores, memory and swap as the file records them, and its
    /// memory as its cap when the file records none.
    pub fn of(host: &Host) -> Shape {
        Shape {
            name: host.name.clone(),
            cpu_millis: host.cpu_millis,
            memory_bytes: host.memory_bytes,
            swap_bytes: host.swap_bytes,
            memory_cap_bytes: host.memory_cap_bytes.unwrap_or(host.memory_bytes),
        }
    }
}

/// What the stand-ins play.
pub enum Workload {
    /// The jobs of the replay profile, each named by its id; every start of a burst's job judged
    /// by the [`Ledger`].
    Profile,
    /// The jobs of the plan of a part of the recorded runs; every start and end of a played job
    /// kept in the [`Placements`], on the part's clock.
    Recorded(Arc<Plan>),
}

impl Workload {
    /// What the job `id` measures, if it is one of the workload's.
    fn measured(&self, id: &str) -> Option<Measured> {
        match self {
            Workload::Profile => JobName::parse(id).map(|name| Measured::of_script(&name.script())),
            Workload::Recorded(plan) => plan.measured(id),
        }
    }
}

/// What the stand-ins and the scenario share.
pub struct Board {
    state: Mutex<State>,
    stop: AtomicBool,
    epoch: Instant,
    metrics: SocketAddr,
    workload: Workload,
    /// The driver's clock when the recorded part opened, in milliseconds; `u64::MAX` before.
    opened_ms: AtomicU64,
}

/// What the stand-ins saw.
#[derive(Default)]
pub struct State {
    /// The jobs running on each host, every burst job judged as it was started.
    pub ledger: Ledger,
    /// Every start and end of the recorded part's played jobs.
    pub placements: Placements,
    /// Every breach of a bound, in order.
    pub breaches: Vec<String>,
    /// The booking of each job the server started, at its first start.
    pub booked: BTreeMap<String, Booked>,
    /// The jobs whose end the server acknowledged.
    pub ended: BTreeSet<String>,
    /// How many hellos of each host the server welcomed.
    pub welcomed: BTreeMap<String, u32>,
}

impl Board {
    /// A board for stand-ins playing `workload`, whose server writes its metrics on `metrics`.
    pub fn new(metrics: SocketAddr, workload: Workload) -> Board {
        Board {
            state: Mutex::new(State::default()),
            stop: AtomicBool::new(false),
            epoch: Instant::now(),
            metrics,
            workload,
            opened_ms: AtomicU64::new(u64::MAX),
        }
    }

    /// What the stand-ins saw so far.
    pub fn state(&self) -> MutexGuard<'_, State> {
        self.state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// Asks every stand-in to stop.
    pub fn stop(&self) {
        self.stop.store(true, Ordering::SeqCst);
    }

    fn stopping(&self) -> bool {
        self.stop.load(Ordering::SeqCst)
    }

    /// The driver's clock, in milliseconds since the board was made: when a job was started,
    /// for the ledger's projection of what its host is expected to use.
    pub fn now_ms(&self) -> u64 {
        u64::try_from(self.epoch.elapsed().as_millis()).unwrap_or(u64::MAX)
    }

    /// Opens the recorded part now: its clock counts from here. Returns the driver's clock.
    pub fn open(&self) -> u64 {
        let now = self.now_ms();
        self.opened_ms.store(now, Ordering::SeqCst);
        now
    }

    /// The part's clock: milliseconds since it opened, 0 before.
    pub fn part_ms(&self) -> u64 {
        self.now_ms()
            .saturating_sub(self.opened_ms.load(Ordering::SeqCst))
    }

    /// The plan the stand-ins play, when they play a recorded part.
    pub fn plan(&self) -> Option<Arc<Plan>> {
        match &self.workload {
            Workload::Profile => None,
            Workload::Recorded(plan) => Some(Arc::clone(plan)),
        }
    }

    /// The first breach, if any.
    pub fn breach(&self) -> Result<(), String> {
        match self.state().breaches.first() {
            Some(first) => Err(first.clone()),
            None => Ok(()),
        }
    }

    /// The job `id` ended on `host`, as its stand-in reported it.
    fn ended(&self, host: &str, id: &str) {
        let at = self.part_ms();
        let mut state = self.state();
        match &self.workload {
            Workload::Profile => {
                state.ledger.end(id);
            }
            Workload::Recorded(_) => {
                state.placements.end(host, id, at);
            }
        }
    }
}

/// A job the stand-in holds.
struct Held {
    allocation_id: String,
    measured: Measured,
    started: Instant,
    /// Whether the server stopped it before its run ended, and when (its age).
    stopped: Option<Duration>,
    /// Whether the server has read its end (a beat that listed it ended was answered).
    reported: bool,
}

impl Held {
    fn age_ms(&self) -> u64 {
        let age = self.stopped.unwrap_or_else(|| self.started.elapsed());
        u64::try_from(age.as_millis()).unwrap_or(u64::MAX)
    }

    fn over(&self) -> bool {
        self.stopped.is_some() || self.age_ms() >= self.measured.wall_ms
    }

    /// The CPU it has used so far, in microseconds.
    fn cpu_used_usec(&self) -> u64 {
        self.measured.cpu_used_usec(self.age_ms())
    }
}

/// The session a welcome gave.
struct Session {
    epoch: u64,
    secret: String,
    every: Duration,
}

/// What a stand-in keeps across its beats: the jobs it holds, the jobs it retired, its beats'
/// sequence, and the CPU its jobs used that it no longer holds.
#[derive(Default)]
struct Kept {
    jobs: BTreeMap<String, Held>,
    retired: BTreeSet<String>,
    seq: u64,
    cpu_done_usec: u64,
}

/// Plays the host `shape` until the board asks the stand-ins to stop, calling the server with
/// `client` (the host's certificate).
pub fn run(shape: &Shape, client: &Client, board: &Arc<Board>) {
    let mut host = Kept::default();
    while !board.stopping() {
        let Some(session) = hello(shape, client, board) else {
            std::thread::sleep(BEAT_FALLBACK);
            continue;
        };
        while !board.stopping() {
            host.seq += 1;
            let (body, exits) = beat(shape, &session, &host, board);
            let reply = match client.post("/v1/agent/heartbeat", &body) {
                Ok(reply) => reply,
                Err(_) => {
                    // The server does not answer (it is restarting): beat again.
                    std::thread::sleep(session.every);
                    continue;
                }
            };
            if reply.status != 200 {
                break;
            }
            for id in &exits {
                if let Some(held) = host.jobs.get_mut(id) {
                    held.reported = true;
                }
                board.ended(&shape.name, id);
            }
            answer(&shape.name, &reply.body, &mut host, board);
            std::thread::sleep(session.every);
        }
    }
}

/// The hello of `shape`, and the session its welcome gives; `None` when the server refused it
/// or did not answer.
fn hello(shape: &Shape, client: &Client, board: &Board) -> Option<Session> {
    let body = json!({
        "host_id": shape.name,
        "pool": POOL,
        "agent_version": "0.1.0",
        "swap_bytes": shape.swap_bytes,
        "zswap": true,
        "shape": { "cpu_millis": shape.cpu_millis, "memory_bytes": shape.memory_bytes, "gpus": 0 },
        "capabilities": {
            "per-job": "true",
            "os": "linux",
            "arch": "x86_64",
            "runtime": "container",
            "exec": "container",
            "layered-rootfs": "true",
            "egress": "allow-list",
            "mount-provider.tierstore": "true",
            "memory-cap-bytes": shape.memory_cap_bytes.to_string(),
        },
        "labels": {},
        "phase": "serving",
        "held": [],
        "agent_process": format!("stand-in-{}", shape.name),
    });
    let reply = client.post("/v1/agent/hello", &body).ok()?;
    if reply.status != 200 {
        return None;
    }
    let welcome = &reply.body;
    let session = Session {
        epoch: welcome["epoch"].as_u64()?,
        secret: welcome["session"].as_str().unwrap_or_default().to_owned(),
        every: welcome["heartbeat_interval_ms"]
            .as_u64()
            .map_or(BEAT_FALLBACK, Duration::from_millis),
    };
    *board
        .state()
        .welcomed
        .entry(shape.name.clone())
        .or_default() += 1;
    Some(session)
}

/// The heartbeat of `shape`: every job it holds, running (with the memory it holds now) or
/// ended (as many ended ones as [`BEAT_BYTES`] leaves room for), and the jobs it retired; with the
/// ids of the ended jobs it lists. A host of the recorded part also reports its load: what its
/// jobs hold and the CPU they used, as an agent's beat does.
fn beat(shape: &Shape, session: &Session, host: &Kept, board: &Board) -> (Value, Vec<String>) {
    let running = |id: &str, held: &Held| match held.over() {
        false => json!({
            "job_id": id,
            "state": "running",
            "memory_bytes": held.measured.memory_at(held.age_ms()),
        }),
        true => json!({ "job_id": id, "state": "running" }),
    };
    let mut listed: Vec<Value> = host
        .jobs
        .iter()
        .map(|(id, held)| running(id, held))
        .collect();
    let mut bytes: usize = listed.iter().map(|entry| entry.to_string().len()).sum();
    let mut exits = Vec::new();
    for ((id, held), entry) in host.jobs.iter().zip(listed.iter_mut()) {
        if !held.over() {
            continue;
        }
        let ended = json!({ "job_id": id, "state": "exited_unacked", "result": result(id, held) });
        let grows = ended.to_string().len() - entry.to_string().len();
        if bytes + grows > BEAT_BYTES {
            break;
        }
        bytes += grows;
        *entry = ended;
        exits.push(id.clone());
    }
    let mut body = json!({
        "host_id": shape.name,
        "epoch": session.epoch,
        "session": session.secret,
        "phase": "serving",
        "seq": host.seq,
        "held": [],
        "results": [],
        "jobs": listed,
        "retired_jobs": host.retired.iter().collect::<Vec<_>>(),
    });
    if let (Workload::Recorded(_), Some(fields)) = (&board.workload, body.as_object_mut()) {
        fields.insert("load".to_owned(), load(shape, host, board));
    }
    (body, exits)
}

/// What the host of the recorded part measures now: its jobs' memory (the sum of what each holds
/// at its age, the part of it past the host's memory in swap) and the CPU its jobs used in all.
fn load(shape: &Shape, host: &Kept, board: &Board) -> Value {
    let holds: u64 = host
        .jobs
        .values()
        .filter(|held| !held.over())
        .map(|held| held.measured.memory_at(held.age_ms()))
        .sum();
    let cpu: u64 = host.cpu_done_usec + host.jobs.values().map(Held::cpu_used_usec).sum::<u64>();
    let resident = holds.min(shape.memory_bytes);
    json!({
        "seq": host.seq,
        "mono_usec": board.now_ms() * 1000,
        "cpu_usage_usec": cpu,
        "host_cpu_usec": cpu,
        "working_set_bytes": resident,
        "host_nonfile_bytes": resident,
        "host_swap_used_bytes": holds - resident,
        "jobs_memory_bytes": holds,
        "nonjob_memory_bytes": 0,
    })
}

/// The result of the ended job `id`: how its run ended, with what it measured, or killed when
/// the server stopped it.
fn result(id: &str, held: &Held) -> Value {
    let measured = &held.measured;
    if held.stopped.is_some() {
        return json!({ "job_id": id, "allocation_id": held.allocation_id, "outcome": "killed" });
    }
    let (millicores, window) = measured.cpu_peak;
    // A throttle period is 100 ms of the run its CPU series covers.
    let run_usec = measured
        .cpu_series
        .as_ref()
        .map_or(measured.wall_ms * 1000, |series| series.run_usec);
    let mut result = json!({
        "job_id": id,
        "allocation_id": held.allocation_id,
        "outcome": measured.outcome.word(),
        "usage": {
            "peak_memory_bytes": measured.peak_memory_bytes,
            "cpu_usage_usec": measured.cpu_usage_usec,
            "cpu_throttle": { "periods": run_usec / 100_000, "throttled_periods": 0 },
            "cpu_peak": { "millicores": millicores, "window_usec": window * 1_000_000 },
        },
    });
    let Some(fields) = result.as_object_mut() else {
        return result;
    };
    // An exit status for a run that exited by itself: zero for one that succeeded, one for one
    // that failed; none for one its memory limit stopped.
    match measured.outcome {
        Outcome::Succeeded => {
            fields.insert("exit_code".to_owned(), json!(0));
        }
        Outcome::Failed => {
            fields.insert("exit_code".to_owned(), json!(1));
        }
        Outcome::OutOfMemory => {}
    }
    if let Some(series) = &measured.cpu_series {
        let mut text = json!({
            "granularity_secs": series.granularity_secs,
            "points": series.points,
            "run_usec": series.run_usec,
        });
        if series.partial {
            text["partial"] = json!(true);
        }
        fields.insert("cpu_series".to_owned(), text);
    }
    if let Some(series) = &measured.memory_series {
        let mut text = json!({
            "granularity_secs": series.granularity_secs,
            "points": series.points,
            "run_usec": series.run_usec,
        });
        if series.partial {
            text["partial"] = json!(true);
        }
        if series.counts_swap {
            text["counts_swap"] = json!(true);
        }
        fields.insert("memory_series".to_owned(), text);
    }
    // A filler run is there to fill the history, not to teach a curve: its usage alone keeps its
    // result small, so a beat ends many of them.
    if JobName::parse(id).is_some_and(|name| name.class == Class::Filler) {
        fields.remove("cpu_series");
        fields.remove("memory_series");
    }
    result
}

/// Takes the server's answer to a beat of `host_name`: drops the jobs whose results it
/// acknowledged, the retired ids it acknowledged, stops the jobs it stopped, and starts (and hands
/// to the workload's judge) the jobs it started.
fn answer(host_name: &str, reply: &Value, host: &mut Kept, board: &Board) {
    let list = |key: &str| reply[key].as_array().cloned().unwrap_or_default();
    for ack in list("job_acks") {
        let (Some(id), Some(verdict)) = (ack["job_id"].as_str(), ack["ack"].as_str()) else {
            continue;
        };
        let reported = host.jobs.get(id).is_some_and(|held| held.reported);
        if reported && matches!(verdict, "ACCEPTED" | "DUPLICATE" | "STALE" | "MISMATCH") {
            if let Some(held) = host.jobs.remove(id) {
                host.cpu_done_usec += held.cpu_used_usec();
            }
            board.state().ended.insert(id.to_owned());
        }
    }
    for id in list("retired_acks") {
        if let Some(id) = id.as_str() {
            host.retired.remove(id);
        }
    }
    let mut judge_peaks = false;
    for command in list("commands") {
        let Some(id) = command["job_id"].as_str() else {
            continue;
        };
        match command["type"].as_str() {
            Some("job_stop") => match host.jobs.get_mut(id) {
                Some(held) => {
                    if !held.over() {
                        board.state().breaches.push(format!(
                            "the server stopped {id} on {host_name} before its run ended"
                        ));
                    }
                    if held.stopped.is_none() {
                        held.stopped = Some(held.started.elapsed());
                    }
                }
                None => {
                    host.retired.insert(id.to_owned());
                }
            },
            Some("job_start") if !host.jobs.contains_key(id) => {
                let booked = Booked {
                    cpu_millis: command["booked"]["cpu_millis"].as_u64().unwrap_or(0),
                    memory_bytes: command["booked"]["memory_bytes"].as_u64().unwrap_or(0),
                };
                let measured = board.workload.measured(id);
                let mut state = board.state();
                state.booked.entry(id.to_owned()).or_insert(booked);
                let judged = match &board.workload {
                    Workload::Profile => {
                        // A job whose run is over holds nothing, though its stand-in reports its
                        // end only in its next beat: the ledger judges the jobs the host runs, as
                        // a server that books by time sees them.
                        for (other, held) in &host.jobs {
                            if held.over() {
                                state.ledger.end(other);
                            }
                        }
                        let name = JobName::parse(id);
                        judge_peaks |= name
                            .is_some_and(|n| n.class == Class::Compile && n.phase == Phase::Burst);
                        state.ledger.place(host_name, id, board.now_ms(), booked)
                    }
                    Workload::Recorded(plan) => match plan.job(id) {
                        None => Err(format!(
                            "{host_name} was told to start {id}, a job this test did not submit"
                        )),
                        Some((_, true)) => Ok(()),
                        Some((_, false)) => state.placements.start(host_name, id, board.part_ms()),
                    },
                };
                if let Err(breach) = judged {
                    state.breaches.push(breach);
                }
                drop(state);
                let allocation_id = command["allocation_id"]
                    .as_str()
                    .unwrap_or_default()
                    .to_owned();
                let unknown = Script {
                    wall_ms: 0,
                    cpu_points: vec![0],
                    memory_mib: 1,
                };
                let held = Held {
                    allocation_id,
                    measured: measured.unwrap_or_else(|| Measured::of_script(&unknown)),
                    started: Instant::now(),
                    stopped: None,
                    reported: false,
                };
                host.jobs.insert(id.to_owned(), held);
            }
            _ => {}
        }
    }
    if judge_peaks {
        let judged = http_get(board.metrics, "/metrics").and_then(|(status, text)| match status {
            200 => booked_peaks_within(&text, cpu_capacity_millis()),
            _ => Err(format!("/metrics answered {status}")),
        });
        if let Err(breach) = judged {
            board.state().breaches.push(format!(
                "once {host_name} was told to start a heavy-tail job: {breach}"
            ));
        }
    }
}
