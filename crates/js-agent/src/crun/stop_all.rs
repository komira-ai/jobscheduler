//! Stopping several containers together ([`Runtime::stop_all`](crate::lifecycle::Runtime::stop_all)):
//! the stop of a silent host's jobs, which must all be gone before the server ends them, so
//! their stop graces must not add up.
//!
//! The same steps as the stop of one container (`CrunRuntime::stop`), each made for all at
//! once: SIGTERM to every container that runs; one wait of `grace` for all of them to end;
//! the lease cgroup of each that is still there killed; one wait of the kill wait for those.
//! A container that is gone, not started or ended already is a success at once. One that the
//! kill could not be written for, or that outlives the kill wait, is an error of its own: the
//! others' answers are not touched.

use std::time::Duration;

use js_contain::cgroup::LeaseCgroup;
use js_contain::oci::Supervised;

use super::{CrunRuntime, Run, State};
use crate::lifecycle::{RunHandle, RuntimeError};

/// A container that runs and is to be stopped.
struct Live<'a> {
    /// Its place in the ids asked for, where its answer goes.
    at: usize,
    /// The container's name.
    name: &'a str,
    run: &'a mut Supervised,
    cgroup: &'a LeaseCgroup,
}

impl CrunRuntime {
    /// Stops the containers `ids` together (see the module); one answer for each id.
    pub(super) fn stop_together(
        &mut self,
        ids: &[RunHandle],
        grace: Duration,
    ) -> Vec<Result<(), RuntimeError>> {
        let (rt, oci) = (&self.rt, &self.oci);
        let (call_limit, kill_wait) = (self.hooks.call_limit, self.hooks.kill_wait);
        let mut answers: Vec<Result<(), RuntimeError>> = ids.iter().map(|_| Ok(())).collect();
        let mut live: Vec<Live<'_>> = self
            .runs
            .iter_mut()
            .filter_map(|(name, held)| {
                let at = ids.iter().position(|id| id.0 == *name)?;
                let Run {
                    state: State::Running { run, .. },
                    cgroup,
                    spec,
                    ..
                } = held
                else {
                    return None;
                };
                run.try_end().is_none().then_some(Live {
                    at,
                    name: &spec.name,
                    run,
                    cgroup,
                })
            })
            .collect();
        // A `crun kill` that does not answer within the call limit is dropped, which kills
        // it, and one that fails is no failure of the stop: the kill below does the rest.
        for one in &live {
            let _ = rt.block_on(async {
                tokio::time::timeout(call_limit, oci.terminate(one.name)).await
            });
        }
        // One grace for all: the waits are in turn, under one limit.
        let _ = rt.block_on(async {
            tokio::time::timeout(grace, async {
                for one in &mut live {
                    one.run.wait().await;
                }
            })
            .await
        });
        let mut killed = Vec::new();
        for one in live.into_iter().filter(|one| one.run.try_end().is_none()) {
            match one.cgroup.kill() {
                Ok(()) => killed.push(one),
                Err(why) => {
                    let why = format!("kill the lease's cgroup: {why}");
                    answers[one.at] = Err(RuntimeError::new(why));
                }
            }
        }
        let _ = rt.block_on(async {
            tokio::time::timeout(kill_wait, async {
                for one in &mut killed {
                    one.run.wait().await;
                }
            })
            .await
        });
        for one in killed.iter().filter(|one| one.run.try_end().is_none()) {
            let why = format!("{} still runs after its kill", one.name);
            answers[one.at] = Err(RuntimeError::new(why));
        }
        answers
    }
}
