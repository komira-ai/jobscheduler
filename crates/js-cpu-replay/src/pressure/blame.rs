//! The work over the bound: the classes that ran on a failed host in the minute before each of
//! its samples over the bound's percentile.

use std::collections::{BTreeMap, BTreeSet};

use serde_json::Value;

use super::{Hosts, PressureError};
use crate::predicted::{number, prediction, series, text};
use js_types::{CpuBasis, Slots};

/// The span before a sample that its reading covers, in milliseconds: the minute `avg60`
/// averages over.
pub(super) const WINDOW_MS: u64 = 60_000;

/// What one class did on one host in the minutes over the bound.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(super) struct Tally {
    /// The minutes it ran in, by their position among the host's minutes over, in time order.
    pub(super) samples: BTreeSet<usize>,
    /// Its runs that ran in them.
    pub(super) runs: u64,
    /// The CPU they used in them, in millicore-seconds.
    pub(super) used: u64,
    /// The CPU they were booked in them, in millicore-seconds.
    pub(super) booked: u64,
    /// The CPU they used above their booking, second by second, in millicore-seconds.
    pub(super) over: u64,
}

/// What the records gave.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(super) struct Blamed {
    /// The records read, repeated ones included.
    pub(super) records: usize,
    /// The records that repeated the job and attempt of an earlier one (a record with no job
    /// id repeats none).
    pub(super) duplicates: usize,
    /// The records with no start and no end with a run time.
    pub(super) untimed: usize,
    /// For each failed host with samples over the percentile, each class's tally.
    pub(super) hosts: BTreeMap<String, BTreeMap<String, Tally>>,
}

/// One run of a record: its class, when its seconds start, how many it has, its use per second
/// and its booking.
struct Run<'a> {
    class: &'a str,
    start_ms: u64,
    seconds: u64,
    series: Option<Vec<u64>>,
    mean: u64,
    curve: Option<Slots>,
    flat: u64,
}

impl Run<'_> {
    /// The CPU the run used at its second `second`, in millicores: its series' when it has one,
    /// else its mean.
    fn used(&self, second: u64) -> u64 {
        let at = usize::try_from(second).unwrap_or(usize::MAX);
        self.series
            .as_ref()
            .map_or(self.mean, |series| series.get(at).copied().unwrap_or(0))
    }

    /// What the run was booked at its second `second`, in millicores: its curve's slot when its
    /// host booked it by its curve, else its flat number.
    fn booked(&self, second: u64) -> u64 {
        let slot = usize::try_from(second / 2).unwrap_or(usize::MAX);
        self.curve
            .as_ref()
            .map_or(self.flat, |curve| curve.get(slot))
    }
}

/// The run of the record `value`, when it has a time: its start (`startedAtMs`, else its end
/// less its run time), its CPU per second (its series, else its mean, its CPU time over its run
/// time, for each second of its run time) and its booking.
fn run(value: &Value) -> Option<Run<'_>> {
    let run_ms = number(value, "runMs");
    let start_ms = number(value, "startedAtMs")
        .or_else(|| number(value, "endedAtMs")?.checked_sub(run_ms?))?;
    let run_ms = run_ms.unwrap_or(0);
    let cpu_usec = value.get("used").and_then(|used| number(used, "cpuUsec"));
    let series = series(value, "cpuSeries", (1000, 16));
    let seconds = series.as_ref().map_or(run_ms.div_ceil(1000), |series| {
        u64::try_from(series.len()).unwrap_or(u64::MAX)
    });
    let predicted = value.get("prediction").and_then(prediction);
    let flat = value
        .get("booked")
        .and_then(|booked| number(booked, "cpuMillis"))
        .or_else(|| {
            predicted
                .as_ref()
                .map(|prediction| prediction.cpu.flat_millis)
        })
        .unwrap_or(0);
    let curve = predicted.and_then(|prediction| match prediction.cpu.basis {
        CpuBasis::Curve(curve) if prediction.cpu.booked_by_curve => Some(curve),
        _ => None,
    });
    Some(Run {
        class: text(value, "className"),
        start_ms,
        seconds,
        series,
        mean: cpu_usec.unwrap_or(0).checked_div(run_ms).unwrap_or(0),
        curve,
        flat,
    })
}

/// The windows of `windows` (each `[from, to)`, sorted, all of one length) that the span
/// `[from, to)` overlaps, by index; none of an empty span.
fn overlapped(windows: &[(u64, u64)], from: u64, to: u64) -> std::ops::Range<usize> {
    if from >= to {
        return 0..0;
    }
    let first = windows.partition_point(|window| window.1 <= from);
    let last = windows.partition_point(|window| window.0 < to);
    first..last.max(first)
}

/// Adds the run `run` to the tallies of `classes`, against the host's `windows`: each second
/// of the run (second `s` is `[start + 1000 s, start + 1000 (s + 1))` ms) that overlaps a
/// window, once.
fn add(classes: &mut BTreeMap<String, Tally>, windows: &[(u64, u64)], run: &Run<'_>) {
    let end_ms = run
        .start_ms
        .saturating_add(run.seconds.saturating_mul(1000));
    let ran_in = overlapped(windows, run.start_ms, end_ms);
    if ran_in.is_empty() {
        return;
    }
    let tally = classes.entry(run.class.to_owned()).or_default();
    tally.runs += 1;
    let mut counted = 0;
    for (from, to) in &windows[ran_in.clone()] {
        let first = from.saturating_sub(run.start_ms) / 1000;
        let past = to
            .saturating_sub(run.start_ms)
            .div_ceil(1000)
            .min(run.seconds);
        for second in first.max(counted)..past {
            let (used, booked) = (run.used(second), run.booked(second));
            tally.used += used;
            tally.booked += booked;
            tally.over += used.saturating_sub(booked);
        }
        counted = counted.max(past);
    }
    tally.samples.extend(ran_in);
}

/// The classes of the records `records` that ran on each failed host of `hosts` in the minute
/// before each of its readings over the bound's percentile. The records are one JSON object
/// per line, a `GetUsage` page or one usage record; a job and attempt seen twice counts once,
/// the first, and a record with no job id counts every time.
///
/// # Errors
/// A line that is not a JSON object, with its number.
pub(super) fn blame(hosts: &Hosts<'_>, records: &str) -> Result<Blamed, PressureError> {
    let windows: BTreeMap<&str, Vec<(u64, u64)>> = hosts
        .iter()
        .filter(|(_, host)| !host.passed())
        .map(|(name, host)| {
            let mut over: Vec<(u64, u64)> = host
                .over()
                .map(|at| (at.saturating_sub(WINDOW_MS), at))
                .collect();
            over.sort_unstable();
            (*name, over)
        })
        .filter(|(_, over)| !over.is_empty())
        .collect();
    let mut blamed = Blamed {
        hosts: windows
            .keys()
            .map(|name| ((*name).to_owned(), BTreeMap::new()))
            .collect(),
        ..Blamed::default()
    };
    let mut seen = BTreeSet::new();
    for (index, line) in records.lines().enumerate() {
        if line.trim().is_empty() {
            continue;
        }
        let value = serde_json::from_str::<Value>(line)
            .ok()
            .filter(Value::is_object)
            .ok_or(PressureError::Record { line: index + 1 })?;
        let page = value.get("records").and_then(Value::as_array);
        let page = page.map_or_else(|| std::slice::from_ref(&value), Vec::as_slice);
        for record in page {
            blamed.records += 1;
            let attempt = number(record, "attempt").unwrap_or(1);
            let job = text(record, "jobId");
            if !job.is_empty() && !seen.insert((job.to_owned(), attempt)) {
                blamed.duplicates += 1;
                continue;
            }
            let Some(run) = run(record) else {
                blamed.untimed += 1;
                continue;
            };
            let host = text(record, "hostId");
            if let Some(windows) = windows.get(host) {
                add(
                    blamed.hosts.entry(host.to_owned()).or_default(),
                    windows,
                    &run,
                );
            }
        }
    }
    Ok(blamed)
}
