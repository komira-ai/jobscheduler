//! The plain answers of the runtime seam: why a runtime refuses a native body, the ticket and
//! the states of the calls that wait (the preparing of an image, of a file system, the create
//! and the removal of a container) and what a removal committed. They are re-exported from
//! `runtime` and from the [lifecycle](super), where their users find them.

use super::runtime::{RunHandle, RuntimeError};

/// Why a runtime will not run a native body: the wire code the start is answered with and
/// the text that stays on the host.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NativeRefusal {
    /// A refusal code of the wire ([`refusal`](js_agent_wire::refusal)).
    pub code: &'static str,
    /// What is wrong, for the log.
    pub why: String,
}

/// Names one fetch of an image, so that every run that waited on it hears how it ended
/// (see [`Runtime::prepare`](super::Runtime::prepare)).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Ticket(pub u64);

/// Whether the image of a run is on the host, as [`Runtime::prepare`](super::Runtime::prepare) finds it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Prepared {
    /// The image is here: the container can be created without a pull.
    Ready,
    /// The image is being fetched by the fetch the ticket names; ask again at the next
    /// step, naming it.
    Pending(Ticket),
    /// The image could not be had. The reason stays on the host.
    Failed(RuntimeError),
}

/// How a runtime's preparation of a start's file system stands ([`Runtime::resolve_fs`](super::Runtime::resolve_fs),
/// [`Runtime::assemble_fs`](super::Runtime::assemble_fs)).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FsPrepared {
    /// Done.
    Ready,
    /// Under way off the lifecycle's worker: ask again at the next step.
    Pending,
    /// Refused for what the start named on this host's data, with the wire code
    /// (`input-unavailable`, `input-not-allowed`, `invalid-mount`) and why.
    Refused(NativeRefusal),
    /// A call of the runtime failed: the host's, not the start's.
    Failed(RuntimeError),
}

/// How the create of a container the lifecycle asked for stands ([`Runtime::begin_create`](super::Runtime::begin_create),
/// [`Runtime::poll_create`](super::Runtime::poll_create)).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Created {
    /// Done: the container runs, or the create failed and left nothing behind.
    Done(Result<RunHandle, RuntimeError>),
    /// Under way off the lifecycle's worker: ask again at the next step.
    Pending,
}

/// How the removal of a container the lifecycle asked for stands ([`Runtime::removing`](super::Runtime::removing)).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Removal {
    /// Done: the container and everything its run made are gone, or the removal failed and
    /// the runtime still holds the container, for a later removal.
    Done(Result<(), RuntimeError>),
    /// Under way off the lifecycle's worker: ask again at the next step.
    Pending,
}

/// What the removal of a native Mac run committed of its collected outputs to tierstore's
/// put ingest ([`Runtime::outputs_report`](super::Runtime::outputs_report)): the object's key, the SHA-256 its bytes have,
/// and how many there are. The lifecycle keeps it as the finding `outputs-committed`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OutputsReport {
    /// The object's key, `cas/b/<build>/<nonce>/pack`.
    pub key: String,
    /// The SHA-256 of its bytes, in lowercase hex, as the commit declared it.
    pub sha256: String,
    /// How many bytes it holds.
    pub bytes: u64,
}

impl OutputsReport {
    /// The text of the finding: a JSON object with the fields `key`, `sha256` and `bytes`.
    pub(crate) fn note(&self) -> String {
        serde_json::json!({
            "key": self.key,
            "sha256": self.sha256,
            "bytes": self.bytes,
        })
        .to_string()
    }
}
