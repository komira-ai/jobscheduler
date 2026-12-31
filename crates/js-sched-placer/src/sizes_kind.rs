//! The kind's curve, the CPU curve a job falls back to when neither its own class nor its target
//! class has one (`docs/design/placement-profiles-live.md`, "The kind's curve"), as flat sizing
//! falls back from a class to its kind (`docs/design/sizing.md`, section 7.8): the server's
//! `--placement-kind-curves`.
//!
//! A job's kind is the class its `size-fallback` label names ([`JobSizes::fallback_key_of`]).
//! While the kind mode is not [`KindCurves::Off`] and profiles are kept, every run is taught to
//! its kind's profiles as well as to its class's, so the kind's curve and its four checks measure
//! the kind itself, every target of it mixed. A job whose class has a curve (it has kept a CPU
//! run, [`JobSizes::ahead_of`]) is judged by its class's curve in every kind mode, and one whose
//! class has none by its target class's (its sibling actions') when that has one, else by its
//! target kind class's (its target's actions of its kind, `sizes_target.rs`), also in every kind
//! mode: the kind mixes the largest compiles with the smallest, and a new action is like its
//! siblings, not like its kind. One whose class, target class and target kind class have none,
//! whose kind has one, has that curve as its kind curve
//! ([`JobSizes::kind_curve_of`]): under [`KindCurves::Shadow`] it is judged by its flat figure as
//! before and the placement records the kind curve beside it
//! (`js_types::CpuPrediction::kind_curve`), for a report to lay against what the job used; under
//! [`KindCurves::On`] the kind curve is the curve it is judged by, as a class's curve is.
//!
//! Under [`KindCurves::On`] the kind's memory curve is read the same way, after the class's, its
//! target class's and its target kind class's: a job none of whose classes has a memory curve with
//! a point at its age (and none of which before the kind kept no run but measured a memory figure,
//! which ends the chain), whose kind has one, is charged the kind's memory curve at its age
//! ([`JobSizes::ahead_of`]), and one read by its target class's or target kind class's curve is
//! charged the kind's from where that ends (a job whose own
//! class has kept a run is read by that class alone, and by no kind's curve); under
//! [`KindCurves::Shadow`] and [`KindCurves::Off`] it is charged its flat memory figure.

use super::JobSizes;

/// Whether a job whose class, target class and target kind class have no CPU or memory curve falls
/// back to its kind's: the server's
/// `--placement-kind-curves`. Nothing of it is read under `--placement-curves off`, which keeps
/// no profiles.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum KindCurves {
    /// Teaches the kinds nothing and reads no kind curve.
    Off,
    /// Teaches each run to its kind's profiles too, and records with each placement the kind
    /// curve a job whose class and target class have no curve would have booked; books nothing by
    /// it.
    Shadow,
    /// Teaches as [`KindCurves::Shadow`] does, and a job whose class and target class have no
    /// curve books its kind's curve when the kind has one, as its class's would be booked: the
    /// default, so a job is booked by a curve from the first run of its kind.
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
}

#[cfg(test)]
#[path = "sizes_kind_tests.rs"]
mod tests;
