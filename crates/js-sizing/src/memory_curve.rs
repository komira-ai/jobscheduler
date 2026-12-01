//! The memory curve of a class: what a job of the class would hold at each 2 s slot of its age,
//! with the usual memory margin, and what a running job of the class is still projected to hold
//! at each slot ahead of it. The job service books the remaining maximum
//! ([`MemoryCurve::remaining_max`]) of a class from its first kept run
//! ([`MemoryCurve::from_first_run`]) on its curve hosts, and reads the same figures in shadow
//! elsewhere (`docs/design/memory-over-time.md`). The remaining maximum of a job of age `a` is the
//! 90th percentile, by run, of what the kept runs that reached `a` still held from `a` on, with
//! the margin, never above the flat booking: a class whose many runs are small and few are large
//! charges a young job what most of its runs held, and charges more as the job outlives the small
//! runs. The placer books a running job's full curve from its age ([`MemoryCurve::ahead`]): at
//! each slot ahead, the same percentile of what those runs held at that slot, so a job is charged
//! its peak only at the slots its class's runs held it, and a job queued beside it is charged its
//! own curve from age 0.
//!
//! The curve is read from a memory [`Profile`] (MiB, each slot the largest second) and is in
//! bytes. All arithmetic is integer, so every architecture agrees.

use std::collections::VecDeque;

use crate::MIB;
use crate::curve::{CURVE_SLOTS, TAIL_SLOT, age_slot};
use crate::profile::{
    CHECK_RUNS, HeldRun, MEMORY_UNIT, MIN_SLOT_RUNS, Profile, RunSeries, by_run_p90, slot_values,
};
use crate::stored::{Reader, Writer};
use crate::summary::sized;

/// What a class would hold at each slot of a job's age, and how many kept runs reached each slot.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MemoryCurve {
    booking: Vec<u64>,
    reach: Vec<usize>,
    top: Vec<u64>,
    remaining: Vec<u64>,
    flat_bytes: u64,
    /// The kept runs, each with what it held at each slot and its decay weight, for
    /// [`MemoryCurve::ahead`].
    runs: Vec<HeldRun>,
}

impl MemoryCurve {
    /// The memory curve of `profile` at `at_ms` for a class whose flat memory booking is
    /// `flat_bytes`, as the per-slot memory shadow reads it; `None` while the profile has scored
    /// fewer than [`CHECK_RUNS`] runs (the booking waits for none: [`MemoryCurve::from_first_run`]). A start slot holds the load-weighted 90th percentile
    /// of its runs' largest second ([`Profile::slot_p90`]) and [`TAIL_SLOT`] that of their peaks
    /// after 128 s ([`Profile::tail_p90`]), each with the margin of the flat memory booking
    /// (`1.2 x p90 + 128 MiB`), while at least [`MIN_SLOT_RUNS`] kept runs reached it; else, and
    /// never above, `flat_bytes`. Its `top` holds, at a slot that at least one kept run reached,
    /// the largest value of those runs (unweighted) with the same margin and never above
    /// `flat_bytes`, and `flat_bytes` where none did. Its remaining maximum at each slot is the
    /// 90th percentile by run of the kept runs' remaining peaks there
    /// ([`MemoryCurve::remaining_max`]).
    #[must_use]
    pub fn of(profile: &Profile, flat_bytes: u64, at_ms: u64) -> Option<Self> {
        let scored = profile.window().runs >= CHECK_RUNS;
        scored.then(|| Self::read(profile, flat_bytes, at_ms))
    }

    /// The memory curve of `profile` at `at_ms` for a class whose flat memory booking is
    /// `flat_bytes`, from its first kept run, as the job service books it: read as
    /// [`MemoryCurve::of`] reads it, with no count of scored runs to wait for; `None` only for a
    /// profile that has kept no run. A slot one to nine kept runs of equal weight reached is
    /// charged the largest of what they still held with the margin
    /// ([`MemoryCurve::remaining_max`]), so one run is enough to charge a job.
    #[must_use]
    pub fn from_first_run(profile: &Profile, flat_bytes: u64, at_ms: u64) -> Option<Self> {
        let kept = profile.runs() > 0;
        kept.then(|| Self::read(profile, flat_bytes, at_ms))
    }

    /// The curve of `profile` at `at_ms` for a flat booking of `flat_bytes`, whatever its runs.
    fn read(profile: &Profile, flat_bytes: u64, at_ms: u64) -> Self {
        let margined = |own: Option<u32>| {
            own.map_or(flat_bytes, |mib| {
                sized(u64::from(mib) * MIB).min(flat_bytes)
            })
        };
        let held = |own: Option<u32>, runs: usize| margined(own.filter(|_| runs >= MIN_SLOT_RUNS));
        let (starts, tail) = profile.remaining_p90s(at_ms);
        let mut booking = Vec::with_capacity(CURVE_SLOTS);
        let mut reach = Vec::with_capacity(CURVE_SLOTS);
        let mut top = Vec::with_capacity(CURVE_SLOTS);
        for (slot, own) in profile.slot_p90s(at_ms).into_iter().enumerate() {
            let runs = profile.slot_runs(slot);
            booking.push(held(own, runs));
            reach.push(runs);
            top.push(margined(profile.slot_max(slot)));
        }
        let runs = profile.tail_runs();
        booking.push(held(profile.tail_p90(at_ms), runs));
        reach.push(runs);
        top.push(margined(profile.tail_max()));
        let remaining = starts.into_iter().chain([tail]).map(margined).collect();
        Self {
            booking,
            reach,
            top,
            remaining,
            flat_bytes,
            runs: profile.held_runs(at_ms),
        }
    }

    /// What a job of the class would hold at `slot` of its age; a slot past [`TAIL_SLOT`] reads
    /// [`TAIL_SLOT`].
    #[must_use]
    pub fn booking(&self, slot: usize) -> u64 {
        self.booking[slot.min(TAIL_SLOT)]
    }

    /// What a running job of this curve, `age_ms` old, is projected to hold `k` slots ahead
    /// (`k == TAIL_SLOT` and more mean from 128 s on). A job in the tail holds the tail at every
    /// slot. A job whose own slot fewer than [`MIN_SLOT_RUNS`] kept runs reached has outlived the
    /// recorded runs and holds the flat booking at every slot. Otherwise it holds the booking of
    /// the slot it will be in, and nothing at a slot no kept run reached: every run of the class
    /// had ended by then. Unlike a CPU charge, it is not weighted by the share of runs still
    /// running: memory a job may still hold is held in full.
    #[must_use]
    pub fn charge(&self, age_ms: u64, k: usize) -> u64 {
        let own = age_slot(age_ms);
        if own == TAIL_SLOT {
            return self.booking(TAIL_SLOT);
        }
        if self.reach[own] < MIN_SLOT_RUNS {
            return self.flat_bytes;
        }
        let slot = own.saturating_add(k).min(TAIL_SLOT);
        if self.reach[slot] == 0 {
            0
        } else {
            self.booking(slot)
        }
    }

    /// Kept runs that reached `slot` (for [`TAIL_SLOT`], that lasted past 128 s); a slot past
    /// it reads [`TAIL_SLOT`].
    #[must_use]
    pub fn reach(&self, slot: usize) -> usize {
        self.reach[slot.min(TAIL_SLOT)]
    }

    /// The figure at `slot`: the booking where at least [`MIN_SLOT_RUNS`] kept runs reached it,
    /// the largest of those runs with the margin where one to three did, and the flat booking
    /// where none did.
    fn figure(&self, slot: usize) -> u64 {
        if self.reach[slot] >= MIN_SLOT_RUNS {
            self.booking[slot]
        } else {
            self.top[slot]
        }
    }

    /// What a job `age_ms` old holds now, in bytes: the figure at its own slot (the booking
    /// where at least [`MIN_SLOT_RUNS`] kept runs reached it, the largest of the one to three
    /// that did with the margin, never above flat), and the flat booking when none did (the job
    /// has outlived every kept run); never above its remaining maximum, so that what a job is
    /// charged is never below what it is taken to hold, and a reading above what the charges
    /// took the jobs to hold counts in full beside them.
    #[must_use]
    pub fn present(&self, age_ms: u64) -> u64 {
        self.figure(age_slot(age_ms))
            .min(self.remaining_max(age_ms))
    }

    /// The most a job `age_ms` old is charged as still to hold from now on, in bytes: the 90th
    /// percentile, by run (each its decay weight), of the remaining peaks of the kept runs that
    /// reached its own slot (a run's remaining peak is its largest value from that slot to its
    /// end; in the tail, its peak after 128 s), with the margin of the flat booking; the flat
    /// booking when no kept run reached its own slot. Never above the flat booking.
    ///
    /// It is the percentile, not the largest: in a class whose many runs hold little and few
    /// hold much, a young job is charged what most of its class's runs held, and as it outlives
    /// the small runs the runs that reached its age are the large ones, so its charge rises to
    /// theirs. With fewer than ten kept runs of equal weight at its slot it is the largest of
    /// them. A job that holds more than its charge shows in its host's reading, which the
    /// placer counts beside the charges.
    #[must_use]
    pub fn remaining_max(&self, age_ms: u64) -> u64 {
        let own = age_slot(age_ms);
        if self.reach[own] == 0 {
            return self.flat_bytes;
        }
        self.remaining[own]
    }

    /// What a running job of this curve, `age_ms` old, is charged at each of the [`CURVE_SLOTS`]
    /// slots ahead of it (2 s each; the last stands for every slot from 128 s ahead on, where
    /// every figure is the tail's), in bytes: its full memory curve from its age. At slot `k` it
    /// is the 90th percentile, by run (each its decay weight, nearest rank, as
    /// [`MemoryCurve::remaining_max`] takes it), of what the kept runs that reached the job's own
    /// slot held at the slot of its age it will then be in: their value at a start slot, their
    /// peak after 128 s at [`TAIL_SLOT`], and nothing once a run had ended. That figure carries
    /// the margin of the flat booking and is never above it; it is 0 where the percentile falls
    /// on runs that had ended. A run's value at a slot is at most its remaining peak there, so no
    /// slot is above the job's remaining maximum. A job in the tail is charged its remaining
    /// maximum at every slot (the tail is one figure, the 90th percentile of the peaks after
    /// 128 s), and a job whose own slot no kept run reached the flat booking at every slot.
    ///
    /// A slot past the end of nine in ten of the runs (by weight) is charged 0, though the job may
    /// be one of the long runs: as the job outlives the short runs, the runs that reached its age
    /// are the long ones and its row rises to theirs, as its remaining maximum does, and what it
    /// holds meanwhile shows in its host's reading.
    ///
    /// It costs one pass over the kept runs (at most [`crate::MAX_RUNS`]) and one sort of them
    /// per slot from the job's own to [`TAIL_SLOT`]: at most [`CURVE_SLOTS`] sorts of
    /// [`crate::MAX_RUNS`] values.
    #[must_use]
    pub fn ahead(&self, age_ms: u64) -> Vec<u64> {
        let own = age_slot(age_ms);
        if own == TAIL_SLOT || self.reach[own] == 0 {
            return vec![self.remaining_max(age_ms); CURVE_SLOTS];
        }
        let reached: Vec<&HeldRun> = self
            .runs
            .iter()
            .filter(|run| run.slots.len() > own)
            .collect();
        let held_at = |slot: usize| {
            let samples = reached.iter().map(|run| (run.at(slot), run.weight));
            by_run_p90(samples.collect()).map_or(0, |mib| self.margined(mib))
        };
        let figures: Vec<u64> = (own..=TAIL_SLOT).map(held_at).collect();
        let tail = figures.last().copied().unwrap_or(self.flat_bytes);
        let at = |k: usize| figures.get(k).copied().unwrap_or(tail);
        (0..CURVE_SLOTS).map(at).collect()
    }

    /// `mib` with the margin of the flat booking, never above it; 0 for 0 (a run that had
    /// ended holds nothing).
    fn margined(&self, mib: u32) -> u64 {
        if mib == 0 {
            return 0;
        }
        sized(u64::from(mib) * MIB).min(self.flat_bytes)
    }

    /// The remaining maximum of a job just started.
    #[must_use]
    pub fn age0(&self) -> u64 {
        self.remaining_max(0)
    }

    /// Whether `run`, a finished run of the class, held more at some age than this curve (the
    /// class's curve before it learned the run) had charged it from there on. Its slots are
    /// walked in age order (its start slots, then [`TAIL_SLOT`] with its peak after 128 s when
    /// it lasted past it); the charge is the smallest remaining maximum
    /// ([`MemoryCurve::remaining_max`]) over the slots walked so far, where a slot no kept run
    /// reached leaves the charge as it was (the run outlived every kept run, and only memory
    /// that then rose above what it was charged counts). The run misses when its value, in
    /// bytes, is above the charge at some slot. A series with no point never misses.
    #[must_use]
    pub fn misses(&self, run: RunSeries<'_>) -> bool {
        let Some((slots, tail)) = slot_values(MEMORY_UNIT, run) else {
            return false;
        };
        let walked = slots
            .into_iter()
            .enumerate()
            .chain(tail.map(|peak| (TAIL_SLOT, peak)));
        let mut charge = self.flat_bytes;
        for (slot, value) in walked {
            if self.reach[slot] > 0 {
                charge = charge.min(self.remaining[slot]);
            }
            if u64::from(value) * MIB > charge {
                return true;
            }
        }
        false
    }
}

/// Check 3's window of a class's memory (`docs/design/memory-over-time.md`, section 4): whether
/// each of its last [`CHECK_RUNS`] scored runs held more memory than its class charged it before
/// it. While its window holds a miss the per-slot memory shadow reads no curve for the class (the
/// booking by remaining maximum reads it for no gate). The caller judges each run: one
/// its class booked flat that ran to its end passes, and one its host's memory ended misses when
/// it held more than its charge up to the end.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct HeldOut {
    missed: VecDeque<bool>,
}

impl HeldOut {
    /// Writes the window's stored form ([`crate::StoredClass`]): each scored run's flag, oldest
    /// first.
    pub(crate) fn write(&self, out: &mut Writer) {
        out.len(self.missed.len());
        self.missed.iter().for_each(|missed| out.flag(*missed));
    }

    /// Reads a window [`HeldOut::write`] wrote: at most [`CHECK_RUNS`] scored runs.
    pub(crate) fn read(input: &mut Reader<'_>) -> Option<Self> {
        Some(Self {
            missed: input.list(CHECK_RUNS, Reader::flag)?,
        })
    }

    /// Records one scored run, `missed` when it held more than its charge; the window keeps the
    /// last [`CHECK_RUNS`].
    pub fn push(&mut self, missed: bool) {
        if self.missed.len() == CHECK_RUNS {
            self.missed.pop_front();
        }
        self.missed.push_back(missed);
    }

    /// The bytes the window holds outside itself: its buffer, by its capacity, which never
    /// grows past [`CHECK_RUNS`] runs.
    #[must_use]
    pub fn heap_bytes(&self) -> usize {
        self.missed.capacity() * size_of::<bool>()
    }

    /// Runs in the window that held more than their charge.
    #[must_use]
    pub fn misses(&self) -> usize {
        self.missed.iter().filter(|&&missed| missed).count()
    }

    /// Whether the check holds: no run in the window held more than its charge. A memory overrun
    /// is a kill risk, so no miss is allowed.
    #[must_use]
    pub fn pass(&self) -> bool {
        self.misses() == 0
    }
}
