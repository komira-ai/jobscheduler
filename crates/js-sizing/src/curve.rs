//! The CPU curve of a class on the slot layout: what a job of the class books at each 2 s slot of
//! its age, the four checks that measure how well it fits, and what a running job of the class is
//! still charged at each slot ahead.
//!
//! The job service no longer places a job by this curve: a curve host's CPU is the exact sum of
//! its jobs' class curves, 128 points of one period each read at the job's own age
//! ([`crate::ClassCurve`], [`crate::HostSum`], `docs/design/curve-sum.md`). This slot curve is read
//! by the four checks ([`Checks`]), which measure the fit of a class's shape and gate nothing, and
//! by the replay of recorded days (`js-cpu-replay`), whose curve arm books by it.
//!
//! A class books its curve from its first kept run: each slot from the runs that reached it. More
//! runs only refine it; nothing turns it flat for want of runs, and nothing widens it. A curve that
//! is wrong is corrected by the host's reading, not by a margin.
//!
//! The curve is read from a [`Profile`] in sixteenths of a core and booked in millicores.
//! All arithmetic is integer, so every architecture agrees.

use crate::profile::{CHECK_RUNS, Profile, SLOT_SECS, START_SLOTS};
use crate::stored::{Reader, Writer};
use std::collections::VecDeque;

/// The slots of a curve: the start slots of 2 s, then the slot from 128 s on.
pub const CURVE_SLOTS: usize = START_SLOTS + 1;
/// The slot from 128 s of age on.
pub const TAIL_SLOT: usize = START_SLOTS;
/// Check 3: at most this many of the last 16 scored runs overran their predicted peak.
pub const MAX_OVERRUNS: usize = 3;
/// Check 4: at least this many of the last 16 runs carried a usable CPU series.
pub const MIN_USABLE_SERIES: usize = 12;

/// Milliseconds of one slot.
const SLOT_MS: u64 = SLOT_SECS as u64 * 1000;

/// The slot a job `age_ms` old is in: its age over 2 s, and [`TAIL_SLOT`] from 128 s on.
pub fn age_slot(age_ms: u64) -> usize {
    usize::try_from(age_ms / SLOT_MS).map_or(TAIL_SLOT, |s| s.min(TAIL_SLOT))
}

/// Whether each of a class's last [`CHECK_RUNS`] runs carried a usable CPU series (one
/// that was learned or that the profile chose not to learn, as opposed to one that was
/// missing or disagreed with the run's CPU time). It is check 4's window.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct SeriesWindow {
    runs: VecDeque<bool>,
}

impl SeriesWindow {
    /// Writes the window's stored form ([`crate::StoredClass`]): each run's flag, oldest first.
    pub(crate) fn write(&self, out: &mut Writer) {
        out.len(self.runs.len());
        self.runs.iter().for_each(|usable| out.flag(*usable));
    }

    /// Reads a window [`SeriesWindow::write`] wrote: at most [`CHECK_RUNS`] runs.
    pub(crate) fn read(input: &mut Reader<'_>) -> Option<Self> {
        Some(Self {
            runs: input.list(CHECK_RUNS, Reader::flag)?,
        })
    }

    /// Records one run; the window keeps the last [`CHECK_RUNS`].
    pub fn push(&mut self, usable: bool) {
        if self.runs.len() == CHECK_RUNS {
            self.runs.pop_front();
        }
        self.runs.push_back(usable);
    }

    /// The bytes the window holds outside itself: its buffer, by its capacity, which never
    /// grows past [`CHECK_RUNS`] runs.
    #[must_use]
    pub fn heap_bytes(&self) -> usize {
        self.runs.capacity() * size_of::<bool>()
    }

    /// Runs in the window whose series was usable.
    pub fn usable(&self) -> usize {
        self.runs.iter().filter(|&&u| u).count()
    }

    /// Runs in the window.
    pub fn runs(&self) -> usize {
        self.runs.len()
    }
}

/// The four checks of a class's curve, measured at each pass and gating nothing: a class books
/// its curve whatever they say.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Checks {
    /// Check 1: the profile scored [`CHECK_RUNS`] runs.
    pub scored: bool,
    /// Check 2: the profile's own shape rule holds (the curve's error is at most
    /// [`crate::FIT_PERMILLE`] per mille of flat's).
    pub shaped: bool,
    /// Check 3: at most [`MAX_OVERRUNS`] of the scored runs overran their predicted peak.
    pub calibrated: bool,
    /// Check 4: at least [`MIN_USABLE_SERIES`] of the last runs carried a usable series.
    pub usable: bool,
}

impl Checks {
    /// The four checks of `profile` and its `series` window.
    pub fn of(profile: &Profile, series: &SeriesWindow) -> Self {
        Self {
            scored: profile.window().runs == CHECK_RUNS,
            shaped: profile.shaped(),
            calibrated: profile.overruns() <= MAX_OVERRUNS,
            usable: series.usable() >= MIN_USABLE_SERIES,
        }
    }

    /// Whether all four hold (what the checks gated before they became measurements; still
    /// counted on `/metrics`).
    pub fn pass(self) -> bool {
        self.scored && self.shaped && self.calibrated && self.usable
    }
}

/// The bounds every slot of a curve is held to, in millicores.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Clamp {
    /// The least a slot books.
    pub least_millis: u64,
    /// The most a slot books (a share of the host).
    pub most_millis: u64,
}

impl Clamp {
    /// `min(max(x, least), most)`.
    fn hold(self, x: u64) -> u64 {
        x.max(self.least_millis).min(self.most_millis)
    }
}

/// Sixteenths of a core as millicores, rounded up: a booking never rounds below the use.
fn millicores(sixteenths: u32) -> u64 {
    (u64::from(sixteenths) * 1000).div_ceil(16)
}

/// What a class books at each slot of a job's age, and how many kept runs reached each slot.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Curve {
    booking: Vec<u64>,
    reach: Vec<usize>,
}

impl Curve {
    /// The curve of `profile` at `at_ms`. A start slot books the decayed mean of the kept runs
    /// that reached it ([`Profile::slot_mean`]), held to `clamp`, from the first such run; one no
    /// run reached (or whose runs are all too old to weigh) books `flat_millis` held to `clamp`.
    /// [`TAIL_SLOT`] books the mean past 128 s, held to `clamp`, from the first run that lasted
    /// past 128 s, else `flat_millis` so held. The mean, not the 90th percentile: booked for every
    /// class, a slot's 90th percentile sits near the class's burst wherever its runs' bursts land
    /// and books about three times what they use (`docs/design/placement-profiles-live.md`
    /// section 2). A class with no kept run books `flat_millis` at every slot.
    pub fn of(profile: &Profile, flat_millis: u64, clamp: Clamp, at_ms: u64) -> Self {
        let flat = clamp.hold(flat_millis);
        let means = profile.slot_means(at_ms);
        let mut booking = Vec::with_capacity(CURVE_SLOTS);
        let mut reach = Vec::with_capacity(CURVE_SLOTS);
        for (s, mean) in means.into_iter().enumerate() {
            booking.push(mean.map_or(flat, |v| clamp.hold(millicores(v))));
            reach.push(profile.slot_runs(s));
        }
        let tail = profile.tail(at_ms);
        booking.push(tail.map_or(flat, |v| clamp.hold(millicores(v))));
        reach.push(profile.tail_runs());
        Self { booking, reach }
    }

    /// The curve of a class that books one flat number, `flat_millis` at every slot, with the
    /// reach of `profile`'s slots: a running job of the class is then charged its flat number at
    /// each slot ahead some run of the class reached, and nothing from the slot every run had
    /// ended by ([`Curve::charge`]), where a flat charge held it at every slot for as long as it
    /// ran. A job booked flat still books `flat_millis` at every slot when it is placed.
    pub fn level(profile: &Profile, flat_millis: u64) -> Self {
        let mut reach: Vec<usize> = (0..START_SLOTS).map(|s| profile.slot_runs(s)).collect();
        reach.push(profile.tail_runs());
        Self {
            booking: vec![flat_millis; CURVE_SLOTS],
            reach,
        }
    }

    /// What a job books at `slot`; a slot past [`TAIL_SLOT`] reads [`TAIL_SLOT`].
    pub fn booking(&self, slot: usize) -> u64 {
        self.booking[slot.min(TAIL_SLOT)]
    }

    /// Kept runs that reached `slot` (for [`TAIL_SLOT`], that lasted past 128 s); a slot
    /// past it reads [`TAIL_SLOT`].
    pub fn reach(&self, slot: usize) -> usize {
        self.reach[slot.min(TAIL_SLOT)]
    }

    /// The largest booking over all slots.
    pub fn peak(&self) -> u64 {
        self.booking.iter().copied().max().unwrap_or(0)
    }

    /// What a running job of this curve, `age_ms` old, is charged `k` slots ahead
    /// (`k == TAIL_SLOT` and more mean from 128 s on). A job in the tail books the tail. A
    /// job whose own slot no kept run reached has outlived the recorded runs and books
    /// `flat_millis` throughout. Otherwise it is charged the booking of the slot it will be in,
    /// the mean of the runs still running there: a job charged at that slot is one still
    /// running, so a run that had ended is not counted as using nothing (weighting by the share
    /// of runs that lasted charged a young job of a class of mostly short runs a sliver of its
    /// long runs' use, and many such jobs fitted a host and ran together). A slot no run reached
    /// charges 0: every run had ended by then, and so will the job.
    pub fn charge(&self, age_ms: u64, k: usize, flat_millis: u64) -> u64 {
        let i = age_slot(age_ms);
        if i == TAIL_SLOT {
            return self.booking(TAIL_SLOT);
        }
        let own = self.reach(i);
        if own == 0 {
            return flat_millis;
        }
        let slot = i.saturating_add(k).min(TAIL_SLOT);
        if self.reach(slot) == 0 {
            return 0;
        }
        self.booking(slot)
    }
}
