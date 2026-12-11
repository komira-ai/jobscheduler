//! The open-file table a host books its jobs against, as its agent reports it.
//!
//! A Mac has one table of open files for the whole system (`kern.maxfiles` entries), and no
//! per-user limit on it, so a host that runs native jobs books each job's open files against
//! the share of the table its jobs get, as memory is booked: the agent reports three numbers in
//! its hello, and the server books each job it places there a charge, never more than the
//! budget together.
//!
//! | Key | Value |
//! |---|---|
//! | [`OPEN_FILES_BUDGET`] | the open files the jobs of the host may hold together (half of `kern.maxfiles`) |
//! | [`OPEN_FILES_PER_JOB`] | the most one job may be charged: what one process may be given (`kern.maxfilesperproc` and the agent's own hard limit), never above the budget |
//! | [`OPEN_FILES_DEFAULT`] | what a job is charged when nothing else sizes it: its slot's share of the budget |
//!
//! [`HostOpenFiles::of`] reads them, all three or none: a host that reports some and not the
//! others, a value that is not a whole number, or values out of order (a default above the
//! most a job may be charged, or that above the budget, or a zero) is read as one that books no
//! open files, so the server never books against a guess.

use std::collections::BTreeMap;

/// The capability key of the open files a host's jobs may hold together.
pub const OPEN_FILES_BUDGET: &str = "open-files-budget";

/// The capability key of the most open files one job may be charged on a host.
pub const OPEN_FILES_PER_JOB: &str = "open-files-per-job";

/// The capability key of the open files a job is charged when nothing else sizes it.
pub const OPEN_FILES_DEFAULT: &str = "open-files-default";

/// A host's open-file table as its jobs are booked against it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct HostOpenFiles {
    budget: u64,
    per_job: u64,
    default: u64,
}

impl HostOpenFiles {
    /// The table with `budget` open files for the jobs together, at most `per_job` for one job,
    /// and `default` for a job nothing else sizes; `None` unless `0 < default <= per_job <=
    /// budget`.
    #[must_use]
    pub fn new(budget: u64, per_job: u64, default: u64) -> Option<Self> {
        let ordered = [0 < default, default <= per_job, per_job <= budget];
        ordered.into_iter().all(|ok| ok).then_some(Self {
            budget,
            per_job,
            default,
        })
    }

    /// The table `capabilities` report ([`OPEN_FILES_BUDGET`], [`OPEN_FILES_PER_JOB`] and
    /// [`OPEN_FILES_DEFAULT`]); `None` when they do not report all three as whole numbers in
    /// order (the module docs).
    #[must_use]
    pub fn of(capabilities: &BTreeMap<String, String>) -> Option<Self> {
        let number = |key: &str| capabilities.get(key)?.parse::<u64>().ok();
        Self::new(
            number(OPEN_FILES_BUDGET)?,
            number(OPEN_FILES_PER_JOB)?,
            number(OPEN_FILES_DEFAULT)?,
        )
    }

    /// Writes the three keys into `capabilities`, as [`HostOpenFiles::of`] reads them.
    pub fn insert_into(&self, capabilities: &mut BTreeMap<String, String>) {
        let keys = [
            (OPEN_FILES_BUDGET, self.budget),
            (OPEN_FILES_PER_JOB, self.per_job),
            (OPEN_FILES_DEFAULT, self.default),
        ];
        for (key, value) in keys {
            capabilities.insert(key.to_owned(), value.to_string());
        }
    }

    /// The open files the host's jobs may hold together.
    #[must_use]
    pub fn budget(&self) -> u64 {
        self.budget
    }

    /// The most open files one job may be charged.
    #[must_use]
    pub fn per_job(&self) -> u64 {
        self.per_job
    }

    /// The open files a job is charged when nothing else sizes it.
    #[must_use]
    pub fn default(&self) -> u64 {
        self.default
    }

    /// What a job that asks for `asked` open files (its own ask, else its class's learned
    /// peak; zero for neither) is charged here: `asked`, or the default for zero.
    #[must_use]
    pub fn charge(&self, asked: u64) -> u64 {
        match asked {
            0 => self.default,
            asked => asked,
        }
    }

    /// Whether one job charged `charge` can ever run here: at most [`HostOpenFiles::per_job`].
    #[must_use]
    pub fn takes(&self, charge: u64) -> bool {
        charge <= self.per_job
    }
}
