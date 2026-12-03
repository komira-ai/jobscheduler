//! The lease server's routes for a host's own cordon, as a port, and the client that calls
//! them.
//!
//! A host cordons itself with `POST /v1/hosts/{id}:cordon`, lifts its own cordon with
//! `POST /v1/hosts/{id}:uncordon` and reads itself with `GET /v1/hosts/{id}`, all with the
//! host certificate it was admitted with. [`Lease`] is the port (the update hook's steps and
//! `js-agent cordon` take it), [`HttpLease`] is the client over `js-client`. Nothing here
//! prints or keeps the key: it is read from its file by `js-client` and presented in the TLS
//! handshake only.

use std::path::Path;
use std::time::Duration;

use js_agent_wire::Taint;
use js_client::{Client, ClientError, Reply};
use js_types::CordonHolder;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::login::Login;
use crate::transport::REQUEST_LIMIT;

/// The longest cordon the lease server grants in one request; a longer ask is cut to it.
pub const MAX_CORDON_SECS: u64 = 3600;

/// The longest a [`RequestLimit`] may be: an hour, longer than any one call is waited for.
pub const MAX_REQUEST_LIMIT: Duration = Duration::from_secs(3600);

/// How long one call to the lease server may take, connect to last byte (TLS included): more
/// than zero and at most [`MAX_REQUEST_LIMIT`]. A value outside that range is refused when the
/// limit is made, by [`RequestLimitOutOfRange`]; it never reaches the client, whose deadline
/// arithmetic would overflow on a huge one, and a zero limit would fail every call unsent.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RequestLimit(Duration);

/// A request limit of zero, or longer than [`MAX_REQUEST_LIMIT`]: the value given.
#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
#[error("a request limit must be more than zero and at most {MAX_REQUEST_LIMIT:?}, not {0:?}")]
pub struct RequestLimitOutOfRange(pub Duration);

impl RequestLimit {
    /// What the agent and its verbs wait for one answer: [`REQUEST_LIMIT`].
    pub const DEFAULT: RequestLimit = RequestLimit(REQUEST_LIMIT);

    /// `limit`, when it is more than zero and at most [`MAX_REQUEST_LIMIT`].
    ///
    /// # Errors
    /// [`RequestLimitOutOfRange`] with `limit` otherwise.
    pub fn new(limit: Duration) -> Result<Self, RequestLimitOutOfRange> {
        match !limit.is_zero() && limit <= MAX_REQUEST_LIMIT {
            true => Ok(Self(limit)),
            false => Err(RequestLimitOutOfRange(limit)),
        }
    }

    /// The limit.
    #[must_use]
    pub const fn get(self) -> Duration {
        self.0
    }
}

/// When a cordon lapses, on the lease server's clock.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct CordonView {
    /// Milliseconds since the epoch.
    pub expires_at_ms: u64,
    /// Milliseconds from the server's now to `expires_at_ms`, when the server said.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_in_ms: Option<u64>,
    /// Who holds the cordon, when it was placed or taken over by a request that named a
    /// holder.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub holder: Option<String>,
}

/// What `GET /v1/hosts/{id}` says of a host's own host.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HostReading {
    /// The host id.
    pub id: String,
    /// `awaiting`, `live` or `lost`.
    pub state: String,
    /// One more at each hello of the host; 0 before the first since the server started.
    pub epoch: u64,
    /// When the current session began, on the server's clock.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_started_ms: Option<u64>,
    /// The leases the host holds: 0 or 1.
    pub leases: u64,
    /// The lease, when there is one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lease: Option<String>,
    /// The host holds no lease but has runs to finish.
    pub releasing: bool,
    /// How the host is set aside, as `GET /v1/hosts` lists it: `reserved`, `held`,
    /// `draining` or `releasing`. Absent for a host that is not set aside, and from a server
    /// that does not say.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mark: Option<String>,
    /// The cordon in force, when there is one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cordon: Option<CordonView>,
    /// The taint the host reported.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub taint: Option<Taint>,
    /// The `agent_version` of the last hello.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_version: Option<String>,
    /// The `runtime` of the last hello.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub runtime: Option<String>,
}

/// The reply to a cordon.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
pub struct Cordoned {
    /// The host was cordoned before this call.
    pub already_cordoned: bool,
    /// The cordon in force is another holder's and was left as it was: the call changed
    /// nothing. Absent from a server of an earlier release, which has no holders.
    #[serde(default)]
    pub held_by_other: bool,
    /// The host after the call.
    #[serde(flatten)]
    pub host: HostReading,
}

/// The reply to an uncordon.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
pub struct Uncordoned {
    /// A cordon was in force and this call ended it.
    pub lifted: bool,
    /// The cordon in force is another holder's and was left as it was. Absent from a server
    /// of an earlier release, which has no holders.
    #[serde(default)]
    pub held_by_other: bool,
    /// The host after the call.
    #[serde(flatten)]
    pub host: HostReading,
}

/// Why the lease server did not answer as asked.
#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum LeaseError {
    /// The server holds no host by this id (409 `unknown-host`): it has not said hello since
    /// the server started. A refusal: the server was reached and nothing was done.
    #[error(
        "unknown host (409 unknown-host): the lease server has not heard this host say hello since it started"
    )]
    UnknownHost,
    /// The server refused the request (`invalid-cordon`, `host-certificate-required`, ...), by
    /// its code, or by `http-<status>` when it sent none.
    #[error("refused: {0}")]
    Refused(String),
    /// The server could not be reached, or the connection ended before its answer was read:
    /// the transport's failure as the client tells it (a connection refused, reset, cut short or
    /// timed out, a name or a TLS handshake that failed), which is what a server that is down or
    /// restarting gives. The request may or may not have reached it.
    #[error("{0}")]
    Unreachable(String),
    /// No request could be made (the server, the credential or the CA certificate the caller
    /// was given is unusable), or the server's answer could not be used (it is not understood,
    /// or it is of another host).
    #[error("{0}")]
    Unusable(String),
}

/// The lease server's routes for the caller's own host.
pub trait Lease {
    /// `POST /v1/hosts/{id}:cordon {"lease_secs"}`: cordons for `lease_secs` from now (cut to
    /// [`MAX_CORDON_SECS`]). A repeat extends the cordon and never shortens it.
    ///
    /// # Errors
    /// [`LeaseError`].
    fn cordon(&self, lease_secs: u64) -> Result<Cordoned, LeaseError>;

    /// `POST /v1/hosts/{id}:uncordon`. Succeeds when there was no cordon.
    ///
    /// # Errors
    /// [`LeaseError`].
    fn uncordon(&self) -> Result<Uncordoned, LeaseError>;

    /// `GET /v1/hosts/{id}`.
    ///
    /// # Errors
    /// [`LeaseError`].
    fn host(&self) -> Result<HostReading, LeaseError>;
}

/// The routes of a requester that names itself, which is how the server tells the cordon of
/// one requester from another's: `js-agent cordon` uses these and no others. The update hook
/// names no holder and uses [`Lease`].
pub trait HeldLease: Lease {
    /// `POST /v1/hosts/{id}:cordon {"lease_secs", "holder", "take_over"}`: places a cordon
    /// held by `holder` when none is in force, renews one `holder` holds, and leaves another
    /// holder's as it is (the reply says `held_by_other`). With `take_over` the cordon in
    /// force becomes `holder`'s whoever held it.
    ///
    /// # Errors
    /// [`LeaseError`].
    fn cordon_held(
        &self,
        lease_secs: u64,
        holder: &CordonHolder,
        take_over: bool,
    ) -> Result<Cordoned, LeaseError>;

    /// `POST /v1/hosts/{id}:uncordon {"holder"}`: lifts the cordon only when `holder` holds
    /// it. Succeeds when there was no cordon.
    ///
    /// # Errors
    /// [`LeaseError`].
    fn uncordon_held(&self, holder: &CordonHolder) -> Result<Uncordoned, LeaseError>;
}

/// [`Lease`] over HTTP/1.1, through the pinned-root client of `js-client`, for one host.
///
/// It has no `Debug`: it holds the key of the host certificate.
pub struct HttpLease {
    client: Client,
    host: String,
}

impl HttpLease {
    /// Connects to `server` as `host`, with the host certificate `login` names, trusting `ca_cert` for `https://` (or the bundled
    /// public roots without it). `host` is a valid host id: it has no colon and nothing to escape. Every call
    /// ends within `limit`, connect and TLS included: a server that does not answer in time
    /// is [`LeaseError::Unreachable`], and the same client may be called again after it.
    ///
    /// # Errors
    ///
    /// [`ClientError::Flag`] naming `--server`, `--host-cert`, `--host-key` or
    /// `--ca-cert` when that flag, or the file it names, is unusable.
    pub fn connect(
        server: &str,
        login: &Login,
        ca_cert: Option<&Path>,
        host: &str,
        limit: RequestLimit,
    ) -> Result<Self, ClientError> {
        login
            .connect(server, ca_cert, limit.get())
            .map(|client| Self::over(client, host))
    }

    /// The own-host routes of `host` over `client`, which the caller connected: for a caller
    /// that builds its client itself, such as a test of the client's requests and of the
    /// answers it reads, against a server of its own. `host` is a valid host id.
    #[must_use]
    pub fn over(client: Client, host: &str) -> Self {
        Self {
            client,
            host: host.to_owned(),
        }
    }

    /// The path of the route: `verb` is `cordon` or `uncordon`, or none for the read.
    fn path(&self, verb: Option<&str>) -> String {
        verb.map_or_else(
            || format!("/v1/hosts/{}", self.host),
            |verb| format!("/v1/hosts/{}:{verb}", self.host),
        )
    }
}

/// The code of an error body, `{"error": "<code>"}`.
fn code(body: &Value) -> Option<&str> {
    body.get("error").and_then(Value::as_str)
}

/// The body of a 200 answer, and the error of any other: `unknown-host` for the 409 of that
/// code, else the server's code, else `http-<status>` (an answer with no code in its body). A
/// server that was not reached, or went away before its answer was read, is
/// [`LeaseError::Unreachable`].
fn answer(reply: Result<Reply, ClientError>) -> Result<Value, LeaseError> {
    // A call made answers no other error than `ClientError::Server`.
    let reply = reply.map_err(|err| LeaseError::Unreachable(err.to_string()))?;
    match (reply.status, code(&reply.body)) {
        (200, _) => Ok(reply.body),
        (409, Some("unknown-host")) => Err(LeaseError::UnknownHost),
        (status, found) => Err(LeaseError::Refused(
            found.map_or_else(|| format!("http-{status}"), str::to_owned),
        )),
    }
}

/// A 200 body as the type the route answers; a body that is not one is the server not being
/// understood.
fn read<T: serde::de::DeserializeOwned>(body: Value) -> Result<T, LeaseError> {
    serde_json::from_value(body)
        .map_err(|err| LeaseError::Unusable(format!("the answer is not understood: {err}")))
}

impl Lease for HttpLease {
    fn cordon(&self, lease_secs: u64) -> Result<Cordoned, LeaseError> {
        let body = json!({ "lease_secs": lease_secs });
        let sent = self.client.post(&self.path(Some("cordon")), &body);
        answer(sent).and_then(read)
    }

    fn uncordon(&self) -> Result<Uncordoned, LeaseError> {
        let sent = self.client.post(&self.path(Some("uncordon")), &json!({}));
        answer(sent).and_then(read)
    }

    fn host(&self) -> Result<HostReading, LeaseError> {
        answer(self.client.get(&self.path(None))).and_then(read)
    }
}

impl HeldLease for HttpLease {
    fn cordon_held(
        &self,
        lease_secs: u64,
        holder: &CordonHolder,
        take_over: bool,
    ) -> Result<Cordoned, LeaseError> {
        let mut body = json!({ "lease_secs": lease_secs, "holder": holder.as_str() });
        if take_over {
            body["take_over"] = json!(true);
        }
        let sent = self.client.post(&self.path(Some("cordon")), &body);
        answer(sent).and_then(read)
    }

    fn uncordon_held(&self, holder: &CordonHolder) -> Result<Uncordoned, LeaseError> {
        let body = json!({ "holder": holder.as_str() });
        let sent = self.client.post(&self.path(Some("uncordon")), &body);
        answer(sent).and_then(read)
    }
}
