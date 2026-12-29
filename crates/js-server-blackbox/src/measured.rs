//! What one run measures, as a stand-in agent plays it: how long it runs, how it ends, and the
//! CPU and memory it uses over its life, which the stand-in reports while it runs (its memory
//! now, in each beat) and once it has ended (its usage and its series). A run of the replay
//! profile ([`crate::profile::Script`]) and a recorded run of the farm
//! ([`js_cpu_replay::runs::Run`]) are each turned into one, so the stand-ins play both alike.

use js_cpu_replay::runs::{Run, RunEnd};
use js_types::{CpuSeries, MemorySeries};

use crate::profile::{MIB, POINTS_PER_CORE, Script};

/// How a run ends, as the stand-in reports it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Outcome {
    /// It exited with status zero.
    Succeeded,
    /// It exited with status one: it teaches its classes nothing.
    Failed,
    /// It passed its own memory limit: it raises its classes' memory.
    OutOfMemory,
}

impl Outcome {
    /// The outcome of a recorded run that ended `end`. A run the farm stopped for its host's
    /// memory, or cancelled, ends failed here: the stand-in kills nothing for its host's memory
    /// and cancels nothing, and a failed run teaches its classes nothing, as those runs did.
    #[must_use]
    pub fn of(end: RunEnd) -> Outcome {
        match end {
            RunEnd::Ok => Outcome::Succeeded,
            RunEnd::Memory => Outcome::OutOfMemory,
            RunEnd::Failed | RunEnd::HostMemory | RunEnd::Cancelled => Outcome::Failed,
        }
    }

    /// The word of the agent wire's `outcome`.
    #[must_use]
    pub fn word(self) -> &'static str {
        match self {
            Outcome::Succeeded => "succeeded",
            Outcome::Failed => "failed",
            Outcome::OutOfMemory => "out_of_memory",
        }
    }
}

/// What one run measures.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Measured {
    /// How long the stand-in holds it, in milliseconds.
    pub wall_ms: u64,
    /// How it ends.
    pub outcome: Outcome,
    /// The most memory it held, in bytes.
    pub peak_memory_bytes: u64,
    /// The CPU time it used, in microseconds.
    pub cpu_usage_usec: u64,
    /// Its CPU peak, in thousandths of a core, and the window of that peak in seconds.
    pub cpu_peak: (u64, u64),
    /// Its CPU over its run, when its host recorded one.
    pub cpu_series: Option<CpuSeries>,
    /// Its memory over its run, when its host recorded one.
    pub memory_series: Option<MemorySeries>,
}

impl Measured {
    /// What the profile's run `script` measures: it succeeds, holding its memory from its start
    /// to its end, its series one point a second.
    #[must_use]
    pub fn of_script(script: &Script) -> Measured {
        let run_usec = script.run_usec();
        Measured {
            wall_ms: script.wall_ms,
            outcome: Outcome::Succeeded,
            peak_memory_bytes: script.peak_memory_bytes(),
            cpu_usage_usec: script.cpu_usage_usec(),
            cpu_peak: (
                script.cpu_peak_millicores(),
                script.peak_window_secs() as u64,
            ),
            cpu_series: Some(CpuSeries {
                granularity_secs: 1,
                points: script.cpu_points.clone(),
                run_usec,
                partial: false,
            }),
            memory_series: Some(MemorySeries {
                granularity_secs: 1,
                points: script.memory_points(),
                run_usec,
                partial: false,
                counts_swap: false,
            }),
        }
    }

    /// What the recorded run `run` measures: its recorded wall time, end, usage and series. Its
    /// CPU peak is the largest point of its CPU series (the mean of one span), over that span;
    /// with no series, its mean over its run.
    #[must_use]
    pub fn of_run(run: &Run) -> Measured {
        let cpu_peak = match &run.cpu_series {
            Some(series) if !series.points.is_empty() => {
                let most = series.points.iter().copied().max().unwrap_or(0);
                (
                    u64::from(most) * 1000 / POINTS_PER_CORE,
                    u64::from(series.granularity_secs),
                )
            }
            _ => (
                run.cpu_usec / run.wall_ms.max(1),
                (run.wall_ms / 1000).max(1),
            ),
        };
        Measured {
            wall_ms: run.wall_ms,
            outcome: Outcome::of(run.end),
            peak_memory_bytes: run.peak_mib * MIB,
            cpu_usage_usec: run.cpu_usec,
            cpu_peak,
            cpu_series: run.cpu_series.clone(),
            memory_series: run.memory_series.clone(),
        }
    }

    /// The memory it holds `age_ms` after its start, in bytes: the point of its memory series
    /// for that span (the most it held in the span), its last point past the series' end, and
    /// its peak when it has no series; nothing once its run has ended.
    #[must_use]
    pub fn memory_at(&self, age_ms: u64) -> u64 {
        if age_ms >= self.wall_ms {
            return 0;
        }
        match &self.memory_series {
            Some(series) if !series.points.is_empty() => {
                let at = point_at(series.granularity_secs, age_ms, series.points.len());
                u64::from(series.points[at]) * MIB
            }
            _ => self.peak_memory_bytes,
        }
    }

    /// The CPU time it has used `age_ms` after its start, in microseconds: its CPU series summed
    /// up to that moment (each point spread evenly over its span), or its usage spread evenly
    /// over its run when it has no series; all of its usage once its run has ended.
    #[must_use]
    pub fn cpu_used_usec(&self, age_ms: u64) -> u64 {
        if age_ms >= self.wall_ms {
            return self.cpu_usage_usec;
        }
        let Some(series) = self.cpu_series.as_ref().filter(|s| !s.points.is_empty()) else {
            return self.cpu_usage_usec * age_ms / self.wall_ms;
        };
        let span_ms = u64::from(series.granularity_secs) * 1000;
        let sixteenths_ms: u64 = series
            .points
            .iter()
            .enumerate()
            .map(|(at, point)| {
                let from = at as u64 * span_ms;
                u64::from(*point) * age_ms.saturating_sub(from).min(span_ms)
            })
            .sum();
        (sixteenths_ms * 1000 / POINTS_PER_CORE).min(self.cpu_usage_usec)
    }
}

/// The index of the point of a series of `len` points at `granularity_secs` a point that covers
/// `age_ms`: its last point past its end.
fn point_at(granularity_secs: u32, age_ms: u64, len: usize) -> usize {
    let span_ms = u64::from(granularity_secs).max(1) * 1000;
    let last = len - 1;
    // The point's index, as a u64: past the last point it is the last.
    usize::try_from((age_ms / span_ms).min(last as u64)).unwrap_or(last)
}
