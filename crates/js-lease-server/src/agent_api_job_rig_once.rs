//! The jobs of a rig that the farm does not run again: a job under a retry policy of one
//! attempt, the opt-out of the server's requeue of a job it loses or whose start fails for the
//! host's cause, for the tests of how such a loss or failure ends a job.

use js_jobs::{JobId, JobSpec};
use js_types::RetryPolicy;

use super::{BOOKED, Rig, placed, spec};

/// [`spec`] under a retry policy of one attempt, the opt-out of the farm's requeue: the server
/// does not run such a job again when its host is lost or its start fails for the host's cause,
/// so the job ends, which is what a test of how a loss or a start failure ends a job needs.
pub(crate) fn spec_once() -> JobSpec {
    JobSpec {
        retry: Some(RetryPolicy {
            max_attempts: 1,
            initial_backoff: None,
            max_backoff: None,
        }),
        ..spec()
    }
}

impl Rig {
    /// [`Rig::place`] for a job of [`spec_once`], which a loss or a start failure of the host's
    /// cause ends instead of requeueing.
    pub(crate) fn place_once(&self, id: &str, host: &str) -> JobId {
        placed(&self.jobs, id, host, spec_once(), BOOKED).0.id
    }
}
