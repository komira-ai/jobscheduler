//! What `predicted` measures: each run against its prediction, each placement's host
//! projection against what the host's jobs used.

use std::cmp::Reverse;
use std::collections::BTreeMap;

use js_types::{HostProjection, PREDICTION_SLOTS, Prediction};

use super::input::{Input, Run};

/// The slots of a host projection that are judged: the last, the tail from 128 s on, is not.
pub const HOST_SLOTS: usize = 64;

/// The length of a slot, in milliseconds.
const SLOT_MS: u64 = 2000;

/// The span a placement's judged slots cover, in milliseconds.
const WINDOW_MS: u64 = SLOT_MS * HOST_SLOTS as u64;

/// The slot of second `second` of a run.
fn slot_of(second: usize) -> usize {
    (second / 2).min(PREDICTION_SLOTS - 1)
}

/// The slot of a run where its use was most above its prediction.
#[derive(Debug, Clone, Copy, Default)]
pub struct Worst {
    /// The slot.
    pub slot: usize,
    /// The mean CPU the run used there, in millicores.
    pub used: u64,
    /// What was predicted there, in millicores.
    pub predicted: u64,
}

/// A run's CPU against its prediction.
#[derive(Debug, Clone, Copy, Default)]
pub struct JobCpu {
    /// Millicore-seconds used above the prediction.
    pub short: u64,
    /// Millicore-seconds predicted above the use.
    pub spare: u64,
    /// Millicore-seconds used.
    pub used: u64,
    /// Millicore-seconds predicted.
    pub predicted: u64,
    /// Seconds of the run.
    pub seconds: u64,
    /// The slot most above its prediction.
    pub worst: Worst,
}

/// A run's CPU `used` per second against `prediction`.
pub fn job_cpu(prediction: &Prediction, used: &[u64]) -> JobCpu {
    let mut job = JobCpu {
        seconds: used.len() as u64,
        ..JobCpu::default()
    };
    let mut slots = [(0_u64, 0_u64); PREDICTION_SLOTS];
    for (second, now) in used.iter().enumerate() {
        let slot = slot_of(second);
        let predicted = prediction.cpu_at(slot);
        job.short += now.saturating_sub(predicted);
        job.spare += predicted.saturating_sub(*now);
        job.used += now;
        job.predicted += predicted;
        slots[slot].0 += now;
        slots[slot].1 += 1;
    }
    job.worst = slots
        .iter()
        .enumerate()
        .filter(|(_, (_, count))| *count > 0)
        .map(|(slot, (sum, count))| Worst {
            slot,
            used: sum / count,
            predicted: prediction.cpu_at(slot),
        })
        .max_by_key(|worst| {
            (
                i128::from(worst.used) - i128::from(worst.predicted),
                Reverse(worst.slot),
            )
        })
        .unwrap_or_default();
    job
}

/// A run's memory against its prediction.
#[derive(Debug, Clone, Copy, Default)]
pub struct JobMemory {
    /// The most MiB any second used above the prediction.
    pub short: u64,
    /// The most MiB it used.
    pub peak: u64,
    /// What was predicted at the slot of the first second it used that much.
    pub predicted_at_peak: u64,
}

/// A run's memory `used` per second against `prediction`.
pub fn job_memory(prediction: &Prediction, used: &[u64]) -> JobMemory {
    let short = used
        .iter()
        .enumerate()
        .map(|(second, now)| now.saturating_sub(prediction.memory_at(slot_of(second))))
        .max()
        .unwrap_or(0);
    let (second, peak) = used
        .iter()
        .enumerate()
        .max_by_key(|(second, now)| (**now, Reverse(*second)))
        .map_or((0, 0), |(second, now)| (second, *now));
    JobMemory {
        short,
        peak,
        predicted_at_peak: prediction.memory_at(slot_of(second)),
    }
}

/// The slot of a host projection where the host's jobs used most above it.
#[derive(Debug, Clone, Copy)]
pub struct Miss {
    /// The slot.
    pub slot: usize,
    /// The projection there: charges, residual and the job's own prediction.
    pub projected: u64,
    /// What the host's jobs used in the slot's window.
    pub used: u64,
    /// `used` above `projected`.
    pub short: u64,
}

/// A host projection judged over its 64 slots.
#[derive(Debug, Clone, Copy, Default)]
pub struct Judged {
    /// The slots where the host's jobs used more than the projection.
    pub short_slots: u64,
    /// The sum over the slots of what they used above it.
    pub short_sum: u64,
    /// The slot where they used most above it, the first of equals; `None` when none was short.
    pub worst: Option<Miss>,
}

/// Judges `projection`, with the placed job's own prediction `own(slot)` added, against
/// `used(slot)`, over the first 64 slots.
pub fn judge(
    projection: &HostProjection,
    own: impl Fn(usize) -> u64,
    used: impl Fn(usize) -> u64,
) -> Judged {
    let mut judged = Judged::default();
    for slot in 0..HOST_SLOTS {
        let projected = projection.with(slot, own(slot));
        let used = used(slot);
        let short = used.saturating_sub(projected);
        if short > 0 {
            judged.short_slots += 1;
            judged.short_sum += short;
            if judged.worst.is_none_or(|worst| short > worst.short) {
                judged.worst = Some(Miss {
                    slot,
                    projected,
                    used,
                    short,
                });
            }
        }
    }
    judged
}

/// What the jobs of one host used, second by second, for a placement to be judged against.
#[derive(Debug, Default)]
pub struct Timeline<'a> {
    starts: Vec<u64>,
    series: Vec<&'a [u64]>,
    longest_ms: u64,
}

impl<'a> Timeline<'a> {
    /// The timeline of jobs that started at the first of each pair and used the second, per
    /// second of their run.
    fn new(mut jobs: Vec<(u64, &'a [u64])>) -> Self {
        jobs.sort_by_key(|(start, _)| *start);
        let longest = jobs.iter().map(|(_, series)| series.len()).max();
        Self {
            longest_ms: longest.unwrap_or(0) as u64 * 1000,
            starts: jobs.iter().map(|(start, _)| *start).collect(),
            series: jobs.iter().map(|(_, series)| *series).collect(),
        }
    }

    /// The jobs that can overlap the window of a placement made at `at` ms: those that
    /// started after the longest run before it and before its window's end.
    fn overlapping(&self, at: u64) -> (usize, usize) {
        let from = self
            .starts
            .partition_point(|start| *start < at.saturating_sub(self.longest_ms));
        let to = self
            .starts
            .partition_point(|start| *start < at.saturating_add(WINDOW_MS));
        (from, to)
    }

    /// The sum of the jobs in `range` at the instant `at` ms: each at the second of its run
    /// that holds the instant, 0 before it started and after it ended.
    fn sum_at(&self, (from, to): (usize, usize), at: u64) -> u64 {
        self.starts[from..to]
            .iter()
            .zip(&self.series[from..to])
            .map(|(start, series)| {
                at.checked_sub(*start)
                    .and_then(|age| usize::try_from(age / 1000).ok())
                    .and_then(|second| series.get(second))
                    .copied()
                    .unwrap_or(0)
            })
            .sum()
    }
}

/// The timelines of each host, over the runs that have a start time and the series `pick`
/// gives.
fn timelines<'a>(
    runs: &'a [Run],
    pick: impl Fn(&Run) -> Option<&[u64]>,
) -> BTreeMap<&'a str, Timeline<'a>> {
    let mut hosts = BTreeMap::<&str, Vec<(u64, &[u64])>>::new();
    for run in runs {
        if let (Some(start), Some(series)) = (run.started_ms, pick(run)) {
            hosts
                .entry(run.host.as_str())
                .or_default()
                .push((start, series));
        }
    }
    hosts
        .into_iter()
        .map(|(host, jobs)| (host, Timeline::new(jobs)))
        .collect()
}

/// One run's results.
#[derive(Debug)]
pub struct Row<'a> {
    /// The run.
    pub run: &'a Run,
    /// What was predicted at its placement.
    pub prediction: &'a Prediction,
    /// Its CPU against its prediction, when it has a prediction and a usable CPU series.
    pub cpu: Option<JobCpu>,
    /// Its memory against its prediction, when it has a prediction and a usable memory series.
    pub memory: Option<JobMemory>,
    /// Its host's CPU projection judged, when its prediction holds one and it has a start time.
    pub host_cpu: Option<Judged>,
    /// Its host's memory projection judged, likewise.
    pub host_memory: Option<Judged>,
}

/// What the placed job's host judged it to book at `slot`: its curve's value when it was booked
/// by its curve, else its flat number (under `shadow`, after its wait bound, or on a host the
/// settings do not name).
fn judged_cpu(prediction: &Prediction, slot: usize) -> u64 {
    if prediction.cpu.booked_by_curve {
        prediction.cpu_at(slot)
    } else {
        prediction.cpu.flat_millis
    }
}

/// The rows of the runs with a prediction, in file order.
pub fn analyse(input: &Input) -> Vec<Row<'_>> {
    let cpu_lines = timelines(&input.runs, |run| run.cpu.as_deref());
    let memory_lines = timelines(&input.runs, |run| run.memory.as_deref());
    let nobody = Timeline::default();
    let mut rows = Vec::new();
    for run in &input.runs {
        let Some(prediction) = &run.prediction else {
            continue;
        };
        let host_cpu = match (&prediction.host_cpu, run.started_ms) {
            (Some(projection), Some(_)) => {
                let line = cpu_lines.get(run.host.as_str()).unwrap_or(&nobody);
                let near = line.overlapping(prediction.at_ms);
                Some(judge(
                    projection,
                    |slot| judged_cpu(prediction, slot),
                    |slot| {
                        let from = prediction.at_ms.saturating_add(SLOT_MS * slot as u64);
                        (line.sum_at(near, from) + line.sum_at(near, from.saturating_add(1000))) / 2
                    },
                ))
            }
            _ => None,
        };
        let host_memory = match (&prediction.host_memory, run.started_ms) {
            (Some(projection), Some(_)) => {
                let line = memory_lines.get(run.host.as_str()).unwrap_or(&nobody);
                let near = line.overlapping(prediction.at_ms);
                Some(judge(
                    projection,
                    |slot| prediction.memory_at(slot),
                    |slot| {
                        let from = prediction.at_ms.saturating_add(SLOT_MS * slot as u64);
                        line.sum_at(near, from)
                            .max(line.sum_at(near, from.saturating_add(1000)))
                    },
                ))
            }
            _ => None,
        };
        rows.push(Row {
            run,
            prediction,
            cpu: run.cpu.as_ref().map(|used| job_cpu(prediction, used)),
            memory: run.memory.as_ref().map(|used| job_memory(prediction, used)),
            host_cpu,
            host_memory,
        });
    }
    rows
}
