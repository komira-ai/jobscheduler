//! A native job's open files against its charge of the host's open-file table.
//!
//! The server charges each job open files of the host's table: what it asks for, else what its
//! class's runs held, else the host's default (its slot's share). The start carries the charge
//! (`booked.open_files`), which the run keeps as its label [`OPEN_FILES_LABEL`] ([`charge_of`]), so
//! an agent that adopts the run after a restart holds it to the same. Each process of a job starts
//! with the charge as its `RLIMIT_NOFILE`, but that limit is per process, and macOS has no limit on
//! what one user's processes hold together: a job that opens files in many processes could fill the
//! table, which every process of the host draws on, and then every `open` on the host fails with
//! `ENFILE`, the agent's own included. So at each poll the native runtime sums the descriptors of
//! the job's processes (those of its account's uid, [`super::ProcessUsage`]) and holds the sum to
//! the job's charge (for a start that carries none, its slot's share,
//! [`js_mac_pool::open_files::OpenFiles::per_job`]): the first sample past it is kept
//! ([`over_share`]), and the lifecycle stops the job for it (`Runtime::open_files_over`). The
//! sample is the poll's, so a job is stopped within a step of going past its share, not before; the
//! per-process limit is what holds a single process at once.
//!
//! Pure: the caller reads the processes.

use std::collections::BTreeMap;
use std::fmt;

use js_caps::HostOpenFiles;
use js_mac_pool::open_files::OpenFiles;

use super::ProcUsage;

/// The open-file table a Mac agent's hello reports of `budget`: the jobs' half of
/// `kern.maxfiles` the server books charges out of, the most one job may be charged (which
/// `setrlimit` takes), and the slot's share a job that asks for none and whose class has no
/// runs is charged. `None` when the three are not in that order, which [`budget`] never gives.
///
/// [`budget`]: js_mac_pool::open_files::budget
#[must_use]
pub fn table_of(budget: &OpenFiles) -> Option<HostOpenFiles> {
    HostOpenFiles::new(
        budget.jobs_budget(),
        budget.most_per_job(),
        budget.per_process(),
    )
}

/// The label of a run that carries its charge of the host's open-file table, in decimal.
pub const OPEN_FILES_LABEL: &str = "jobscheduler.dev/open-files";

/// The open files the run of `labels` is charged ([`OPEN_FILES_LABEL`]), else `otherwise`: a
/// run whose start carried no charge, or whose label is not a number above zero.
#[must_use]
pub fn charge_of(labels: &BTreeMap<String, String>, otherwise: Option<u64>) -> Option<u64> {
    let charged = labels.get(OPEN_FILES_LABEL);
    let charged = charged.and_then(|text| text.parse::<u64>().ok());
    charged.filter(|files| *files > 0).or(otherwise)
}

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
