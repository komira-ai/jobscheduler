//! A run after its start: polling it, stopping it, and removing it.
//!
//! - **Poll.** The supervisor's exit record says how the job ended
//!   ([`Supervised::try_exit`](crate::mac_supervisor::Supervised::try_exit), which reads the
//!   supervisor's own status when it wrote none): an exit code is the run's, a signal is
//!   128 and the signal. A supervisor that ended with no word of the job, or that cannot be
//!   asked, leaves the run gone. Once a stop's grace has passed and the job is still
//!   running, the poll sweeps the run's processes ([`end::end_processes`]: by the job's audit
//!   session and the account's uid, the supervisor among them), and so does every later poll
//!   until a sweep leaves none; only then is the end read, so a job the sweep ended reads as
//!   its killed supervisor's status (128 and 9). A job that ended within the grace is not
//!   swept by the poll: what it left is the removal's. A poll that finds the job running
//!   samples the usage of the account's processes ([`crate::mac_usage`]); the poll that reads
//!   the end keeps what the exit record says the supervisor's wait of the job found, and ends
//!   the run's series there. The first sample whose processes held more open files together
//!   than the run's share of the host's table is kept, and the lifecycle stops the run for it
//!   ([`crate::mac_usage::open_files`]).
//! - **Stop.** `SIGTERM` to the job's process group, so a job may flush (nothing for a run
//!   that has ended: its job is reaped, and its pid may be another's), and the grace's end
//!   noted; a second stop changes neither. The lifecycle owns the wall limit and calls the
//!   stop.
//! - **Removal**, in this order: the run's processes are swept (whether or not the job has
//!   ended: a process it detached may still write into its folder), every file system mounted
//!   at or below `exec/` unmounted (a run that asked for `local_mounts` may have left some; a
//!   mount hides what is under its mount point, so this comes before the outputs are read, and
//!   a failure is logged and goes no further: the retirement unmounts below the home again and
//!   holds the account if one stays), its declared outputs copied
//!   out of `exec/` into its scratch directory (once: a removal that is tried again does not
//!   copy them again), its account retired (every process of the uid killed, the record and
//!   the home deleted, the per-user folder emptied, all shown gone) and its lease marked done.
//!   Between the copy and the retirement, a run with a put target commits its output to the
//!   put ingest, once (`native/put.rs`).
//!   A sweep that is not clean does not stop the removal: the retirement kills the uid again,
//!   and holds the account if a process still stays. An account the pool holds fails the
//!   removal (the run is kept, so a later removal sweeps and tries the retirement again);
//!   outputs that could not be copied, or a commit that failed, fail it only as
//!   [`RuntimeError::outputs`](crate::lifecycle::RuntimeError::outputs), after everything else
//!   is done. The lifecycle has it done off its worker, on the removal's own thread
//!   (`native/removing.rs`).

use std::time::Duration;

use rustix::process::Signal;

use super::run::{Job, exit_of};
use super::{NativeRuntime, end, logs};
use crate::lifecycle::{RunHandle, Status};
use crate::mac_sweep::ProcessTable;
use crate::mac_usage::ProcessUsage;
use crate::mac_usage::open_files::{charge_of, over_share};

impl NativeRuntime {
    /// How the run `id` is now. A run still running has its processes sampled
    /// ([`sample`]); the poll that sees its end ends its series there.
    pub(super) fn poll_run(&mut self, id: &RunHandle) -> Status {
        let now = (self.now_ms)();
        let mono = (self.mono_us)();
        let Some(run) = self.runs.get_mut(&id.0) else {
            return Status::Gone;
        };
        if run.ended.is_none() {
            run.ended = match &mut run.job {
                None => Some(Status::Gone),
                Some(job) if job.sweeping => swept_then_told(&id.0, job, &*self.table),
                Some(job) => match told(&id.0, job) {
                    None if job.kill_after.is_some_and(|after| now >= after) => {
                        job.sweeping = true;
                        swept_then_told(&id.0, job, &*self.table)
                    }
                    seen => seen,
                },
            };
            // The run's own charge, else (a start that carried none) its slot's share.
            let share = charge_of(&run.labels, self.config.job_open_files);
            if let Some(job) = run.job.as_mut() {
                match run.ended {
                    None => {
                        sample(&id.0, job, mono, share, &*self.processes);
                    }
                    Some(_) => job.usage.end_at(mono),
                }
            }
            if matches!(run.ended, Some(Status::Exited(_))) {
                logs::end(&mut run.logs, &run.scratch);
            }
        }
        run.ended.unwrap_or(Status::Running)
    }

    /// Stops the run `id`: `SIGTERM` to its job's process group now, and its processes swept
    /// at the first poll after `grace`. Only the first stop does either: a later one moves
    /// nothing.
    pub(super) fn stop_run(&mut self, id: &RunHandle, grace: Duration) {
        let now = (self.now_ms)();
        let run = self.runs.get_mut(&id.0).filter(|run| run.ended.is_none());
        let Some(job) = run.and_then(|run| run.job.as_mut()) else {
            return;
        };
        if job.kill_after.is_some() {
            return;
        }
        end::signal_group(job, Signal::TERM);
        let grace = u64::try_from(grace.as_millis()).unwrap_or(u64::MAX);
        job.kill_after = Some(now.saturating_add(grace));
    }
}

/// Sweeps `job`'s processes, and once none is left reads how the job ended (still `None`
/// when the supervisor's end cannot be read yet: the next poll sweeps and reads again).
fn swept_then_told(lease: &str, job: &mut Job, table: &dyn ProcessTable) -> Option<Status> {
    if !end::end_processes(lease, job, table).clean {
        return None;
    }
    told(lease, job)
}

/// How the run ended, as `job`'s supervisor says when asked: `None` while the job runs; a
/// setup that ended no job, or a supervisor that cannot be asked, leaves the run gone. An exit
/// record's usage (what the supervisor's wait of the job said) is kept in `job`.
fn told(lease: &str, job: &mut Job) -> Option<Status> {
    match job.supervised.try_exit() {
        Ok(None) => None,
        Ok(Some(record)) => {
            job.reaped = record.usage;
            Some(exit_of(&record.ended).map_or(Status::Gone, Status::Exited))
        }
        Err(why) => {
            tracing::warn!("native {lease}: the supervisor cannot be asked: {why}");
            Some(Status::Gone)
        }
    }
}

/// Takes a sample of the usage of `job`'s processes, those of its account's uid, at `mono`
/// microseconds, and keeps the first in which they held more open files together than
/// `share`, the job's share of the host's table (none with no share). A listing that fails
/// takes none, and the next poll tries again.
fn sample(lease: &str, job: &mut Job, mono: u64, share: Option<u64>, processes: &dyn ProcessUsage) {
    match processes.of_uid(job.account.uid) {
        Ok(found) => {
            job.usage.observe(mono, &found);
            let over = share.and_then(|share| over_share(share, &found));
            if let Some(over) = over.filter(|_| job.over.is_none()) {
                tracing::warn!("native {lease}: {over}: it is stopped");
                job.over = Some(over);
            }
        }
        Err(why) => tracing::debug!("native {lease}: no usage sample: {why}"),
    }
}
