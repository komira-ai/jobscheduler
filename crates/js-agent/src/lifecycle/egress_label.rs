//! The run label that carries a start's egress class to the runtime, which
//! [`super::runtime::label`] holds beside the other labels.

/// The egress class of a run that asked for one ([`EGRESS_TARGET`], from the start's
/// `egress_class`), which the `crun` runtime wires the run's network by at the level
/// `allow-list`; absent on a run of no class and on a container an earlier agent made.
pub const EGRESS_CLASS: &str = "jobscheduler.dev/egress-class";
/// The value of [`EGRESS_CLASS`] on a run of the class `target`.
pub const EGRESS_TARGET: &str = "target";
