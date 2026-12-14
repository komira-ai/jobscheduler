//! The stand-in agents: one thread for each host of `profile::HOSTS`, speaking the agent wire to the
//! server as a host of fixed cores and memory that runs no job. Told to start a job, it holds it
//! for as long as the job's run lasts ([`Script::wall_ms`]) and then reports the run ended with
//! the CPU and memory the replay profile says it measured, until the server acknowledges the
//! result. Each start is handed to the [`Ledger`] as it arrives, which judges it with what runs
//! beside it; a breach is kept on the [`Board`] for the scenario to report.
//!
//! A stand-in says hello again whenever the server refuses its session (as after the server's
//! restart), and keeps beating through a server that does not answer.

use std::collections::{BTreeMap, BTreeSet};
use std::net::SocketAddr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use js_client::Client;
use js_server_blackbox::profile::{
    Class, HOST_CPU_MILLIS, HOST_MEMORY_BYTES, JobName, Phase, Script, cpu_capacity_millis,
};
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

/// What the stand-ins and the scenario share.
pub struct Board {
    state: Mutex<State>,
    stop: AtomicBool,
    epoch: Instant,
    metrics: SocketAddr,
}

/// What the stand-ins saw.
#[derive(Default)]
pub struct State {
    /// The jobs running on each host, every burst job judged as it was started.
    pub ledger: Ledger,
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
    /// A board for stand-ins whose server writes its metrics on `metrics`.
    pub fn new(metrics: SocketAddr) -> Board {
        Board {
            state: Mutex::new(State::default()),
            stop: AtomicBool::new(false),
            epoch: Instant::now(),
            metrics,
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
    fn now_ms(&self) -> u64 {
        u64::try_from(self.epoch.elapsed().as_millis()).unwrap_or(u64::MAX)
    }

    /// The first breach, if any.
    pub fn breach(&self) -> Result<(), String> {
        match self.state().breaches.first() {
            Some(first) => Err(first.clone()),
            None => Ok(()),
        }
    }
}

/// A job the stand-in holds.
struct Held {
    allocation_id: String,
    script: Script,
    started: Instant,
    /// Whether the server stopped it before its run ended.
    stopped: bool,
    /// Whether the server has read its end (a beat that listed it ended was answered).
    reported: bool,
}

impl Held {
    fn over(&self) -> bool {
        self.stopped || self.started.elapsed() >= Duration::from_millis(self.script.wall_ms)
    }
}

/// The session a welcome gave.
struct Session {
    epoch: u64,
    secret: String,
    every: Duration,
}

/// Plays the host `host` until the board asks the stand-ins to stop, calling the server with
/// `client` (the host's certificate).
pub fn run(host: &str, client: &Client, board: &Arc<Board>) {
    let mut jobs: BTreeMap<String, Held> = BTreeMap::new();
    let mut retired: BTreeSet<String> = BTreeSet::new();
    let mut seq = 0u64;
    while !board.stopping() {
        let Some(session) = hello(host, client, board) else {
            std::thread::sleep(BEAT_FALLBACK);
            continue;
        };
        while !board.stopping() {
            seq += 1;
            let (body, exits) = beat(host, &session, seq, &jobs, &retired);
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
                if let Some(held) = jobs.get_mut(id) {
                    held.reported = true;
                }
                board.state().ledger.end(id);
            }
            answer(host, &reply.body, &mut jobs, &mut retired, board);
            std::thread::sleep(session.every);
        }
    }
}

/// The hello of `host`, and the session its welcome gives; `None` when the server refused it
/// or did not answer.
fn hello(host: &str, client: &Client, board: &Board) -> Option<Session> {
    let body = json!({
        "host_id": host,
        "pool": POOL,
        "agent_version": "0.1.0",
        // Swap behind the jobs, as the farm's Linux nodes report it: a host judged by its jobs'
        // memory charges that reported none would be refused every job (`memory-no-swap`).
        "swap_bytes": HOST_MEMORY_BYTES,
        "zswap": true,
        "shape": { "cpu_millis": HOST_CPU_MILLIS, "memory_bytes": HOST_MEMORY_BYTES, "gpus": 0 },
        "capabilities": {
            "per-job": "true",
            "os": "linux",
            "arch": "x86_64",
            "runtime": "container",
            "exec": "container",
            "layered-rootfs": "true",
            "egress": "allow-list",
            "mount-provider.tierstore": "true",
            "memory-cap-bytes": HOST_MEMORY_BYTES.to_string(),
        },
        "labels": {},
        "phase": "serving",
        "held": [],
        "agent_process": format!("stand-in-{host}"),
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
    *board.state().welcomed.entry(host.to_owned()).or_default() += 1;
    Some(session)
}

/// The heartbeat of `host`: every job it holds, running or ended (as many ended ones as
/// [`BEAT_BYTES`] leaves room for), and the jobs it retired; with the ids of the ended jobs it
/// lists.
fn beat(
    host: &str,
    session: &Session,
    seq: u64,
    jobs: &BTreeMap<String, Held>,
    retired: &BTreeSet<String>,
) -> (Value, Vec<String>) {
    let running = |id: &str, held: &Held| match held.over() {
        false => json!({
            "job_id": id,
            "state": "running",
            "memory_bytes": held.script.peak_memory_bytes(),
        }),
        true => json!({ "job_id": id, "state": "running" }),
    };
    let mut listed: Vec<Value> = jobs.iter().map(|(id, held)| running(id, held)).collect();
    let mut bytes: usize = listed.iter().map(|entry| entry.to_string().len()).sum();
    let mut exits = Vec::new();
    for ((id, held), entry) in jobs.iter().zip(listed.iter_mut()) {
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
    let body = json!({
        "host_id": host,
        "epoch": session.epoch,
        "session": session.secret,
        "phase": "serving",
        "seq": seq,
        "held": [],
        "results": [],
        "jobs": listed,
        "retired_jobs": retired.iter().collect::<Vec<_>>(),
    });
    (body, exits)
}

/// The result of the ended job `id`: succeeded with what its script measured, or killed when the
/// server stopped it.
fn result(id: &str, held: &Held) -> Value {
    let script = &held.script;
    if held.stopped {
        return json!({ "job_id": id, "allocation_id": held.allocation_id, "outcome": "killed" });
    }
    let window = script.peak_window_secs() as u64;
    let mut result = json!({
        "job_id": id,
        "allocation_id": held.allocation_id,
        "outcome": "succeeded",
        "exit_code": 0,
        "usage": {
            "peak_memory_bytes": script.peak_memory_bytes(),
            "cpu_usage_usec": script.cpu_usage_usec(),
            "cpu_throttle": { "periods": script.run_usec() / 100_000, "throttled_periods": 0 },
            "cpu_peak": { "millicores": script.cpu_peak_millicores(), "window_usec": window * 1_000_000 },
        },
        "cpu_series": {
            "granularity_secs": 1,
            "points": script.cpu_points,
            "run_usec": script.run_usec(),
        },
        "memory_series": {
            "granularity_secs": 1,
            "points": script.memory_points(),
            "run_usec": script.run_usec(),
        },
    });
    // A filler run is there to fill the history, not to teach a curve: its usage alone keeps its
    // result small, so a beat ends many of them.
    if JobName::parse(id).is_some_and(|name| name.class == Class::Filler)
        && let Some(fields) = result.as_object_mut()
    {
        fields.remove("cpu_series");
        fields.remove("memory_series");
    }
    result
}

/// Takes the server's answer to a beat of `host`: drops the jobs whose results it acknowledged,
/// the retired ids it acknowledged, stops the jobs it stopped, and starts (and hands to the
/// ledger) the jobs it started.
fn answer(
    host: &str,
    reply: &Value,
    jobs: &mut BTreeMap<String, Held>,
    retired: &mut BTreeSet<String>,
    board: &Board,
) {
    let list = |key: &str| reply[key].as_array().cloned().unwrap_or_default();
    for ack in list("job_acks") {
        let (Some(id), Some(verdict)) = (ack["job_id"].as_str(), ack["ack"].as_str()) else {
            continue;
        };
        let reported = jobs.get(id).is_some_and(|held| held.reported);
        if reported && matches!(verdict, "ACCEPTED" | "DUPLICATE" | "STALE" | "MISMATCH") {
            jobs.remove(id);
            board.state().ended.insert(id.to_owned());
        }
    }
    for id in list("retired_acks") {
        if let Some(id) = id.as_str() {
            retired.remove(id);
        }
    }
    let mut judge_peaks = false;
    for command in list("commands") {
        let Some(id) = command["job_id"].as_str() else {
            continue;
        };
        match command["type"].as_str() {
            Some("job_stop") => match jobs.get_mut(id) {
                Some(held) => {
                    if !held.over() {
                        board.state().breaches.push(format!(
                            "the server stopped {id} on {host} before its run ended"
                        ));
                    }
                    held.stopped = true;
                }
                None => {
                    retired.insert(id.to_owned());
                }
            },
            Some("job_start") if !jobs.contains_key(id) => {
                let booked = Booked {
                    cpu_millis: command["booked"]["cpu_millis"].as_u64().unwrap_or(0),
                    memory_bytes: command["booked"]["memory_bytes"].as_u64().unwrap_or(0),
                };
                let name = JobName::parse(id);
                judge_peaks |=
                    name.is_some_and(|n| n.class == Class::Compile && n.phase == Phase::Burst);
                let script = name.map_or_else(
                    || Script {
                        wall_ms: 0,
                        cpu_points: vec![0],
                        memory_mib: 1,
                    },
                    |n| n.script(),
                );
                let mut state = board.state();
                state.booked.entry(id.to_owned()).or_insert(booked);
                if let Err(breach) = state.ledger.place(host, id, board.now_ms(), booked) {
                    state.breaches.push(breach);
                }
                drop(state);
                let allocation_id = command["allocation_id"]
                    .as_str()
                    .unwrap_or_default()
                    .to_owned();
                let held = Held {
                    allocation_id,
                    script,
                    started: Instant::now(),
                    stopped: false,
                    reported: false,
                };
                jobs.insert(id.to_owned(), held);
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
                "once {host} was told to start a heavy-tail job: {breach}"
            ));
        }
    }
}
