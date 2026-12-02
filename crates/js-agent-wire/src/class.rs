//! The two classes a job start carries beside its network level and its trees: which
//! allow-list a job at the level `allow-list` reaches ([`EgressClass`]), and whether the client
//! that submitted the job is trusted ([`PrincipalClass`]), which the agent hands to the
//! node-local providers of the job's trees. The server sets both from the client the job's
//! token named; a request never names either.

use serde::{Deserialize, Serialize};

/// The capability an agent reports, with the value `yes`, when it keeps the allow-list of the
/// class `target` apart from the host's (`--egress-target-allow`) and so reads a start's
/// [`crate::JobStartSpec::egress_class`]. An agent that predates the field ignores it and
/// would give a `target` job the host's list, so a server sends a `target` job at the level
/// `allow-list` only to a host that reports it.
pub const EGRESS_TARGET_CAPABILITY: &str = "egress-target";

/// Which allow-list a job at the level `allow-list` reaches, when not the host's. A job at
/// another level reaches what its level gives whatever its class. An unknown value fails to
/// decode (inside a reply, that one start reads as [`crate::Command::Unknown`]), so an agent
/// never runs a job with a list it did not name.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum EgressClass {
    /// A build target's job: the endpoints of the agent's `--egress-target-allow` and its
    /// resolvers, and nothing of the host's `--egress-allow`. With no such flag, nothing.
    Target,
}

/// Whether the client that submitted a job is trusted, as the server's configuration says of
/// it (`[[client]] trusted`). The agent passes it to the providers of the job's trees as the
/// principal class of each source, so a provider can keep what an untrusted job writes apart
/// from what a trusted one writes. An unknown value fails to decode, as for
/// [`EgressClass`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum PrincipalClass {
    /// A client the configuration marks trusted (the trunk and the merge queue).
    Trusted,
    /// Any other client.
    Untrusted,
}
