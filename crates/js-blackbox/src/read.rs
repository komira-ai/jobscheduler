//! The reader of what the tests are told: a host of the job service's `GET /v1/hosts` (the
//! proto3 JSON of `ListHostsResponse` through its HTTP gateway, where a field at its default value
//! is left out).

use serde_json::Value;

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
