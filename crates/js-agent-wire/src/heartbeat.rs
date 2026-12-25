//! Keeping a session: [`Heartbeat`] up, [`HeartbeatReply`] down, and the job results that
//! ride in the heartbeat until the server acknowledges them. The run lists (`held`,
//! `results`, `result_acks`) stay on the wire because every previous release sends and
//! reads them; an agent of this release sends them empty and a server of this release
//! answers `result_acks` empty.

use std::collections::BTreeSet;
use std::fmt;

use js_types::{SWAP_BYTES_KEY, Shape, ZSWAP_KEY};
use serde::de::{SeqAccess, Visitor};
use serde::{Deserialize, Deserializer, Serialize};
use serde_json::Value;

use crate::check::{self, At};
use crate::command::Command;
use crate::error::{Rule, ValidationError};
use crate::hello::Phase;
use crate::limits;
use crate::load::NodeLoad;
use crate::log_sink::{self, LogGrant, LogGrantState};
use crate::per_job::{self, HeldJob, JobResultAck};
use crate::refusal;

/// Where a held run is in its life on the host.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum HeldState {
    /// The run is starting: its container is being created, or its image is still being
    /// fetched and nothing exists on the host yet (the run holds its booking and slot).
    Starting,
    /// The container runs.
    Running,
    /// The container has exited and its result is not yet acknowledged.
    ExitedUnacked,
    /// A state this version does not know; kept so the rest of the message decodes.
    #[serde(other)]
    Unknown,
}

/// A run the agent holds, as every previous release lists it. An agent of this release
/// holds no run and sends none. A run stays listed until its container and scratch are gone
/// and its result is acknowledged, so the server never sees a gap that would make it
/// requeue running work.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HeldRun {
    /// The run's id.
    pub run_id: String,
    /// Where the run is.
    pub state: HeldState,
}

/// How a run ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Outcome {
    /// The job exited with status zero.
    Succeeded,
    /// The job exited with a nonzero status; an exit status of zero is refused.
    Failed,
    /// The job was stopped or cancelled.
    Killed,
    /// The job passed its wall-time limit and was killed.
    TimedOut,
    /// The job passed its memory limit.
    OutOfMemory,
    /// No container could be started; no job ran, so an exit status of zero is refused.
    FailedToStart,
    /// An outcome this version does not know; kept so the rest of the message decodes.
    #[serde(other)]
    Unknown,
}

/// The result of one run, resent in every heartbeat until a [`ResultAck`] names it. An
/// agent of this release sends none; a job's result travels in `jobs`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RunResult {
    /// The run's id.
    pub run_id: String,
    /// The lease the run was started under.
    pub lease_id: String,
    /// How the run ended.
    pub outcome: Outcome,
    /// The exit status, when the job exited by itself.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exit_code: Option<i32>,
    /// A refusal code or short text saying why, when the outcome is not a clean exit.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    /// The end of what the job printed, when the agent could read it (a contained run whose
    /// container had not been removed yet). Returned verbatim to whoever can read the run,
    /// so a task must not print secrets.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub log_tail: Option<LogTail>,
}

/// The last bytes a contained job wrote to its standard output and standard error, kept
/// apart. Each stream is at most [`limits::MAX_LOG_STREAM_LEN`] bytes of UTF-8 (a cut never
/// splits a character), and `truncated` says that the job printed more than is kept of
/// either one.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct LogTail {
    /// The tail of the job's standard output.
    #[serde(default)]
    pub stdout: String,
    /// The tail of the job's standard error.
    #[serde(default)]
    pub stderr: String,
    /// Whether the job printed more than the two tails hold.
    #[serde(default)]
    pub truncated: bool,
}

/// A host's report that it can no longer be trusted clean (design 5.12), sent in every
/// heartbeat until the server acknowledges it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Taint {
    /// A short code for why the host is tainted.
    pub reason: String,
    /// The run whose job or cleanup led to it, when there is one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub run_id: Option<String>,
    /// The check that found it, when a check did.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub check: Option<String>,
}

/// Why a host will not take a whole-node lease (design 5.4). The scheduler acts on the
/// code only and never parses the detail.
///
/// An unknown code text decodes as [`RefusalReason::SetupFailed`]: a refusal this version
/// cannot classify still counts as a failed prepare, never as a success.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(from = "String", into = "String")]
pub enum RefusalReason {
    /// The host is not quiet: other work runs on it.
    NotQuiet,
    /// The host's noise is over the pool's bound.
    NoiseOverBound,
    /// The agent's setup (checks or the readiness hook) failed. Also what a code this
    /// version does not know reads as.
    SetupFailed,
    /// The host is not safe to hand over whole.
    HostUnsafe,
    /// The host cannot serve a whole-node lease at all.
    Unsupported,
}

impl From<String> for RefusalReason {
    fn from(text: String) -> Self {
        match text.as_str() {
            "not-quiet" => Self::NotQuiet,
            "noise-over-bound" => Self::NoiseOverBound,
            "host-unsafe" => Self::HostUnsafe,
            "unsupported" => Self::Unsupported,
            _ => Self::SetupFailed,
        }
    }
}

impl From<RefusalReason> for String {
    fn from(reason: RefusalReason) -> Self {
        let text = match reason {
            RefusalReason::NotQuiet => "not-quiet",
            RefusalReason::NoiseOverBound => "noise-over-bound",
            RefusalReason::SetupFailed => "setup-failed",
            RefusalReason::HostUnsafe => "host-unsafe",
            RefusalReason::Unsupported => "unsupported",
        };
        text.to_string()
    }
}

/// An agent's refusal of an exclusive lease it was told to prepare for.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ExclusiveRefusal {
    /// The lease the refusal is for.
    pub lease_id: String,
    /// Why, as a code from the bounded set.
    pub code: RefusalReason,
    /// Free text for a person. Decoding cuts a detail over
    /// [`limits::MAX_REFUSAL_DETAIL`] bytes to the longest prefix within the bound that
    /// ends on a character boundary and accepts the heartbeat, so a long detail never
    /// costs the beat's results, held list or the refusal code. [`ExclusiveRefusal::validate`]
    /// does not cut: it refuses a detail over the bound, a sender's own check. An empty
    /// detail is accepted without the text check; a non-empty one holds no control or
    /// format character. The scheduler never parses it.
    #[serde(default, deserialize_with = "cut_detail")]
    pub detail: String,
}

impl ExclusiveRefusal {
    /// Checks the lease id and the detail.
    pub fn validate(&self) -> Result<(), ValidationError> {
        self.check(At::new("exclusive_refused", refusal::INVALID_HEARTBEAT))
    }

    fn check(&self, at: At) -> Result<(), ValidationError> {
        check::ident(at.field("exclusive_refused.lease_id"), &self.lease_id)?;
        if self.detail.is_empty() {
            return Ok(());
        }
        check::text(
            at.field("exclusive_refused.detail"),
            &self.detail,
            limits::MAX_REFUSAL_DETAIL,
        )
    }
}

/// The periodic message, agent to server.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Heartbeat {
    /// The host's id.
    pub host_id: String,
    /// The session epoch from [`crate::Welcome`].
    pub epoch: u64,
    /// The session secret from [`crate::Welcome::session`], the one issued at the hello
    /// that began this epoch. The server refuses a heartbeat without it, or with another,
    /// as `session-mismatch` and changes nothing; the host's certificate is not proof of
    /// a session. A heartbeat body with no `session` decodes as an empty text so the rest
    /// of it can be read, and the server refuses it; [`Heartbeat::validate`] accepts an
    /// empty text for that reason and holds a present one to
    /// [`limits::MAX_SESSION_LEN`] and `[A-Za-z0-9._-]`.
    #[serde(default)]
    pub session: String,
    /// The host's phase.
    pub phase: Phase,
    /// Every run the agent holds, results not yet acknowledged included. It stays on the
    /// wire because every previous release sends and reads it; an agent of this release
    /// always sends it empty and lists its jobs in `jobs`.
    #[serde(default)]
    pub held: Vec<HeldRun>,
    /// Run results the server has not yet acknowledged. It stays on the wire because every
    /// previous release sends and reads it; an agent of this release always sends it empty
    /// and carries each job's result in `jobs`.
    #[serde(default)]
    pub results: Vec<RunResult>,
    /// The taint report, until the server acknowledges it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub taint: Option<Taint>,
    /// The taint the agent has found cleared (its host passed the re-checks, see the agent's
    /// `--taint-recheck-ms`), until the server acknowledges it with `taint_ack`. The server
    /// forgets the taint of the host when it holds this one; a taint it holds that differs
    /// stays. Never sent together with [`Heartbeat::taint`] for the same taint. A server
    /// that does not know the field ignores it and does not acknowledge, so the agent stays
    /// tainted.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub taint_cleared: Option<Taint>,
    /// Whether the agent holds a taint as it sends this beat: its marker's, one it could not
    /// write yet, or one it is reporting cleared, until the server acknowledges the clear
    /// ([`Heartbeat::taint_cleared`]). `Some(false)` is the agent's word that its host holds
    /// none, which the server takes as the end of a taint the agent made; a taint the server
    /// makes itself stays. Absent from an agent from before the field and from a session that
    /// runs no jobs; the server then judges the beat as it did before. A server from before
    /// the field ignores it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tainted: Option<bool>,
    /// The lease id of the exclusive lease the host has finished preparing for; the
    /// scheduler mints the lease token only on seeing it. Not sent together with
    /// [`Heartbeat::exclusive_refused`].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exclusive_ready: Option<String>,
    /// The host's refusal of an exclusive lease. Not sent together with
    /// [`Heartbeat::exclusive_ready`].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exclusive_refused: Option<ExclusiveRefusal>,
    /// What the host measured about itself, when it reports it. Telemetry: a load that is
    /// present but malformed reads as `None` (the receiver cannot tell the two apart), and
    /// [`Heartbeat::validate`] never looks at it; see [`NodeLoad::vet`].
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "crate::load::lenient_load"
    )]
    pub load: Option<NodeLoad>,
    /// The whole GiB of free scratch disk the host offers now (the hello's `disk-gib`,
    /// read again), at most [`limits::MAX_DISK_GIB`]. Absent means unchanged since the last
    /// value the server took (the hello's, to begin with): the agent sends it only when it
    /// differs, and again until a heartbeat that carried it is answered. A server from before
    /// the field ignores it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub disk_gib: Option<u64>,
    /// The mount providers (`--mount-provider`) whose file system the agent finds gone: a
    /// lookup of a directory one answered failed `ENOTCONN`, `EIO` or `ESTALE` beneath its
    /// mount root, and a probe of that root has not answered since. The whole list, replacing
    /// the one the server holds; empty when every provider serves again. A job that names one
    /// of them is placed elsewhere until a list without it. Absent means unchanged since the
    /// last list the server took (none, at a hello): the agent sends a list that names a
    /// provider in every heartbeat, and the empty one until a heartbeat that carried it is
    /// answered. At most
    /// [`limits::MAX_CAPABILITIES`] names, each a provider's name, none twice. A server from
    /// before the field ignores it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub providers_down: Option<Vec<String>>,
    /// Every job the agent holds that a [`Command::JobStart`] started, keyed by job id, each
    /// with its result once it has ended (see [`crate::per_job`]): at most
    /// [`limits::MAX_HELD`], no job id twice. Such a job is never in `held` and its result
    /// never in `results`. Absent means none, and a server from before the field ignores it.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub jobs: Vec<HeldJob>,
    /// The job ids the agent retired on a [`Command::JobStop`] for a job it did not hold,
    /// sent in every heartbeat until a reply's `retired_acks` names them: the answer that
    /// the job is stopped and gone. At most [`limits::MAX_HELD`], none twice. Absent means
    /// none.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub retired_jobs: Vec<String>,
    /// What the agent holds of the host's log credential ([`LogGrantState`]): sent by an
    /// agent that reported [`crate::LOG_UPLOAD_CAPABILITY`], per host, absent otherwise. Not
    /// checked beyond decoding, and a value that does not decode reads as absent, so it never
    /// refuses the heartbeat. A server from before the field ignores it.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "log_sink::lenient"
    )]
    pub log_grant_state: Option<LogGrantState>,
    /// The beat's sequence in its session: the agent raises it for every heartbeat it sends,
    /// a retry of an unanswered one included, and starts it again at 1 after each welcome. A
    /// server applies a beat of the session only when its sequence is newer than the newest it
    /// applied, so a beat that reaches it late, after a newer one, changes nothing and is
    /// answered from what the server holds. Absent from an agent that predates the field: the
    /// server then applies beats in the order they reach it, and frees a container such an
    /// agent confirmed gone only once two applied beats in a row leave it out. A server from
    /// before the field ignores it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub seq: Option<u64>,
    /// The host's swap size, in bytes, as the agent reads it now (the hello's
    /// [`crate::Hello::swap_bytes`], read again: `SwapTotal` of `/proc/meminfo`), at most
    /// [`limits::MAX_MEMORY_BYTES`]. Absent means what the session's hello said: the agent sends
    /// it in every heartbeat of a session whose hello said otherwise, so a swap set up after the
    /// agent started reaches whichever server takes the next beat without a new hello, which
    /// writes it over the host's claim ([`swap_claim`]). A server from before the field ignores
    /// it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub swap_bytes: Option<u64>,
    /// Whether zswap is on, as the agent reads it now (the hello's [`crate::Hello::zswap`], read
    /// again). Absent means what the session's hello said, sent as [`Heartbeat::swap_bytes`] is.
    /// A server from before the field ignores it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub zswap: Option<bool>,
}

/// The claim a host whose last claim was `claim` has after a heartbeat that reported the swap
/// facts `swap_bytes` and `zswap` ([`Heartbeat::swap_bytes`], [`Heartbeat::zswap`]): `claim` with
/// each fact reported written over it as [`crate::Hello::to_shape`] writes a hello's
/// (`swap-bytes` its value in bytes, `zswap` `true` when on and absent when off), when that
/// changes it; `None` when the beat reported neither, or only what `claim` already says.
#[must_use]
pub fn swap_claim(claim: &Shape, swap_bytes: Option<u64>, zswap: Option<bool>) -> Option<Shape> {
    let mut capabilities = claim.capabilities().clone();
    if let Some(swap) = swap_bytes {
        capabilities.insert(SWAP_BYTES_KEY.to_owned(), swap.to_string());
    }
    match zswap {
        Some(true) => {
            capabilities.insert(ZSWAP_KEY.to_owned(), "true".to_owned());
        }
        Some(false) => {
            capabilities.remove(ZSWAP_KEY);
        }
        None => {}
    }
    let changed = capabilities != *claim.capabilities();
    changed.then(|| Shape::new(claim.resources().clone(), capabilities))
}

/// The server's verdict on a [`RunResult`] (and, in a [`JobResultAck`], on a job's result).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "SCREAMING_SNAKE_CASE")]
pub enum Ack {
    /// The result was recorded.
    Accepted,
    /// The result was recorded earlier.
    Duplicate,
    /// The allocation has moved on, or the server holds no record of the job; the result is
    /// dropped either way. The two are not told apart.
    Stale,
    /// The result does not match the allocation it names (another host's, or another job's).
    Mismatch,
    /// A verdict this version does not know. The agent keeps the result and resends it.
    #[serde(other)]
    Unknown,
}

/// The server's acknowledgement of one run result; the agent then drops it. A server of
/// this release sends none.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ResultAck {
    /// The run the result was for.
    pub run_id: String,
    /// The verdict.
    pub ack: Ack,
}

/// The answer to a [`Heartbeat`]. Every field may be left out, so a server that does
/// not yet send one is still understood.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct HeartbeatReply {
    /// What the agent is to do now.
    #[serde(default, deserialize_with = "commands_or_unknown")]
    pub commands: Vec<Command>,
    /// The run results the server has dealt with. It stays on the wire because every
    /// previous release sends and reads it; a server of this release always sends it empty.
    #[serde(default)]
    pub result_acks: Vec<ResultAck>,
    /// Whether the taint report was recorded; the agent then stops sending it.
    #[serde(default)]
    pub taint_ack: bool,
    /// Whether the cleared taint ([`Heartbeat::taint_cleared`]) was recorded; the agent then
    /// ends its taint and stops sending the clear. A separate flag from `taint_ack`, so that
    /// the acknowledgement of a taint report that was in flight when the agent began to clear
    /// it cannot end the taint before the server has heard of the clear. Absent means false.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub taint_cleared_ack: bool,
    /// The taint the server holds for the host once it has taken this heartbeat. Absent when
    /// it holds none, and from a server from before the field: the agent cannot tell those
    /// two apart. Informational: the agent shows it and never acts on it otherwise. It is
    /// held to the bounds of a heartbeat's taint ([`Heartbeat::taint`]) and the verdict is
    /// [`ReplyCheck::host_taint`]; an agent uses the field only when that is `Ok`. An agent
    /// from before the field ignores it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub host_taint: Option<Taint>,
    /// The lease id of an exclusive lease granted to this host: the agent is to prepare
    /// for it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exclusive: Option<String>,
    /// The job results the server has dealt with, by job id; the agent then drops each
    /// one whose verdict it knows. Absent means none.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub job_acks: Vec<JobResultAck>,
    /// The ids of the heartbeat's `retired_jobs` the server has recorded; the agent then
    /// stops listing them. Absent means none.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub retired_acks: Vec<String>,
    /// The ids of the heartbeat's `jobs` the server holds no record of for this host: no
    /// placement of the job on it, no end, no cancel and no ended attempt there. The server does not stop
    /// them for that (a server that came up on an empty or older table would otherwise stop
    /// every job of the farm); it keeps them as orphans of the host and places nothing more
    /// on it while it lists them. The agent keeps them running and tells its operator. At
    /// most [`limits::MAX_HELD`] good job ids, none twice ([`ReplyCheck::unknown_jobs`]).
    /// Absent means none, and from a server from before the field; an agent from before it
    /// ignores it.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub unknown_jobs: Vec<String>,
    /// The host's log credential ([`LogGrant`]), one for every job on the host, sent only to
    /// an agent that reported [`crate::LOG_UPLOAD_CAPABILITY`] and resent until the agent's
    /// `log_grant_state` names it; absent when there is nothing to send. A value that does not
    /// decode reads as absent, and a bad one is reported in [`ReplyCheck::log_grant`]: the
    /// agent ignores it and acts on the rest of the reply. An agent from before the field
    /// ignores it.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "log_sink::lenient"
    )]
    pub log_grant: Option<LogGrant>,
    /// Whether the agent is to send its next heartbeat at once instead of after the interval
    /// ([`crate::HELD_BEAT_CAPABILITY`]): the server says it for a reply that carries no
    /// command, whether it held the reply open until its hold ran out or did not hold it, so
    /// that a heartbeat is nearly always waiting at the server. The agent acts on the rest of
    /// the reply either way. Sent
    /// only to an agent that reported the capability; absent means false, and an agent from
    /// before the field ignores it.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub beat_now: bool,
}

impl HeldRun {
    /// Checks the run id.
    pub fn validate(&self) -> Result<(), ValidationError> {
        self.check(At::new("held", refusal::INVALID_HEARTBEAT))
    }

    fn check(&self, at: At) -> Result<(), ValidationError> {
        check::ident(at.field("held.run_id"), &self.run_id)
    }
}

/// The held list of a hello or heartbeat: at most [`limits::MAX_HELD`] entries, each with
/// a good run id, no run id twice.
pub(crate) fn check_held(at: At, held: &[HeldRun]) -> Result<(), ValidationError> {
    check::count(at, held.len(), limits::MAX_HELD)?;
    for run in held {
        run.check(at)?;
    }
    check::distinct(at, held.iter().map(|run| run.run_id.as_str()))
}

impl RunResult {
    /// Checks the ids, the detail text, and that the exit status agrees with the outcome:
    /// a success exits with 0, a failure does not.
    pub fn validate(&self) -> Result<(), ValidationError> {
        self.check(At::new("results", refusal::INVALID_HEARTBEAT))
    }

    fn check(&self, at: At) -> Result<(), ValidationError> {
        check::ident(at.field("results.run_id"), &self.run_id)?;
        check::ident(at.field("results.lease_id"), &self.lease_id)?;
        let detail = at.field("results.detail");
        check::opt_text(detail, self.detail.as_ref(), limits::MAX_DETAIL_LEN)?;
        if let Some(tail) = &self.log_tail {
            // Free text, so only its length is checked (a log holds newlines and escapes).
            let streams = [
                (at.field("results.log_tail.stdout"), &tail.stdout),
                (at.field("results.log_tail.stderr"), &tail.stderr),
            ];
            for (field, text) in streams {
                if text.len() > limits::MAX_LOG_STREAM_LEN {
                    return Err(field.fail(Rule::TooLong));
                }
            }
        }
        match (self.outcome, self.exit_code) {
            (Outcome::Succeeded, Some(code)) if code != 0 => {
                Err(at.field("results.exit_code").fail(Rule::Inconsistent))
            }
            (Outcome::Failed | Outcome::FailedToStart, Some(0)) => {
                Err(at.field("results.exit_code").fail(Rule::Inconsistent))
            }
            _ => Ok(()),
        }
    }
}

impl Taint {
    /// Checks the reason, the run id and the check name.
    pub fn validate(&self) -> Result<(), ValidationError> {
        self.check(At::new("taint", refusal::INVALID_HEARTBEAT))
    }

    fn check(&self, at: At) -> Result<(), ValidationError> {
        check::text(
            at.field("taint.reason"),
            &self.reason,
            limits::MAX_TAINT_TEXT_LEN,
        )?;
        check::opt_ident(at.field("taint.run_id"), self.run_id.as_ref())?;
        check::opt_text(
            at.field("taint.check"),
            self.check.as_ref(),
            limits::MAX_TAINT_TEXT_LEN,
        )
    }
}

/// Every field but `session`, which prints as `".."`: the secret never reaches a log or a
/// panic message.
impl fmt::Debug for Heartbeat {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Heartbeat")
            .field("host_id", &self.host_id)
            .field("epoch", &self.epoch)
            .field("session", &"..")
            .field("phase", &self.phase)
            .field("held", &self.held)
            .field("results", &self.results)
            .field("taint", &self.taint)
            .field("taint_cleared", &self.taint_cleared)
            .field("tainted", &self.tainted)
            .field("exclusive_ready", &self.exclusive_ready)
            .field("exclusive_refused", &self.exclusive_refused)
            .field("load", &self.load)
            .field("disk_gib", &self.disk_gib)
            .field("providers_down", &self.providers_down)
            .field("jobs", &self.jobs)
            .field("retired_jobs", &self.retired_jobs)
            .field("log_grant_state", &self.log_grant_state)
            .field("swap_bytes", &self.swap_bytes)
            .field("zswap", &self.zswap)
            .finish()
    }
}

impl Heartbeat {
    /// Checks the heartbeat against every bound of [`crate::limits`]: the host id, the
    /// held runs and results (no run id twice in either), the jobs and the retired job ids
    /// (no job id twice in either) and the taint and the cleared taint. It reads no
    /// state: whether the epoch is current and whether the host is known is the
    /// server's. The server calls it on every heartbeat before it acts on one.
    pub fn validate(&self) -> Result<(), ValidationError> {
        let at = At::new("heartbeat", refusal::INVALID_HEARTBEAT);
        crate::hello::check_host_id(at.field("host_id"), &self.host_id)?;
        if !self.session.is_empty() {
            check::session(at.field("session"), &self.session)?;
        }
        check_held(at.field("held"), &self.held)?;
        let results = at.field("results");
        check::count(results, self.results.len(), limits::MAX_RESULTS)?;
        for result in &self.results {
            result.check(at)?;
        }
        check::distinct(
            results,
            self.results.iter().map(|result| result.run_id.as_str()),
        )?;
        if let Some(taint) = &self.taint {
            taint.check(at)?;
        }
        if let Some(taint) = &self.taint_cleared {
            taint.check(at)?;
        }
        if let Some(gib) = self.disk_gib {
            check::range(at.field("disk_gib"), gib, 0, limits::MAX_DISK_GIB)?;
        }
        if let Some(swap) = self.swap_bytes {
            check::range(at.field("swap_bytes"), swap, 0, limits::MAX_MEMORY_BYTES)?;
        }
        if let Some(down) = &self.providers_down {
            check_providers_down(at.field("providers_down"), down)?;
        }
        per_job::check_jobs(at, &self.jobs)?;
        per_job::check_ids(at.field("retired_jobs"), &self.retired_jobs)?;
        self.check_exclusive(at)
    }

    /// The lease id of a ready or refused report, and that the two are not both sent.
    fn check_exclusive(&self, at: At) -> Result<(), ValidationError> {
        check::opt_ident(at.field("exclusive_ready"), self.exclusive_ready.as_ref())?;
        if let Some(refused) = &self.exclusive_refused {
            refused.check(at)?;
            if self.exclusive_ready.is_some() {
                return Err(at.field("exclusive_refused").fail(Rule::Inconsistent));
            }
        }
        Ok(())
    }
}

/// The providers of [`Heartbeat::providers_down`]: at most [`limits::MAX_CAPABILITIES`], each
/// a provider's name ([`crate::is_provider_name`]), none twice.
fn check_providers_down(at: At, down: &[String]) -> Result<(), ValidationError> {
    check::count(at, down.len(), limits::MAX_CAPABILITIES)?;
    if !down.iter().all(|name| crate::is_provider_name(name)) {
        return Err(at.fail(Rule::BadChars));
    }
    check::distinct(at, down.iter().map(String::as_str))
}

impl ResultAck {
    /// Checks the run id.
    pub fn validate(&self) -> Result<(), ValidationError> {
        self.check(At::new("result_acks", refusal::INVALID_REPLY))
    }

    fn check(&self, at: At) -> Result<(), ValidationError> {
        check::ident(at.field("result_acks.run_id"), &self.run_id)
    }
}

/// One command of a reply that failed validation, and why.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RefusedCommand {
    /// Where the command sits in [`HeartbeatReply::commands`].
    pub index: usize,
    /// The rule it broke; [`ValidationError::code`] is the refusal code for it.
    pub error: ValidationError,
}

/// What [`HeartbeatReply::validate`] found, command by command.
///
/// **The agent acts on every command in `commands`, and on every `JobStop` among them even
/// when a `JobStart` of the same reply is in `refused`.** One bad command never costs the
/// commands beside it: a stop is retained intent the server resends only until the job
/// leaves the agent's listing, and a reply with a start the agent cannot accept (an
/// over-long image, or one cap a newer server has raised) must still stop the job the stop
/// names.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReplyCheck<'a> {
    /// The commands that passed, in the order the reply lists them. An unknown command
    /// passes and is in here; the agent skips it.
    pub commands: Vec<&'a Command>,
    /// The commands that did not pass: refused one by one, never acted on.
    pub refused: Vec<RefusedCommand>,
    /// Whether `result_acks` is acceptable (at most [`limits::MAX_RESULTS`], each with a good
    /// run id, none twice). A server of this release sends none; an older server's are
    /// still checked. When this is an error the agent ignores `result_acks` and still acts
    /// on `commands`.
    pub acks: Result<(), ValidationError>,
    /// Whether the lease id of `exclusive` is acceptable. When this is an error the agent
    /// does not prepare and still acts on `commands`.
    pub exclusive: Result<(), ValidationError>,
    /// Whether `job_acks` is acceptable (at most [`limits::MAX_RESULTS`], each with a good
    /// job id, none twice). When this is an error the agent ignores `job_acks` and still
    /// acts on `commands`.
    pub job_acks: Result<(), ValidationError>,
    /// Whether `retired_acks` is acceptable (at most [`limits::MAX_HELD`] good job ids,
    /// none twice). When this is an error the agent ignores `retired_acks` and still acts
    /// on `commands`.
    pub retired_acks: Result<(), ValidationError>,
    /// Whether `unknown_jobs` is acceptable (at most [`limits::MAX_HELD`] good job ids,
    /// none twice). When this is an error the agent ignores `unknown_jobs` and still acts on
    /// `commands`.
    pub unknown_jobs: Result<(), ValidationError>,
    /// Whether `log_grant` is acceptable: `Ok` when there is none, and an error with
    /// [`refusal::INVALID_LOG_CREDENTIAL`] naming the field when a field is empty, over its
    /// cap ([`limits::MAX_LOG_CREDENTIAL_FIELD`], [`limits::MAX_LOG_SESSION_TOKEN`]) or holds a
    /// byte other than printable ASCII, or the expiry is zero. When this is an error the
    /// agent ignores `log_grant` and still acts on `commands` and the acknowledgements.
    pub log_grant: Result<(), ValidationError>,
    /// Whether `host_taint` is acceptable: `Ok` when there is none, and otherwise held to the
    /// bounds of a heartbeat's taint (a reason of 1 to [`limits::MAX_TAINT_TEXT_LEN`] bytes
    /// with no control character, a good run id, a check name within the same cap). The
    /// error is under [`refusal::INVALID_REPLY`] and names the field of the taint that
    /// failed, such as `taint.reason`. When this is an error the agent ignores `host_taint`
    /// and still acts on `commands` and the acknowledgements.
    pub host_taint: Result<(), ValidationError>,
}

impl HeartbeatReply {
    /// Checks the reply the way the agent must before it acts on it.
    ///
    /// Every command is checked on its own ([`Command::validate`]); a job start that names a
    /// job id or a GPU index an earlier accepted job start of the reply already names is
    /// refused too, and so is every command at an index of [`limits::MAX_COMMANDS`] or
    /// more (the first [`limits::MAX_COMMANDS`] are still read, so a `JobStop` early in a
    /// reply from a server with a higher cap is not lost). See [`ReplyCheck`] for what
    /// the agent does with the answer.
    pub fn validate(&self) -> ReplyCheck<'_> {
        let at = At::new("reply", refusal::INVALID_REPLY);
        let mut taken = Taken::default();
        let mut commands = Vec::new();
        let mut refused = Vec::new();
        for (index, command) in self.commands.iter().enumerate() {
            let checked = if index < limits::MAX_COMMANDS {
                taken.admit(at.field("commands"), command)
            } else {
                Err(at.field("commands").fail(Rule::TooMany))
            };
            match checked {
                Ok(()) => commands.push(command),
                Err(error) => refused.push(RefusedCommand { index, error }),
            }
        }
        ReplyCheck {
            commands,
            refused,
            acks: self.check_acks(at),
            exclusive: check::opt_ident(at.field("exclusive"), self.exclusive.as_ref()),
            job_acks: per_job::check_job_acks(at, &self.job_acks),
            retired_acks: per_job::check_ids(at.field("retired_acks"), &self.retired_acks),
            unknown_jobs: per_job::check_ids(at.field("unknown_jobs"), &self.unknown_jobs),
            log_grant: self.log_grant.as_ref().map_or(Ok(()), |grant| {
                grant.check(At::new("log_grant", refusal::INVALID_LOG_CREDENTIAL))
            }),
            host_taint: self.host_taint.as_ref().map_or(Ok(()), |taint| {
                taint.check(At::new("host_taint", refusal::INVALID_REPLY))
            }),
        }
    }

    fn check_acks(&self, at: At) -> Result<(), ValidationError> {
        check::count(
            at.field("result_acks"),
            self.result_acks.len(),
            limits::MAX_RESULTS,
        )?;
        for ack in &self.result_acks {
            ack.check(at)?;
        }
        check::distinct(
            at.field("result_acks"),
            self.result_acks.iter().map(|ack| ack.run_id.as_str()),
        )
    }
}

/// The job ids and GPU indices the accepted job starts of a reply name.
#[derive(Default)]
struct Taken<'a> {
    jobs: BTreeSet<&'a str>,
    gpus: BTreeSet<u32>,
}

impl<'a> Taken<'a> {
    /// Checks one command and, when it is a job start, records what it names.
    fn admit(&mut self, at: At, command: &'a Command) -> Result<(), ValidationError> {
        command.validate()?;
        let Command::JobStart(spec) = command else {
            return Ok(());
        };
        let gpus = &spec.booked.gpu_indices;
        let gpu_taken = gpus.iter().any(|gpu| self.gpus.contains(gpu));
        if gpu_taken || !self.jobs.insert(spec.job_id.as_str()) {
            return Err(at.fail(Rule::Duplicate));
        }
        self.gpus.extend(gpus.iter().copied());
        Ok(())
    }
}

/// Decodes a refusal detail, cutting it to the longest prefix within
/// [`limits::MAX_REFUSAL_DETAIL`] bytes that ends on a character boundary, so a long
/// detail is shortened instead of failing the heartbeat.
fn cut_detail<'de, D>(deserializer: D) -> Result<String, D::Error>
where
    D: Deserializer<'de>,
{
    let mut text = String::deserialize(deserializer)?;
    if text.len() > limits::MAX_REFUSAL_DETAIL {
        let mut end = limits::MAX_REFUSAL_DETAIL;
        while !text.is_char_boundary(end) {
            end -= 1;
        }
        text.truncate(end);
    }
    Ok(text)
}

/// Decodes the commands one by one. A command that does not decode (a kind this version
/// does not know, or a start whose isolation it cannot classify) reads as
/// [`Command::Unknown`], so the commands around it still arrive and the agent never runs
/// the one it cannot classify. Each command is decoded as soon as it is read, so the
/// decode holds one generic tree at a time and not one for every command of the list.
fn commands_or_unknown<'de, D>(deserializer: D) -> Result<Vec<Command>, D::Error>
where
    D: Deserializer<'de>,
{
    struct Commands;

    impl<'de> Visitor<'de> for Commands {
        type Value = Vec<Command>;

        fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str("a list of commands")
        }

        fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
            let mut commands = Vec::new();
            while let Some(item) = seq.next_element::<Value>()? {
                commands.push(Command::deserialize(item).unwrap_or(Command::Unknown));
            }
            Ok(commands)
        }
    }

    deserializer.deserialize_seq(Commands)
}
