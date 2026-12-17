//! The stand-in in the job service's place: plain HTTP/1.1 on the guest's loopback at a port the
//! kernel picks (the agent takes `http://` for a loopback server), speaking the agent's protocol
//! (`jobscheduler.agent.v1`, docs/design/agent-wire.md) as the wire says it and no further. It
//! welcomes every hello into one session, and to each heartbeat of that session answers with the
//! commands the driver queued and an `ACCEPTED` for each result the heartbeat carries. It keeps
//! what the driver judges by: every heartbeat's `host_nonfile_bytes`, labelled with the driver's
//! mark at the moment it came, and its `providers_down`; each job's last state, each job's result
//! (and each allocation's, for a job placed again), and the jobs the agent retired.
//!
//! It runs no job and places nothing: the agent is the only program of this repository in the
//! guest.

use std::collections::BTreeMap;
use std::io::{BufRead as _, BufReader, Read as _, Write as _};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

use js_blackbox::Reading;
use serde_json::{Value, json};

/// The session the stand-in welcomes the agent into.
const SESSION: &str = "blackbox-standin";

/// The epoch of that session.
const EPOCH: u64 = 1;

/// The heartbeat interval the welcome asks for, in ms.
pub const HEARTBEAT_MS: u64 = 500;

/// How long the stand-in waits on one request's bytes.
const READ_LIMIT: Duration = Duration::from_secs(30);

/// What the stand-in has heard.
#[derive(Debug, Default)]
pub struct Heard {
    /// How many hellos it welcomed.
    pub hellos: u32,
    /// Every heartbeat of the session, in order, with the mark the driver had set.
    pub beats: Vec<Reading>,
    /// Each job's last state (`starting`, `running`, `exited_unacked`).
    pub states: BTreeMap<String, String>,
    /// Each job's result, the first time it came.
    pub results: BTreeMap<String, Value>,
    /// How many heartbeats came after the last result was first heard.
    pub beats_after_result: u32,
    /// Every result, the first time each allocation's came, in order: a job placed again under
    /// another allocation has one for each.
    pub ends: Vec<Value>,
    /// Each heartbeat's `providers_down` (none listed: empty), in order.
    pub providers_down: Vec<Vec<String>>,
    /// Every job the agent listed as retired (`retired_jobs`).
    pub retired: std::collections::BTreeSet<String>,
    /// The commands not yet sent.
    queued: Vec<Value>,
    /// The mark the driver set: the index of the fixture bound over `/proc/meminfo`.
    mark: usize,
}

/// The stand-in, serving on its own thread until the driver ends.
#[derive(Debug, Clone)]
pub struct Standin {
    addr: SocketAddr,
    heard: Arc<Mutex<Heard>>,
}

impl Standin {
    /// Listens on `127.0.0.1` at a port the kernel picks, and serves each connection on a thread.
    ///
    /// # Errors
    ///
    /// A line, when the port cannot be bound.
    pub fn start() -> Result<Self, String> {
        let listener = TcpListener::bind("127.0.0.1:0").map_err(|e| format!("bind: {e}"))?;
        let addr = listener.local_addr().map_err(|e| format!("bind: {e}"))?;
        let heard = Arc::new(Mutex::new(Heard::default()));
        let shared = Arc::clone(&heard);
        std::thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                let shared = Arc::clone(&shared);
                std::thread::spawn(move || serve(stream, &shared));
            }
        });
        Ok(Self { addr, heard })
    }

    /// The URL the agent's `--server` names.
    pub fn url(&self) -> String {
        format!("http://{}", self.addr)
    }

    /// What it has heard so far.
    pub fn heard(&self) -> MutexGuard<'_, Heard> {
        self.heard
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// Sets the mark every heartbeat from now on is labelled with.
    pub fn mark(&self, mark: usize) {
        self.heard().mark = mark;
    }

    /// Queues `command` (a job start or stop, as the wire says it) for the next heartbeat's answer.
    pub fn queue(&self, command: Value) {
        self.heard().queued.push(command);
    }

    /// Whether every queued command has gone out in an answer.
    pub fn sent(&self) -> bool {
        self.heard().queued.is_empty()
    }
}

/// Serves one connection: one request, its answer, and the connection closed.
fn serve(stream: TcpStream, heard: &Mutex<Heard>) {
    let _ = stream.set_read_timeout(Some(READ_LIMIT));
    let mut reader = BufReader::new(&stream);
    let Some((path, body)) = request(&mut reader) else {
        return;
    };
    let parsed: Value = serde_json::from_slice(&body).unwrap_or(Value::Null);
    let mut heard = heard
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    let (status, answer) = match path.as_str() {
        "/v1/agent/hello" => hello(&mut heard, &parsed),
        "/v1/agent/heartbeat" => heartbeat(&mut heard, &parsed),
        _ => (404, json!({"error": "not-found"})),
    };
    drop(heard);
    let text = answer.to_string();
    let reason = match status {
        200 => "OK",
        404 => "Not Found",
        _ => "Conflict",
    };
    let _ = write!(
        &stream,
        "HTTP/1.1 {status} {reason}\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{text}",
        text.len()
    );
}

/// The path and body of one request read from `reader`, or `None` for one that is not HTTP/1.1
/// with a `content-length` the stand-in can read.
fn request(reader: &mut BufReader<&TcpStream>) -> Option<(String, Vec<u8>)> {
    let mut line = String::new();
    reader.read_line(&mut line).ok()?;
    let path = line.split_whitespace().nth(1)?.to_owned();
    let mut length = 0_usize;
    loop {
        line.clear();
        reader.read_line(&mut line).ok()?;
        let header = line.trim_end();
        if header.is_empty() {
            break;
        }
        if let Some((name, value)) = header.split_once(':')
            && name.eq_ignore_ascii_case("content-length")
        {
            length = value.trim().parse().ok()?;
        }
    }
    let mut body = vec![0; length];
    reader.read_exact(&mut body).ok()?;
    Some((path, body))
}

/// The welcome into the stand-in's one session, in the pool the hello names.
fn hello(heard: &mut Heard, hello: &Value) -> (u16, Value) {
    heard.hellos += 1;
    let pool = hello["pool"].as_str().unwrap_or("blackbox");
    (
        200,
        json!({
            "protocol": 1,
            "epoch": EPOCH,
            "heartbeat_interval_ms": HEARTBEAT_MS,
            "grace_ms": 30 * HEARTBEAT_MS,
            "pool": pool,
            "session": SESSION,
        }),
    )
}

/// The answer to a heartbeat: a conflict for another session (the agent then says hello again),
/// else the queued commands, an `ACCEPTED` for each result it carries and an ack of each job it
/// retired; what it carried is kept.
fn heartbeat(heard: &mut Heard, beat: &Value) -> (u16, Value) {
    if beat["session"].as_str() != Some(SESSION) || beat["epoch"].as_u64() != Some(EPOCH) {
        return (409, json!({"error": "stale-epoch"}));
    }
    let mark = heard.mark;
    heard.beats.push(Reading {
        bound: mark,
        host_nonfile_bytes: beat["load"]["host_nonfile_bytes"].as_u64(),
    });
    heard.beats_after_result += 1;
    let mut acks = Vec::new();
    for job in beat["jobs"].as_array().into_iter().flatten() {
        let Some(id) = job["job_id"].as_str() else {
            continue;
        };
        if let Some(state) = job["state"].as_str() {
            heard.states.insert(id.to_owned(), state.to_owned());
        }
        if job["result"].is_object() {
            if !heard.results.contains_key(id) {
                heard.results.insert(id.to_owned(), job["result"].clone());
                heard.beats_after_result = 0;
            }
            let allocation = &job["result"]["allocation_id"];
            if !heard
                .ends
                .iter()
                .any(|end| end["job_id"] == job["job_id"] && end["allocation_id"] == *allocation)
            {
                heard.ends.push(job["result"].clone());
            }
            acks.push(json!({"job_id": id, "ack": "ACCEPTED"}));
        }
    }
    let down = beat["providers_down"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .map(str::to_owned)
        .collect();
    heard.providers_down.push(down);
    let retired: Vec<Value> = beat["retired_jobs"].as_array().cloned().unwrap_or_default();
    heard
        .retired
        .extend(retired.iter().filter_map(Value::as_str).map(str::to_owned));
    let commands = std::mem::take(&mut heard.queued);
    (
        200,
        json!({
            "commands": commands,
            "job_acks": acks,
            "retired_acks": retired,
        }),
    )
}
