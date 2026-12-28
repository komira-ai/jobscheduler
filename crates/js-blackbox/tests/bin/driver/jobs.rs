//! A driver as a client of the job service: its calls over the HTTP gateway, and the bounded waits
//! for a host to be listed and for a job to end, measured on the system's monotonic clock with a
//! probe every second.

use std::path::Path;
use std::time::Duration;

use js_blackbox::vm::{LIVE_WITHIN, ended, held, state};
use js_blackbox::{LIVE, Seen, host as host_of};
use js_client::Client;
use serde_json::Value;

use crate::agent::HOST_ID;
use crate::host::watch;

/// A client of the job service.
pub struct Jobs {
    client: Client,
}

impl Jobs {
    /// A client that calls the job service on the loopback's `port` with the token of the file
    /// `token`, trusting the certificate `pem`.
    ///
    /// # Errors
    ///
    /// A line, when the token or the certificate cannot be used.
    pub fn connect(port: u16, token: &Path, pem: &Path) -> Result<Jobs, String> {
        Client::connect(
            &format!("https://127.0.0.1:{port}"),
            token,
            Some(pem),
            Duration::from_secs(10),
        )
        .map(|client| Jobs { client })
        .map_err(|e| format!("the job service's client: {e}"))
    }

    /// `GET path` of the job service: the answer, or why there is none.
    pub fn get(&self, path: &str) -> Result<Value, String> {
        let reply = self
            .client
            .get(path)
            .map_err(|e| format!("GET {path}: {e}"))?;
        if reply.status != 200 {
            return Err(format!("GET {path}: {} {}", reply.status, reply.body));
        }
        Ok(reply.body)
    }

    /// `POST path` of the job service with `body`: a submit answers 201, any other call 200.
    pub fn post(&self, path: &str, body: &Value) -> Result<(), String> {
        let reply = self
            .client
            .post(path, body)
            .map_err(|e| format!("POST {path}: {e}"))?;
        if !matches!(reply.status, 200 | 201) {
            return Err(format!("POST {path}: {} {}", reply.status, reply.body));
        }
        Ok(())
    }

    /// The agent is listed live with the package's version within [`LIVE_WITHIN`].
    pub fn live(&self, version: &str) -> Result<String, String> {
        let waited = watch(|w| {
            w.until(LIVE_WITHIN, &mut || match self.host() {
                Ok((state, seen)) if state == LIVE && seen == version => Seen::Yes,
                Ok((state, seen)) => Seen::No(format!("listed {state}, version {seen:?}")),
                Err(why) => Seen::No(why),
            })
        });
        let after = waited.within(&format!("{HOST_ID} listed live as {version}"), LIVE_WITHIN)?;
        Ok(format!(
            "live {} ms after its unit's start",
            after.as_millis()
        ))
    }

    /// The host's state and agent version as the job service lists them.
    fn host(&self) -> Result<(String, String), String> {
        let list = self.get("/v1/hosts")?;
        let host = host_of(&list, HOST_ID).ok_or_else(|| format!("{HOST_ID} is not listed"))?;
        Ok((host.state, host.agent_version))
    }

    /// Waits within `limit` for the job `id` to be in a state `wanted` accepts, and says how long
    /// it took; the job as the service lists it when it is not.
    pub fn until_state(
        &self,
        id: &str,
        limit: Duration,
        wanted: &dyn Fn(&str) -> bool,
    ) -> Result<Duration, String> {
        let path = format!("/v1/jobs/{id}");
        let mut last = Value::Null;
        let waited = watch(|w| {
            w.until(
                limit,
                &mut || match self.get(&path).and_then(|answer| held(&answer, "job")) {
                    Ok(job) => {
                        let seen = state(&job);
                        last = job;
                        match seen {
                            Ok(s) if wanted(&s) => Seen::Yes,
                            Ok(s) => Seen::No(s),
                            Err(why) => Seen::No(why),
                        }
                    }
                    Err(why) => Seen::No(why),
                },
            )
        });
        waited
            .within(&format!("the job {id}"), limit)
            .map_err(|why| format!("{why}; the job: {last}"))
    }

    /// Waits for the job `id` to end within `limit`: its result, and how long it took.
    pub fn result(&self, id: &str, limit: Duration) -> Result<(Value, Duration), String> {
        let after = self.until_state(id, limit, &ended)?;
        let answer = self.get(&format!("/v1/jobs/{id}/result"))?;
        Ok((held(&answer, "result")?, after))
    }
}
