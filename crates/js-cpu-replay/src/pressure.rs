//! `pressure`: the host-load bound, judged from a recorded series of the hosts' CPU pressure,
//! and the classes of work that ran on a host while it was over the bound.
//!
//! The series is tab-separated: a header line naming the columns, then one row per host per
//! sample. The columns are found by name; others are ignored, and an empty cell is a reading
//! the sample did not get (a host that did not answer is a row with every reading empty):
//!
//! - `time_utc`: when the sample was taken, `YYYY-MM-DDTHH:MM:SSZ`, a fraction of a second
//!   allowed before the `Z`. Required.
//! - `host`: the host, as the job service names it (the `hostId` of its usage records).
//!   Required.
//! - `cpu_psi_some_avg10` and `cpu_psi_some_avg60`: the `some` line of the host's
//!   `/proc/pressure/cpu`, in percent.
//! - `load1` and `cores`: the first field of the host's `/proc/loadavg` and its cores.
//! - `cpu_measured_millicores` and `cpu_capacity_millicores`: the job service's
//!   `js_host_cpu_measured_millicores` and `js_host_cpu_capacity_millicores` of the host, read
//!   for a host that has no pressure files (a Mac).
//!
//! **The bound**, per host:
//!
//! - a host with a `cpu_psi_some_avg60` reading in any row is judged by it: it passes when the
//!   95th percentile of its readings is under 50% and no reading is over 80%;
//! - a host with none, but with a measured CPU and a capacity above 0 in the same row, is
//!   judged by the measured CPU over the capacity: it passes when the 95th percentile is at most
//!   1.00;
//! - a host with neither fails: no reading shows the bound met.
//!
//! A row without the reading its host is judged by (a sample the host did not answer) is left
//! out of the host's percentile and maximum, and counted in the report's `rows without it`.
//!
//! The 95th percentile of `n` readings is the nearest rank, the `ceil(0.95 n)`-th smallest.
//! `avg10` and `load1` over the cores are printed and not judged: a build runs many threads per
//! job and reads from a FUSE mount put tasks in uninterruptible sleep, both of which `load1`
//! counts, so it stands well above the cores on a host that is not short of CPU.
//!
//! **The work over the bound.** With the usage records `js usage --json` printed for the same
//! window, a host that failed gets a table of the classes of work that ran in the minute before
//! each of its samples at or above 50% (a Mac: over 1.00): per class, the samples it ran in,
//! its runs, the core-seconds they used and were booked in those minutes, and the core-seconds
//! used above the booking, summed second by second. A second of a run counts once however many
//! of the minutes hold it. A run's use is its CPU series where it has a usable one, else its
//! mean (its CPU time over its run time) at every second; its booking is its curve's slot when
//! its host booked it by its curve, else what the record says was booked (`booked.cpuMillis`),
//! else its prediction's flat number. A run's start is its `startedAtMs`, else its end less its
//! run time; a record with neither is counted and left out.

use std::collections::BTreeMap;

use thiserror::Error;

mod blame;
mod bound;
mod render;
mod samples;

/// A line of the series or of the records that does not read.
#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum PressureError {
    /// The header line has no column of this name, which every row needs.
    #[error("the samples' header names no `{0}` column")]
    Header(&'static str),
    /// A cell does not read as what its column holds.
    #[error("samples line {line}: `{column}` does not read: {value:?}")]
    Cell {
        /// The line, counted from 1.
        line: usize,
        /// The column's name.
        column: &'static str,
        /// The cell's text.
        value: String,
    },
    /// A line of the records is not a JSON object.
    #[error("records line {line}: not a JSON object")]
    Record {
        /// The line, counted from 1.
        line: usize,
    },
}

/// What [`check`] found.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Checked {
    /// The report, in markdown.
    pub report: String,
    /// The hosts judged: every host with a row.
    pub hosts: usize,
    /// Of those, the hosts that did not pass.
    pub failed: usize,
}

/// Judges the series `samples` against the bound and, with the usage records `records`, names
/// the `top` classes of work with the most CPU used above their booking on each host that
/// failed.
///
/// # Errors
/// The first line of `samples` or of `records` that does not read.
pub fn check(samples: &str, records: Option<&str>, top: usize) -> Result<Checked, PressureError> {
    let samples = samples::parse(samples)?;
    let hosts = bound::judge(&samples);
    let blamed = match records {
        Some(records) => Some(blame::blame(&hosts, records)?),
        None => None,
    };
    let failed = hosts.values().filter(|host| !host.passed()).count();
    Ok(Checked {
        report: render::report(&samples, &hosts, blamed.as_ref(), top),
        hosts: hosts.len(),
        failed,
    })
}

/// The hosts by name.
type Hosts<'a> = BTreeMap<&'a str, bound::Host>;

#[cfg(test)]
#[path = "pressure/tests.rs"]
mod tests;
