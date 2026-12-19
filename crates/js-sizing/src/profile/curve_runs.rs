//! A profile's kept runs as series ([`RunCurves::completed`]): what a class's curve reads.

use super::{Combine, Kept, Profile, SLOT, START_SLOTS, ratio};
use crate::run_curves::{MAX_GRANULARITY_SECS, MAX_POINTS, RunCurves, RunPoints, fold_points};
use crate::tail_spans::{TAIL_SPAN_SECS, TailSpans};

/// The longest a converted run is taken to have lasted, in seconds: what 128 points of
/// [`MAX_GRANULARITY_SECS`] cover.
const MAX_RUN_SECS: u64 = MAX_POINTS as u64 * MAX_GRANULARITY_SECS as u64;

impl Profile {
    /// How the profile reduces seconds: what it measures.
    pub(crate) fn combine(&self) -> Combine {
        self.unit.combine
    }

    /// Each kept run's end time and series, the oldest first: the series `have` keeps for the run
    /// ended at the same time (the first not yet taken), or, for a run with none, the run
    /// converted from its record here ([`RunCurves::completed`]); a memory run's `spans` are the
    /// ones [`TailSpans::of`] holds for it.
    pub(crate) fn series_of_kept(
        &self,
        have: &RunCurves,
        spans: &TailSpans,
    ) -> Vec<(u64, RunPoints)> {
        let kept = self.runs.len();
        let mut taken = vec![false; have.len()];
        self.runs
            .iter()
            .enumerate()
            .map(|(at, run)| {
                let series = have.take(run.ended_ms, &mut taken).cloned();
                let series = series.unwrap_or_else(|| {
                    converted(
                        run,
                        self.unit.combine,
                        spans.of(kept - 1 - at, run.ended_ms),
                    )
                });
                (run.ended_ms, series)
            })
            .collect()
    }
}

/// The series of a kept run, from the profile's record of it (the conversion
/// [`RunCurves::completed`] describes); `spans` are its memory tail spans, when it has them.
fn converted(run: &Kept, combine: Combine, spans: Option<&[u32]>) -> RunPoints {
    let secs = run.secs().clamp(1, MAX_RUN_SECS);
    let fine = usize::try_from(secs.div_ceil(SLOT)).unwrap_or(usize::MAX);
    let tail_mean = ratio(u128::from(run.tail_sum), u128::from(run.tail_secs)).unwrap_or(0);
    let after_128_s = |point: usize| match combine {
        Combine::Mean => tail_mean,
        Combine::Max => {
            let span = point.saturating_sub(START_SLOTS) as u64 * SLOT / TAIL_SPAN_SECS;
            let span = usize::try_from(span).unwrap_or(usize::MAX);
            spans
                .and_then(|held| held.get(span).or(held.last()))
                .copied()
                .unwrap_or(run.tail_peak)
        }
    };
    let value = |point: usize| {
        run.slots
            .get(point)
            .copied()
            .unwrap_or_else(|| after_128_s(point))
    };
    let fold = fine.div_ceil(MAX_POINTS).next_power_of_two();
    let run_ms = secs * 1_000;
    let points = fold_points(fine, SLOT as u32, run_ms, fold, combine, value)
        .into_iter()
        .map(|point| point.rounded())
        .collect();
    RunPoints {
        granularity_secs: SLOT as u32 * fold as u32,
        run_ms,
        points,
    }
}
