//! The job service's gateway as a client of the farm submits to it: `SubmitJob` of a job of the
//! test under its class's history key (or, for a recorded run, its history key and labels as the
//! farm's client named its classes), and the state the service reports of a job.

use js_client::Client;
use js_server_blackbox::profile::JobName;
use js_server_blackbox::recorded::{Job, submit_of};
use serde_json::json;

/// The state of a job that ended with exit status zero.
pub const SUCCEEDED: &str = "JOB_STATE_SUCCEEDED";

/// The image every job names: the stand-in agents run nothing, so any pinned image does.
const IMAGE: &str =
    "team/app@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";

/// The client of the job service's gateway.
#[derive(Clone)]
pub struct Gateway {
    client: Client,
}

impl Gateway {
    /// The gateway `client` calls.
    pub fn new(client: Client) -> Gateway {
        Gateway { client }
    }

    /// Submits the job `name`, under its class's history key: sized by the server when `needs`
    /// is `None` (the needs sent as zero), and otherwise booked `needs` (thousandths of a core,
    /// bytes of memory). The service answers a new job `201`; a job it already holds (a submit
    /// whose answer was lost, `409`) counts as submitted.
    pub fn submit(&self, name: &JobName, needs: Option<(u64, u64)>) -> Result<(), String> {
        let (cpu, memory) = needs.unwrap_or((0, 0));
        let id = name.id();
        let body = json!({ "spec": {
            "jobId": id,
            "image": IMAGE,
            "command": "run",
            "needs": { "cpuMillis": cpu.to_string(), "memoryBytes": memory.to_string() },
            "wallLimitSeconds": "600",
            "historyKey": name.class.name(),
        }});
        self.post(&id, &body)
    }

    /// Submits the recorded job `job` as its run was submitted: under its history key and
    /// labels, asking what it asked for, with its wall limit and priority.
    pub fn submit_recorded(&self, job: &Job) -> Result<(), String> {
        let submit = submit_of(&job.run);
        let mut spec = json!({
            "jobId": job.id,
            "image": IMAGE,
            "command": "run",
            "needs": {
                "cpuMillis": submit.cpu_millis.to_string(),
                "memoryBytes": submit.memory_bytes.to_string(),
            },
            "wallLimitSeconds": submit.wall_limit_secs.to_string(),
            "priority": submit.priority,
            "labels": submit.labels,
        });
        if let Some(key) = submit.history_key {
            spec["historyKey"] = json!(key);
        }
        self.post(&job.id, &json!({ "spec": spec }))
    }

    /// `SubmitJob` of the job `id` with `body`. The service answers a new job `201`; a job it
    /// already holds (a submit whose answer was lost, `409`) counts as submitted.
    fn post(&self, id: &str, body: &serde_json::Value) -> Result<(), String> {
        let reply = self
            .client
            .post("/v1/jobs", body)
            .map_err(|e| format!("submit {id}: {e}"))?;
        match reply.status {
            200..=299 | 409 => Ok(()),
            status => Err(format!("submit {id}: {status} {}", reply.body)),
        }
    }

    /// The state the service reports of the job `id` (`JOB_STATE_...`).
    pub fn state(&self, id: &str) -> Result<String, String> {
        let reply = self
            .client
            .get(&format!("/v1/jobs/{id}"))
            .map_err(|e| format!("read {id}: {e}"))?;
        match (reply.status, reply.body["job"]["state"].as_str()) {
            (200, Some(state)) => Ok(state.to_owned()),
            (status, _) => Err(format!("read {id}: {status} {}", reply.body)),
        }
    }

    /// Every job of `names` ended successfully.
    pub fn all_succeeded(&self, names: &[JobName]) -> Result<(), String> {
        for name in names {
            let state = self.state(&name.id())?;
            if state != SUCCEEDED {
                return Err(format!("{} ended {state}, not {SUCCEEDED}", name.id()));
            }
        }
        Ok(())
    }
}
