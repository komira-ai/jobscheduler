//! The kind's curve, the CPU curve a job falls back to when its own class has none
//! (`docs/design/placement-profiles-live.md`, "The kind's curve"), as flat sizing falls back
//! from a class to its kind (`docs/design/sizing.md`, section 7.8): the server's
//! `--placement-kind-curves`.
//!
//! A job's kind is the class its `size-fallback` label names ([`JobSizes::fallback_key_of`]).
//! While the kind mode is not [`KindCurves::Off`] and profiles are kept, every run is taught to
//! its kind's profiles as well as to its class's, so the kind's curve and its four checks measure
//! the kind itself, every target of it mixed. A job whose class has a curve (it has kept a CPU
//! run, [`JobSizes::curve_of`]) books its class's curve in every kind mode. One whose class has
//! none, whose kind has one, has that curve as its kind curve ([`JobCurve::kind`]): under
//! [`KindCurves::Shadow`] it books flat as before and
//! the placement records the kind curve beside it (`js_types::CpuPrediction::kind_curve`), for a
//! report to lay against what the job used; under [`KindCurves::On`] the kind curve is the curve
//! it books, judged and charged as a class's curve is. Memory curves stay the class's own.

use js_sizing::{Curve, Key};
use js_types::sched::FarmTime;

use super::JobSizes;

/// Whether a job whose class has no CPU curve falls back to its kind's: the server's
/// `--placement-kind-curves`. Nothing of it is read under `--placement-curves off`, which keeps
/// no profiles.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum KindCurves {
    /// Teaches the kinds nothing and reads no kind curve.
    Off,
    /// Teaches each run to its kind's profiles too, and records with each placement the kind
    /// curve a job whose class has no curve would have booked; books nothing by it.
    Shadow,
    /// Teaches as [`KindCurves::Shadow`] does, and a job whose class has no curve books its
    /// kind's curve when the kind has one, as its class's would be booked: the default, so a job
    /// is booked by a curve from the first run of its kind.
    #[default]
    On,
}

impl KindCurves {
    /// The word the server's flag and file give this mode: `off`, `shadow` or `on`.
    #[must_use]
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Off => "off",
            Self::Shadow => "shadow",
            Self::On => "on",
        }
    }

    /// The mode `word` names: exactly `off`, `shadow` or `on`; `None` for any other.
    #[must_use]
    pub fn parse(word: &str) -> Option<Self> {
        match word {
            "off" => Some(Self::Off),
            "shadow" => Some(Self::Shadow),
            "on" => Some(Self::On),
            _ => None,
        }
    }
}

/// The CPU curves of a job that left its CPU at 0 ([`JobSizes::job_curve`]).
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct JobCurve {
    /// The curve it books: its class's when it has one; else, under [`KindCurves::On`], its
    /// kind's when that has one; else none, and it books flat.
    pub(crate) booked: Option<Curve>,
    /// Its kind's curve, when its class has no curve and its kind has one, under
    /// [`KindCurves::Shadow`] and [`KindCurves::On`]; under `on` it is `booked` too.
    pub(crate) kind: Option<Curve>,
}

impl JobSizes {
    /// This history with the kind mode `kinds` ([`KindCurves`]).
    #[must_use]
    pub(crate) fn with_kind_curves(mut self, kinds: KindCurves) -> Self {
        self.kind_curves = kinds;
        self
    }

    /// The kind mode ([`KindCurves`]).
    pub(crate) fn kind_curves(&self) -> KindCurves {
        self.kind_curves
    }

    /// Whether each run is taught to its kind's profiles too: the kind mode is not
    /// [`KindCurves::Off`].
    pub(super) fn teaches_kinds(&self) -> bool {
        self.kind_curves != KindCurves::Off
    }

    /// The CPU curves of a job of the class `key` whose kind is `kind` (`None` when it names
    /// none) and whose flat CPU is `flat_millis`, at `now` ([`JobCurve`]): the class's curve
    /// ([`JobSizes::curve_of`]) when it has one; else its kind's when that has one, booked under
    /// [`KindCurves::On`] alone.
    pub(crate) fn job_curve(
        &self,
        key: &Key,
        kind: Option<&Key>,
        flat_millis: u64,
        now: FarmTime,
    ) -> JobCurve {
        if let Some(class) = self.curve_of(key, flat_millis, now) {
            return JobCurve {
                booked: Some(class),
                kind: None,
            };
        }
        let kind = kind
            .filter(|_| self.teaches_kinds())
            .and_then(|kind| self.curve_of(kind, flat_millis, now));
        let booked = kind.clone().filter(|_| self.kind_curves == KindCurves::On);
        JobCurve { booked, kind }
    }
}

#[cfg(test)]
#[path = "sizes_kind_tests.rs"]
mod tests;
