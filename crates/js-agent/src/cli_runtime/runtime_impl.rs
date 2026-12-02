//! The [`Runtime`] of the command line: each call goes to the `CliRuntime` method that makes
//! it (`mod.rs`), and a stop of several containers to one `stop` call (`stop_all.rs`).

use std::path::PathBuf;
use std::time::Duration;

use js_agent_wire::LogTail;

use super::CliRuntime;
use crate::lifecycle::{Found, RunHandle, RunSpec, Runtime, RuntimeError, Status};

impl Runtime for CliRuntime {
    fn create_and_start(&mut self, spec: &RunSpec) -> Result<RunHandle, RuntimeError> {
        self.launch(spec).map_err(RuntimeError::from)
    }

    fn poll(&mut self, id: &RunHandle) -> Result<Status, RuntimeError> {
        self.status(id).map_err(RuntimeError::from)
    }

    fn stop(&mut self, id: &RunHandle, grace: Duration) -> Result<(), RuntimeError> {
        self.halt(id, grace).map_err(RuntimeError::from)
    }

    /// One `stop` call for every container, so they share the one grace (`stop_all.rs`).
    fn stop_all(&mut self, ids: &[RunHandle], grace: Duration) -> Vec<Result<(), RuntimeError>> {
        let answers = self.halt_all(ids, grace);
        answers
            .into_iter()
            .map(|answer| answer.map_err(RuntimeError::from))
            .collect()
    }

    fn remove(&mut self, id: &RunHandle) -> Result<(), RuntimeError> {
        self.delete(id).map_err(RuntimeError::from)
    }

    fn list_labelled(&mut self) -> Result<Vec<Found>, RuntimeError> {
        self.listing().map_err(RuntimeError::from)
    }

    fn list_ids(&mut self) -> Result<Vec<RunHandle>, RuntimeError> {
        let ids = self.listed().map_err(RuntimeError::from)?;
        Ok(ids.into_iter().map(RunHandle).collect())
    }

    fn supports_gpus(&self) -> bool {
        self.gpus
    }

    fn log_tail(&mut self, id: &RunHandle) -> Result<Option<LogTail>, RuntimeError> {
        self.read_logs(id).map_err(RuntimeError::from)
    }

    fn cgroup(&mut self, id: &RunHandle) -> Option<PathBuf> {
        self.cgroup_of(id)
    }
}
