//! A stop of several containers in one `stop` call: the engine sends each its stop signal and
//! waits for all of them at once, so they share one grace, and kills those still running at
//! its end. Stopping them one call after another would give each its own grace, and the
//! graces would add up (the agent's stop of every job before the server's silence limit
//! counts on one).

use std::time::Duration;

use super::{CliError, CliRuntime, check};
use crate::lifecycle::RunHandle;

impl CliRuntime {
    /// Stops every container of `ids` with one `<bin> stop --time <grace> -- <ids>` call, and
    /// answers for each id, in order. An id that is not a container id is refused and left out
    /// of the call. When the call fails (a container of the list is gone, or the engine
    /// refused), each other container is then stopped alone with no grace, the grace having
    /// been spent on the call: one already stopped or gone is no failure, one that cannot be
    /// stopped is.
    pub(super) fn halt_all(&self, ids: &[RunHandle], grace: Duration) -> Vec<Result<(), CliError>> {
        let mut answers: Vec<Result<(), CliError>> = ids.iter().map(check).collect();
        let named: Vec<&str> = ids
            .iter()
            .zip(&answers)
            .filter(|(_, answer)| answer.is_ok())
            .map(|(id, _)| id.0.as_str())
            .collect();
        if named.is_empty() {
            return answers;
        }
        let secs = grace.as_secs() + u64::from(grace.subsec_nanos() > 0);
        let secs = secs.to_string();
        let mut args = vec!["stop", "--time", secs.as_str(), "--"];
        args.extend(named);
        if self.call("stop", &args).is_err() {
            for (id, answer) in ids.iter().zip(answers.iter_mut()) {
                if answer.is_ok() {
                    *answer = self.halt(id, Duration::ZERO);
                }
            }
        }
        answers
    }
}
