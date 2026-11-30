//! The JSON object a step writes as the last line of its standard output: js-update-hook's
//! [`Report`](js_update_hook::Report), with the reasons this hook gives ([`Reason`]).

use js_update_hook::ReasonToken;
pub use js_update_hook::{Class, MAX_REASON_LEN, is_reason_token};

/// The machine-readable reasons this hook gives. A closed set, so a token cannot be
/// misspelt or too long; a test checks every one against [`is_reason_token`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Reason {
    /// The step exists on the command line and has no body yet.
    NotImplemented,
    /// The command line was refused.
    BadArgs,
    /// The `--params` file was unreadable or wrong.
    BadParams,
    /// Another step holds the lock of the state directory.
    Locked,
    /// The state directory, the record or the settings are not as the hook requires.
    StateInvalid,
    /// The agent holds a taint a restart does not re-check (anything but a residue of a post-job
    /// check that its pin file does not name): no version can repair it (exit 76).
    Tainted,
    /// A job's post-job checks are owed where no running agent can settle them: on a first
    /// install, or once the update stopped the agent. No version can repair it (exit 76). Before
    /// the stop, a record is a check the running agent has yet to run, and the drain waits for
    /// it (`drain_bound`, exit 75, when the bound passes first).
    OwedCheck,
    /// The staged release is not an agent this hook can run.
    BadArtifact,
    /// The staged agent is not the version, or lacks the runtime, the order names.
    VersionMismatch,
    /// The drain bound passed with a lease still running (exit 75).
    DrainBound,
    /// The lease server could not be reached, or refused the request: exit 1, or exit 75 from
    /// `prepare`, and from `cutover` before its stop, when the server was not reached or ended
    /// the connection before its answer.
    LeaseUnreachable,
    /// `cleanup` before a `verify` succeeded.
    NotVerified,
    /// The cordon's cap leaves nothing to ask for.
    CordonCapReached,
    /// The unit could not be stopped, or did not stop in time.
    StopFailed,
    /// The release link is not where the step needs it (the updater moves it), or cannot be
    /// read.
    LinkFailed,
    /// The unit could not be started, or did not become active in time.
    StartFailed,
    /// A cordon is in force but the record's mark of it was never confirmed: it may lapse
    /// during the stop, and nothing renews it.
    CordonUnconfirmed,
    /// `verify` waited out its bound and no new session of the target said hello.
    NoHello,
    /// A first install has no previous release to restore. No step of this hook ends with it:
    /// `rollback` of a first install stops the agent and succeeds. It stays in the vocabulary
    /// that earlier releases reported, which only grows.
    NoPreviousRelease,
    /// A first install, and the flags file names no host certificate and key, or the files it
    /// names are not there as the agent needs them (exit 75). The name is kept as a shipped
    /// wire value from the time the host's way in was a join token.
    JoinTokenMissing,
    /// The unit changes, and its cgroup still holds a process after the stop.
    UnitNotEmpty,
    /// `drain`'s deadline passed with work on the host: the host was put back (exit 75).
    DrainDeadline,
    /// The hold file of the agent's state root could not be read, written or ended.
    HoldFailed,
    /// A Mac's host setup is not complete and `prepare` could not complete it: the agent's state
    /// root or the scratch root's own volume; or, on any host, a path or user of the host's
    /// neighbours that its flags name and the agent's start would refuse (a mount root, a mount
    /// provider's directory or user, a Mac's trees root or put root) is not there (exit 75).
    HostSetupMissing,
    /// The system refused a call of a Mac's host setup (`EPERM`), which no retry changes: the
    /// path and the error are named (exit 1).
    HostSetupRefused,
}

impl Reason {
    /// Every reason.
    pub const ALL: [Reason; 25] = [
        Reason::NotImplemented,
        Reason::BadArgs,
        Reason::BadParams,
        Reason::Locked,
        Reason::StateInvalid,
        Reason::Tainted,
        Reason::OwedCheck,
        Reason::BadArtifact,
        Reason::VersionMismatch,
        Reason::DrainBound,
        Reason::LeaseUnreachable,
        Reason::NotVerified,
        Reason::CordonCapReached,
        Reason::StopFailed,
        Reason::LinkFailed,
        Reason::StartFailed,
        Reason::CordonUnconfirmed,
        Reason::NoHello,
        Reason::NoPreviousRelease,
        Reason::JoinTokenMissing,
        Reason::UnitNotEmpty,
        Reason::DrainDeadline,
        Reason::HoldFailed,
        Reason::HostSetupMissing,
        Reason::HostSetupRefused,
    ];

    /// The token in the JSON.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Reason::NotImplemented => "not_implemented",
            Reason::BadArgs => "bad_args",
            Reason::BadParams => "bad_params",
            Reason::Locked => "locked",
            Reason::StateInvalid => "state_invalid",
            Reason::Tainted => "tainted",
            Reason::OwedCheck => "owed_check",
            Reason::BadArtifact => "bad_artifact",
            Reason::VersionMismatch => "version_mismatch",
            Reason::DrainBound => "drain_bound",
            Reason::LeaseUnreachable => "lease_unreachable",
            Reason::NotVerified => "not_verified",
            Reason::CordonCapReached => "cordon_cap_reached",
            Reason::StopFailed => "stop_failed",
            Reason::LinkFailed => "link_failed",
            Reason::StartFailed => "start_failed",
            Reason::CordonUnconfirmed => "cordon_unconfirmed",
            Reason::NoHello => "no_hello",
            Reason::NoPreviousRelease => "no_previous_release",
            Reason::JoinTokenMissing => "join_token_missing",
            Reason::UnitNotEmpty => "unit_not_empty",
            Reason::DrainDeadline => "drain_deadline",
            Reason::HoldFailed => "hold_failed",
            Reason::HostSetupMissing => "host_setup_missing",
            Reason::HostSetupRefused => "host_setup_refused",
        }
    }
}

impl ReasonToken for Reason {
    fn as_str(self) -> &'static str {
        Reason::as_str(self)
    }
}

/// What a step tells the updater besides its exit code, with this hook's [`Reason`]s.
pub type Report = js_update_hook::Report<Reason>;
