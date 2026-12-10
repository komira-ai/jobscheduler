//! A native job's open files against its share of the host's open-file table.
//!
//! Each process of a job starts with its slot's share as its `RLIMIT_NOFILE`
//! ([`js_mac_pool::open_files`]), but that limit is per process, and macOS has no limit on what
//! one user's processes hold together: a job that opens files in many processes could fill the
//! table, which every process of the host draws on, and then every `open` on the host fails with
//! `ENFILE`, the agent's own included. So at each poll the native runtime sums the descriptors
//! of the job's processes (those of its account's uid, [`super::ProcessUsage`]) and holds the
//! sum to the job's share ([`js_mac_pool::open_files::OpenFiles::per_job`]): the first sample
//! past it is kept ([`over_share`]), and the lifecycle stops the job for it
//! (`Runtime::open_files_over`). The sample is the poll's, so a job is stopped within a step of
//! going past its share, not before; the per-process limit is what holds a single process at
//! once.
//!
//! Pure: the caller reads the processes.

use std::fmt;

use super::ProcUsage;

/// A sample of a job's processes that held more open files together than its share.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OverShare {
    /// The open files its processes held together.
    pub held: u64,
    /// The job's share of the open-file table.
    pub share: u64,
    /// How many processes held them.
    pub processes: usize,
    /// The most one of them held.
    pub most: u64,
}

impl fmt::Display for OverShare {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "its {processes} processes held {held} open files together, more than its share of \
             the host's open-file table, {share} (the most in one process: {most})",
            processes = self.processes,
            held = self.held,
            share = self.share,
            most = self.most,
        )
    }
}

/// Whether the job whose processes a sample read as `processes` holds more open files than
/// `share`: `None` when the sum is within it (equal included), the sum and its share when it
/// is past it.
#[must_use]
pub fn over_share(share: u64, processes: &[ProcUsage]) -> Option<OverShare> {
    let held = processes.iter().fold(0, |sum: u64, process| {
        sum.saturating_add(process.open_files)
    });
    let most = processes.iter().map(|process| process.open_files).max();
    (held > share).then(|| OverShare {
        held,
        share,
        processes: processes.len(),
        most: most.unwrap_or(0),
    })
}

#[cfg(test)]
mod tests;
