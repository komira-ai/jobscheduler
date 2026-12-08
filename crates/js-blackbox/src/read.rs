//! The reader of what the tests are told: a host of the job service's `GET /v1/hosts` (the
//! proto3 JSON of `ListHostsResponse` through its HTTP gateway, where a field at its default value
//! is left out), and how many of the agents' requests the server has answered, from its
//! `/metrics` (Prometheus text).

use serde_json::Value;

use crate::Seen;

/// A host as the job service lists it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HostSeen {
    /// `HOST_STATE_LIVE`, `HOST_STATE_LOST`, `HOST_STATE_AWAITING`, or `HOST_STATE_UNSPECIFIED`
    /// when the answer leaves the state out.
    pub state: String,
    /// The version its agent reported, empty when left out.
    pub agent_version: String,
    /// Whether it is cordoned: the answer names when its cordon ends (`cordonExpiresAtMs`),
    /// which it leaves out for a host with none.
    pub cordoned: bool,
}

/// The host `id` of a `GET /v1/hosts` answer, or `None` when it is not listed (or the answer
/// is not a host list).
#[must_use]
pub fn host(list: &Value, id: &str) -> Option<HostSeen> {
    list.get("hosts")?
        .as_array()?
        .iter()
        .find(|h| h.get("id").and_then(Value::as_str) == Some(id))
        .map(|h| HostSeen {
            state: text_or(h, "state", "HOST_STATE_UNSPECIFIED"),
            agent_version: text_or(h, "agentVersion", ""),
            cordoned: h.get("cordonExpiresAtMs").is_some(),
        })
}

fn text_or(object: &Value, key: &str, absent: &str) -> String {
    object
        .get(key)
        .and_then(Value::as_str)
        .unwrap_or(absent)
        .to_owned()
}

/// The family of the server's `/metrics` that counts the requests it answered, by route.
pub const REQUESTS: &str = "js_requests_total";

/// The routes of an agent's hello and heartbeat, as [`REQUESTS`] labels them.
pub const AGENT_ROUTES: [&str; 2] = ["/v1/agent/hello", "/v1/agent/heartbeat"];

/// How many hellos and heartbeats of agents the server answered, read from its `/metrics` text
/// `metrics`: the sum of the [`REQUESTS`] samples of the [`AGENT_ROUTES`]. A route the server
/// has answered nothing on has no sample and counts 0. `None` when `metrics` does not declare
/// [`REQUESTS`] (it is not the server's metrics) or a sample of an agent route does not read as
/// a count.
#[must_use]
pub fn agent_answers(metrics: &str) -> Option<u64> {
    let declared = metrics.lines().any(|line| {
        line.strip_prefix("# TYPE ")
            .and_then(|rest| rest.split_whitespace().next())
            == Some(REQUESTS)
    });
    if !declared {
        return None;
    }
    let samples = AGENT_ROUTES.iter().map(|route| {
        let series = format!("{REQUESTS}{{route=\"{route}\"}} ");
        let line = metrics.lines().find_map(|line| line.strip_prefix(&series));
        line.map_or(Some(0), |count| count.trim().parse::<u64>().ok())
    });
    samples.sum()
}

/// Whether the server has heard the agent since a wait began, from the readings of
/// [`agent_answers`] the wait takes: the first reading that is a count is the baseline, and the
/// agent is heard once a later count is above it. A host the server lists live has not been heard
/// by that alone (a listing stays live until the grace runs out), so a wait that must start from
/// a host the server has just heard waits on this as well.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Heard {
    /// The first count read, once one was.
    before: Option<u64>,
}

impl Heard {
    /// Takes one reading of the count, or why it could not be read: [`Seen::Yes`] once a count is
    /// above the baseline, [`Seen::No`] with why not otherwise. A reading that fails sets no
    /// baseline and is only not yet, as a server that does not answer this once is.
    pub fn see(&mut self, count: Result<u64, String>) -> Seen {
        match (self.before, count) {
            (_, Err(why)) => Seen::No(why),
            (None, Ok(count)) => {
                self.before = Some(count);
                Seen::No(format!(
                    "the server had answered {count} hello(s) and heartbeat(s) when the wait began"
                ))
            }
            (Some(before), Ok(count)) if count > before => Seen::Yes,
            (Some(before), Ok(_)) => Seen::No(format!(
                "the server has answered no hello or heartbeat since it had answered {before}"
            )),
        }
    }
}
