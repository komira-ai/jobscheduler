//! The six checks a class passes to be booked its remaining maximum on the hosts that name it:
//! scored, shaped, held out, an exact peak, whole series and a bounded spread. While any fails
//! the class books flat.
//! All arithmetic is integer.

use crate::curve::SeriesWindow;
use crate::profile::{CHECK_RUNS, Profile};
use std::collections::VecDeque;

/// Check 5: at least this many of the last 16 runs carried a whole memory series.
pub const MIN_WHOLE_MEMORY_SERIES: usize = 12;
/// Check 6: the 95th percentile of the kept runs' peaks is at most this many times their median.
pub const MAX_SPREAD: u64 = 2;

/// For each of a class's last [`CHECK_RUNS`] runs: whether the curve before the run held it
/// (the run never held more than the remaining maximum charged from any age) and whether its
/// peak was within the maximum it would have been booked at its start. It is the window of
/// checks 3 and 4.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct HeldOutWindow {
    runs: VecDeque<(bool, bool)>,
}

impl HeldOutWindow {
    /// Records one run; the window keeps the last [`CHECK_RUNS`].
    pub fn push(&mut self, held: bool, under_peak: bool) {
        self.runs.push_back((held, under_peak));
        if self.runs.len() > CHECK_RUNS {
            self.runs.pop_front();
        }
    }

    /// The bytes the window's buffer holds.
    #[must_use]
    pub fn heap_bytes(&self) -> usize {
        self.runs.capacity() * size_of::<(bool, bool)>()
    }

    /// Runs in the window.
    pub fn runs(&self) -> usize {
        self.runs.len()
    }

    /// Runs in the window that held more than the curve charged them.
    pub fn misses(&self) -> usize {
        self.runs.iter().filter(|r| !r.0).count()
    }

    /// Runs in the window whose peak was above the maximum they would have been booked.
    pub fn over_peaks(&self) -> usize {
        self.runs.iter().filter(|r| !r.1).count()
    }
}

/// Whether the 95th percentile of `peaks` is at most [`MAX_SPREAD`] times their median, both
/// nearest-rank (rank `ceil(0.95 n)` and `ceil(0.5 n)`, 1-based, of the sorted peaks); `false`
/// for no peak.
pub fn spread_within(peaks: &[u32]) -> bool {
    let mut sorted = peaks.to_vec();
    sorted.sort_unstable();
    let n = sorted.len();
    let (Some(&p95), Some(&median)) = (
        (19 * n)
            .div_ceil(20)
            .checked_sub(1)
            .and_then(|i| sorted.get(i)),
        n.div_ceil(2).checked_sub(1).and_then(|i| sorted.get(i)),
    ) else {
        return false;
    };
    u64::from(p95) <= MAX_SPREAD * u64::from(median)
}

/// The six checks a class passes to be booked its remaining maximum; while any fails it books
/// flat.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MemoryChecks {
    /// Check 1: the profile scored [`CHECK_RUNS`] runs.
    pub scored: bool,
    /// Check 2: the profile is shaped.
    pub shaped: bool,
    /// Check 3: none of the last [`CHECK_RUNS`] runs held more than the curve charged it.
    pub held_out: bool,
    /// Check 4: none of the last [`CHECK_RUNS`] runs had a peak above the maximum it would have
    /// been booked.
    pub exact_peak: bool,
    /// Check 5: at least [`MIN_WHOLE_MEMORY_SERIES`] of the last [`CHECK_RUNS`] runs carried a
    /// whole memory series.
    pub series_whole: bool,
    /// Check 6: the 95th percentile of the kept runs' peaks is within [`MAX_SPREAD`] times
    /// their median.
    pub spread: bool,
}

impl MemoryChecks {
    /// The checks of `profile`, its series window and its held-out window.
    pub fn of(profile: &Profile, series: &SeriesWindow, held: &HeldOutWindow) -> Self {
        Self {
            scored: profile.window().runs == CHECK_RUNS,
            shaped: profile.shaped(),
            held_out: held.misses() == 0,
            exact_peak: held.over_peaks() == 0,
            series_whole: series.usable() >= MIN_WHOLE_MEMORY_SERIES,
            spread: spread_within(&profile.peaks()),
        }
    }

    /// Whether every check passes.
    pub fn pass(self) -> bool {
        self.scored
            && self.shaped
            && self.held_out
            && self.exact_peak
            && self.series_whole
            && self.spread
    }
}
