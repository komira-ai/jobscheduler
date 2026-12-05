//! A stand-in host: a scripted fixture of the agents' wire (`jobscheduler.agent.v1`, JSON over
//! HTTPS on the server's `--listen` port, the host known by its certificate), not the agent.
//! It says hello as a farm host of the stand-ins' pool says it (the pool's capabilities, its
//! execution mode, the per-job messages), takes every job the server starts on it, lists it
//! running in each heartbeat until the driver ends it, then lists it ended until the server
//! acknowledges the result, and drops what the server stops. With `load`, every heartbeat also
//! carries a load reading, as a busy host's agent sends one.
//!
//! Nothing runs: the host is busy because the server booked its room to the jobs it lists.

use std::collections::BTreeMap;

use serde_json::{Map, Value, json};
use ureq::Agent;

use crate::Ctx;
use crate::server::{PASSES, STANDIN_POOL, Server, agent, call, standin_pool};

/// A job the host holds.
struct Held {
    /// The allocation the server started it under.
    allocation: String,
    /// Whether the driver ended it (it is listed ended until the server acknowledges it).
    ended: bool,
}

/// One stand-in host, in a session with the server.
pub struct Standin {
    /// The host's id (its certificate's DNS name).
    pub id: String,
    agent: Agent,
    url: String,
    epoch: u64,
    session: String,
    seq: u64,
    load: Option<u64>,
    held: BTreeMap<String, Held>,
}

/// The capabilities a host of the stand-ins' pool reports: the pool's, its execution mode as
/// its runtime, and the per-job messages.
fn capabilities() -> Result<Map<String, Value>, String> {
    let pool: toml::Table = toml::from_str(&standin_pool()?).map_err(|e| e.to_string())?;
    let mut caps = Map::new();
    if let Some(table) = pool.get("capabilities").and_then(toml::Value::as_table) {
        for (key, value) in table {
            let value = value
                .as_str()
                .ok_or_else(|| format!("the pool's capability {key} is not a string"))?;
            caps.insert(key.clone(), json!(value));
        }
    }
    if let Some(exec) = pool.get("exec").and_then(toml::Value::as_str) {
        caps.insert("runtime".to_owned(), json!(exec));
    }
    caps.insert("per-job".to_owned(), json!("true"));
    Ok(caps)
}

impl Standin {
    /// Says hello as the host `id` with `cpu_millis` and `memory_bytes`, sending load readings
    /// when `load`.
    pub fn hello(
        ctx: &Ctx,
        server: &Server,
        id: &str,
        cpu_millis: u64,
        memory_bytes: u64,
        load: bool,
    ) -> Result<Standin, String> {
        let identity = ctx.pki.host(id)?;
        let agent = agent(&ctx.pki.server, Some(&identity))?;
        let url = format!("https://127.0.0.1:{}", server.agent_port);
        let hello = json!({
            "host_id": id,
            "pool": STANDIN_POOL,
            "agent_version": "0.0.0-standin",
            "shape": { "cpu_millis": cpu_millis, "memory_bytes": memory_bytes, "gpus": 0 },
            "capabilities": capabilities()?,
            "phase": "serving",
            "agent_process": format!("standin-{id}"),
        });
        let reply = call(
            &agent,
            "POST",
            &format!("{url}/v1/agent/hello"),
            None,
            Some(&hello),
        )?;
        if reply.status != 200 {
            return Err(format!(
                "the hello of {id} was answered {}: {}",
                reply.status, reply.body
            ));
        }
        let epoch = reply.body["epoch"]
            .as_u64()
            .ok_or_else(|| format!("the welcome of {id} has no epoch: {}", reply.body))?;
        let session = reply.body["session"]
            .as_str()
            .ok_or_else(|| format!("the welcome of {id} has no session: {}", reply.body))?;
        Ok(Standin {
            id: id.to_owned(),
            agent,
            url,
            epoch,
            session: session.to_owned(),
            seq: 0,
            load: load.then_some(0),
            held: BTreeMap::new(),
        })
    }

    /// One heartbeat: lists the jobs the host holds, then takes the jobs the answer starts,
    /// drops those it stops and those whose results it acknowledges.
    pub fn beat(&mut self) -> Result<(), String> {
        self.seq += 1;
        let jobs: Vec<Value> = self
            .held
            .iter()
            .map(|(job, held)| match held.ended {
                false => json!({ "job_id": job, "state": "running" }),
                true => json!({
                    "job_id": job,
                    "state": "exited_unacked",
                    "result": { "job_id": job, "allocation_id": held.allocation, "outcome": "succeeded", "exit_code": 0 },
                }),
            })
            .collect();
        let mut body = json!({
            "host_id": self.id,
            "epoch": self.epoch,
            "session": self.session,
            "phase": "serving",
            "seq": self.seq,
            "jobs": jobs,
        });
        if let Some(reading) = self.load.as_mut() {
            // A busy host's reading: half a core's time a second, and a GiB in use.
            *reading += 1;
            body["load"] = json!({
                "seq": *reading,
                "mono_usec": *reading * 1_000_000,
                "cpu_usage_usec": *reading * 500_000,
                "working_set_bytes": 1u64 << 30,
            });
        }
        let reply = call(
            &self.agent,
            "POST",
            &format!("{}/v1/agent/heartbeat", self.url),
            None,
            Some(&body),
        )?;
        if reply.status != 200 {
            return Err(format!(
                "a heartbeat of {} was answered {}: {}",
                self.id, reply.status, reply.body
            ));
        }
        for ack in reply.body["job_acks"].as_array().into_iter().flatten() {
            let job = ack["job_id"].as_str().unwrap_or_default();
            if self.held.get(job).is_some_and(|held| held.ended) {
                self.held.remove(job);
            }
        }
        for command in reply.body["commands"].as_array().into_iter().flatten() {
            let job = command["job_id"].as_str().unwrap_or_default().to_owned();
            match command["type"].as_str() {
                Some("job_start") if !self.held.contains_key(&job) => {
                    let allocation = command["allocation_id"]
                        .as_str()
                        .unwrap_or_default()
                        .to_owned();
                    self.held.insert(
                        job,
                        Held {
                            allocation,
                            ended: false,
                        },
                    );
                }
                Some("job_stop") => {
                    self.held.remove(&job);
                }
                _ => {}
            }
        }
        Ok(())
    }

    /// Ends the job `job` the host holds, as a run that exited 0.
    pub fn end(&mut self, job: &str) -> Result<(), String> {
        let held = self
            .held
            .get_mut(job)
            .ok_or_else(|| format!("{} holds no job {job}", self.id))?;
        held.ended = true;
        Ok(())
    }

    /// The jobs the host holds and has not ended.
    pub fn running(&self) -> Vec<String> {
        self.held
            .iter()
            .filter(|(_, h)| !h.ended)
            .map(|(job, _)| job.clone())
            .collect()
    }

    /// Whether the host holds the job `job`, running or ended.
    pub fn holds(&self, job: &str) -> bool {
        self.held.contains_key(job)
    }
}

/// One heartbeat from every host of `hosts`.
pub fn beat_all(hosts: &mut [Standin]) -> Result<(), String> {
    hosts.iter_mut().try_for_each(Standin::beat)
}

/// The heartbeat interval of the stand-ins' pool (the farm's, 1 s): the pace of the hosts'
/// heartbeats while the driver waits, as an agent keeps it. It paces; nothing is judged by it.
pub const BEAT_EVERY: std::time::Duration = std::time::Duration::from_secs(1);

/// The most heartbeat rounds a wait sends before it fails: a guard for a server that never
/// gets there, never a pass condition.
pub const MOST_ROUNDS: u32 = 120;

/// Beats every host of `hosts` once a [`BEAT_EVERY`] until `done` holds after a round, at most
/// [`MOST_ROUNDS`] rounds.
pub fn beat_until(
    hosts: &mut [Standin],
    what: &str,
    mut done: impl FnMut(&[Standin]) -> Result<bool, String>,
) -> Result<(), String> {
    for _ in 0..MOST_ROUNDS {
        beat_all(hosts)?;
        if done(hosts)? {
            return Ok(());
        }
        std::thread::sleep(BEAT_EVERY);
    }
    Err(format!(
        "{what}: not after {MOST_ROUNDS} rounds of heartbeats"
    ))
}

/// Beats every host of `hosts` until the server's count of passes has risen by at least
/// `passes` from when it was called, and returns the count. A server whose `/metrics` never
/// shows the count (a release from before it) is named as such when the wait gives up.
pub fn beat_passes(server: &Server, hosts: &mut [Standin], passes: u64) -> Result<u64, String> {
    let from = server.passes()?;
    let mut now = from;
    let waited = beat_until(hosts, "the server's passes", |_| {
        now = server.passes()?;
        Ok(now >= from + passes)
    });
    match waited {
        Err(why) if server.scrape()?.count(PASSES).is_none() => Err(format!(
            "{why}: the server's /metrics has no {PASSES}, so its passes cannot be read one by one (a release from before the count)"
        )),
        waited => waited.map(|()| now),
    }
}

/// Beats every host of `hosts` once a [`BEAT_EVERY`], `rounds` times: the pace of a wait whose
/// end the server cannot show.
pub fn beat_rounds(hosts: &mut [Standin], rounds: u32) -> Result<(), String> {
    for _ in 0..rounds {
        beat_all(hosts)?;
        std::thread::sleep(BEAT_EVERY);
    }
    Ok(())
}
