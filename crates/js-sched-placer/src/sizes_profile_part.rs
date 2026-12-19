//! What one dimension of a run came to when the history checked and learned it
//! ([`Part`], [`part`]), and what the check line logs of it ([`Shown`], [`Measured`]).

use js_sizing::{Checked, Profile, RunCurves, RunSeries, series_agrees};

use super::demand::{self, Squeeze};
use super::{ClassProfile, Read};

/// What one dimension (CPU or memory) of a run came to.
#[derive(Debug, Clone, Copy)]
pub(super) struct Part {
    /// `learned`, `not-learned`, `no-series`, `partial`, `disagrees` or `not-a-success`.
    pub(super) status: &'static str,
    /// What the check found; `None` when the run was not checked.
    pub(super) checked: Option<Checked>,
    /// The mean of the series as the run recorded it, before its host's squeeze was taken out
    /// ([`Squeeze::demand`]), in the profile's unit; `None` when the run was not checked, and
    /// for memory, whose series is learned as recorded.
    pub(super) recorded_mean: Option<u32>,
    /// How far over its cores the run's host was over the run, in thousandths
    /// ([`demand::permille`]); `None` when the run was not checked, and for memory.
    pub(super) squeeze_permille: Option<u64>,
}

impl Part {
    /// A dimension that was not checked, for `status`.
    pub(super) const fn skipped(status: &'static str) -> Self {
        Self {
            status,
            checked: None,
            recorded_mean: None,
            squeeze_permille: None,
        }
    }

    /// `self` with the mean of `read`, the series as the run recorded it, and the squeeze of its
    /// host over it, when the run was checked: what the check line logs beside the mean the
    /// class learned.
    pub(super) fn recorded(self, read: Option<&Read>, squeeze: Option<&Squeeze>) -> Self {
        let read = read.filter(|_| self.checked.is_some());
        Self {
            recorded_mean: read.and_then(Read::mean),
            squeeze_permille: read.map(|read| demand::permille(squeeze, read)),
            ..self
        }
    }
}

/// What a dimension logs: each field of its check, in the unit of the log, absent when the run
/// was not checked or the profile had nothing to predict from.
pub(super) struct Shown {
    pub(super) status: &'static str,
    pub(super) runs: Option<usize>,
    pub(super) shaped: Option<bool>,
    pub(super) mean: Option<u64>,
    pub(super) level: Option<u64>,
    pub(super) peak: Option<u64>,
    pub(super) predicted_peak: Option<u64>,
    pub(super) curve_error: Option<u64>,
    pub(super) flat_error: Option<u64>,
    pub(super) fit_permille: Option<u64>,
    pub(super) recorded_mean: Option<u64>,
    pub(super) squeeze_permille: Option<u64>,
}

impl Shown {
    /// `part` with each value in the unit `scale` converts the profile's to.
    pub(super) fn of(part: Part, scale: fn(u64) -> u64) -> Self {
        let checked = part.checked;
        let value = |sixteenths: u32| scale(u64::from(sixteenths));
        Self {
            status: part.status,
            runs: checked.map(|checked| checked.runs),
            shaped: checked.map(|checked| checked.shaped),
            mean: checked.map(|checked| value(checked.actual_mean)),
            level: checked
                .and_then(|checked| checked.predicted_level)
                .map(value),
            peak: checked.map(|checked| value(checked.actual_peak)),
            predicted_peak: checked
                .and_then(|checked| checked.predicted_peak)
                .map(value),
            curve_error: checked.and_then(|checked| checked.curve_error).map(scale),
            flat_error: checked.and_then(|checked| checked.flat_error).map(scale),
            fit_permille: checked.and_then(|checked| checked.window.fit_permille()),
            recorded_mean: part.recorded_mean.map(value),
            squeeze_permille: part.squeeze_permille,
        }
    }
}

/// What a class's check line says of its CPU curve after the run, beside the run's own check:
/// the measurements checks 3 and 4 are taken from, for tuning.
#[derive(Debug, Clone, Copy)]
pub(super) struct Measured {
    /// Its last scored runs that overran their predicted peak (check 3).
    pub(super) overruns: usize,
    /// Its last runs whose CPU series was usable (check 4).
    pub(super) usable: usize,
}

impl Measured {
    /// The measurements of `class`.
    pub(super) fn of(class: &ClassProfile) -> Self {
        Self {
            overruns: class.cpu.overruns(),
            usable: class.series.usable(),
        }
    }
}

/// A CPU value in sixteenths of a core as millicores.
pub(super) fn millicores(sixteenths: u64) -> u64 {
    sixteenths.saturating_mul(1000) / 16
}

/// Whether a CPU series of the status `status` is usable (check 4): it was learned, or the profile
/// chose not to learn it; not one that was missing, partial or disagreed with the run's CPU
/// time, nor a run that was no success.
pub(super) fn usable(status: &str) -> bool {
    matches!(status, "learned" | "not-learned")
}

/// A memory value, which the log gives in the profile's own unit (MiB).
pub(super) fn mebibytes(value: u64) -> u64 {
    value
}

/// Whether a CPU series agrees with the run's exact CPU time, in microseconds; a run with no
/// usage has none to agree with.
pub(super) fn cpu_agrees(series: RunSeries<'_>, usage_usec: Option<u64>) -> bool {
    usage_usec.is_some_and(|usec| series_agrees(series, usec))
}

/// A memory series has no exact figure to agree with.
pub(super) fn memory_agrees(_: RunSeries<'_>, _: Option<u64>) -> bool {
    true
}

/// The series `read` holds, as the learner reads it.
pub(super) fn series_of(read: &Read) -> RunSeries<'_> {
    RunSeries {
        granularity_secs: read.granularity_secs,
        points: &read.points,
        run_usec: read.run_usec,
    }
}

/// Checks `read` against `profile`, then learns it as `clean` or not (`ended_ms` is when the run
/// ended), unless the series is missing, partial or disagrees with `usage_usec`; a run `squeeze`
/// says its host squeezed is checked and learned as it would have run with room for it
/// ([`Squeeze::demand`]). A run the profile learns is learned by `curves` too, as the profile
/// learned it (the same series, the same end), so that they keep the same runs.
pub(super) fn part(
    (profile, curves): (&mut Profile, &mut RunCurves),
    read: Option<&Read>,
    (ended_ms, clean): (u64, bool),
    usage_usec: Option<u64>,
    agrees: fn(RunSeries<'_>, Option<u64>) -> bool,
    squeeze: Option<&Squeeze>,
) -> Part {
    let Some(read) = read else {
        return Part::skipped("no-series");
    };
    if read.partial {
        return Part::skipped("partial");
    }
    if !agrees(series_of(read), usage_usec) {
        return Part::skipped("disagrees");
    }
    let demanded = squeeze.and_then(|squeeze| squeeze.demand(read));
    let series = series_of(demanded.as_ref().unwrap_or(read));
    let checked = profile.check_and_learn(series, ended_ms, clean);
    let status = if checked.learned {
        curves.learn(series, ended_ms);
        "learned"
    } else {
        "not-learned"
    };
    Part {
        status,
        checked: Some(checked),
        recorded_mean: None,
        squeeze_permille: None,
    }
}
