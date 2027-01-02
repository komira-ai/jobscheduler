//! The placement replay: recorded runs placed again through the placer's own engine, measured in
//! both directions, and held to a baseline (`docs/design/placement-replay.md`).

pub(crate) mod by_job;
pub(crate) mod costs;
pub(crate) mod gate;
pub(crate) mod measure;
pub(crate) mod recorded;
pub(crate) mod replay;
pub(crate) mod watch;
