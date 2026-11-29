//! The booked CPU curve of a class: what a job of the class books at each 2 s slot of its
//! age, the margin it is widened by, the four checks that measure how well it fits, and what a
//! running job of the class is still charged at each slot ahead of it.
//!
//! A class books its curve from its first kept run. How many runs it has sets the curve's
//! margin, not whether it has one: with few runs each start slot books the largest of its
//! neighbours' ([`margin_slots`]), so a run whose burst lands a few seconds from where the
//! runs before it burst is still covered, and the window shrinks as runs are kept. A class
//! whose runs keep overrunning their predicted peak widens it again. The four checks
//! ([`Checks`]) gate nothing: they are measurements of the fit.
//!
//! The curve is read from a [`Profile`] in sixteenths of a core and booked in millicores.
//! All arithmetic is integer, so every architecture agrees.

use crate::profile::{CHECK_RUNS, MIN_SLOT_RUNS, Profile, SLOT_SECS, START_SLOTS};
use crate::stored::{Reader, Writer};
use std::collections::VecDeque;

/// The slots of a curve: the start slots of 2 s, then the slot from 128 s on.
pub const CURVE_SLOTS: usize = START_SLOTS + 1;
/// The slot from 128 s of age on.
pub const TAIL_SLOT: usize = START_SLOTS;
/// Check 3: at most this many of the last 16 scored runs overran their predicted peak. Each
/// overrun past it widens the class's margin by one slot ([`margin_slots`]).
pub const MAX_OVERRUNS: usize = 3;
/// A class of `n` kept runs widens each start slot by `WIDEN_RUNS / n` slots on either side,
/// rounded down: 8 slots (16 s) with one run, 4 with two, 2 with three or four, 1 with five to
/// eight, none from nine ([`margin_slots`]).
pub const WIDEN_RUNS: usize = 8;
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

/// How many slots on either side of each start slot `profile`'s curve takes the largest of:
/// [`WIDEN_RUNS`] over its kept runs (all of it for a profile with none), rounded down, and one
/// more for each overrun past [`MAX_OVERRUNS`] among its last scored runs
/// ([`Profile::overruns`]).
pub fn margin_slots(profile: &Profile) -> usize {
    WIDEN_RUNS / profile.runs().max(1) + profile.overruns().saturating_sub(MAX_OVERRUNS)
}

/// The four checks of a class's curve, measured at each pass and gating nothing: a class books
/// its curve whatever they say, and an overrunning one widens its margin.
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

/// What a class books at each slot of a job's age, how many kept runs reached each slot, and
/// the margin it was widened by.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Curve {
    booking: Vec<u64>,
    reach: Vec<usize>,
    margin: usize,
}

impl Curve {
    /// The curve of `profile` at `at_ms`, widened by [`margin_slots`]. Start slot `s` books the
    /// largest decayed mean ([`Profile::slot_mean`]) of the start slots from `s - margin` to
    /// `s + margin` that a kept run reached, held to `clamp`; when no run reached any of them
    /// (or every run that did is too old to weigh) it books `flat_millis` held to `clamp`. The
    /// mean, not the 90th percentile: booked for every class, a slot's 90th percentile sits near
    /// the class's burst wherever its bursts land, and books about three times what the runs
    /// use (`docs/design/placement-profiles-live.md` section 2). [`TAIL_SLOT`] books the mean past 128 s, held to
    /// `clamp`, while a kept run lasted past 128 s, else `flat_millis` so held; the margin does
    /// not reach it. A class with no kept run books `flat_millis` at every slot.
    pub fn of(profile: &Profile, flat_millis: u64, clamp: Clamp, at_ms: u64) -> Self {
        let flat = clamp.hold(flat_millis);
        let margin = margin_slots(profile);
        let means = profile.slot_means(at_ms);
        let mut booking = Vec::with_capacity(CURVE_SLOTS);
        let mut reach = Vec::with_capacity(CURVE_SLOTS);
        for s in 0..START_SLOTS {
            let near =
                &means[s.saturating_sub(margin)..=s.saturating_add(margin).min(START_SLOTS - 1)];
            let widest = near.iter().flatten().max();
            booking.push(widest.map_or(flat, |v| clamp.hold(millicores(*v))));
            reach.push(profile.slot_runs(s));
        }
        let tail = profile.tail(at_ms);
        booking.push(tail.map_or(flat, |v| clamp.hold(millicores(v))));
        reach.push(profile.tail_runs());
        Self {
            booking,
            reach,
            margin,
        }
    }

    /// The slots on either side of each start slot whose largest mean it books
    /// ([`margin_slots`] of its profile when it was made).
    pub fn margin(&self) -> usize {
        self.margin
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
    /// `flat_millis` throughout. One whose own slot fewer than [`MIN_SLOT_RUNS`] kept runs
    /// reached books the booking of the slot it will be in, unweighted: so few runs say nothing
    /// of how long it lives. Otherwise that booking is weighted by survival, the share of the
    /// runs that reached the job's slot that also reached that one, since the others had ended
    /// by then; a slot no run reached charges 0. Products are rounded up.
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
        if own < MIN_SLOT_RUNS {
            return self.booking(slot);
        }
        let product = u128::from(self.booking(slot)) * self.reach(slot) as u128;
        u64::try_from(product.div_ceil(own as u128)).unwrap_or(u64::MAX)
    }
}
