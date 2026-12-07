//! The memory curve of a class: what a job of the class would hold at each memory slot of its
//! age (2 s slots to 128 s, then spans of 32 s: [`crate::memory_slot`]), with the usual memory
//! margin, and what a running job of the class is still projected to hold at each slot ahead of
//! it. The job service books the remaining maximum
//! ([`MemoryCurve::remaining_max`]) of a class from its first kept run
//! ([`MemoryCurve::from_first_run`]) on its curve hosts, and reads the same figures in shadow
//! elsewhere (`docs/design/memory-over-time.md`). The remaining maximum of a job of age `a` is the
//! 90th percentile, by run, of what the kept runs that reached `a` still held from `a` on, with
//! the margin, never above the flat booking: a class whose many runs are small and few are large
//! charges a young job what most of its runs held, and charges more as the job outlives the small
//! runs. The per-slot memory shadow books a queued job and projects a running one by the same rows
//! ([`MemoryCurve::booking`] is the row at age 0, [`MemoryCurve::charge`] a slot of
//! [`MemoryCurve::ahead`]), so the shadow and the booking judge one rule.
//!
//! The curve is read from a memory [`Profile`] (MiB, each slot the largest second) and the
//! [`TailSpans`] kept beside it (each run's most in each span after 128 s), and is in bytes. All
//! arithmetic is integer, so every architecture agrees.

use std::collections::VecDeque;

use crate::MIB;
use crate::curve::{TAIL_SLOT, age_slot};
use crate::profile::{
    CHECK_RUNS, MEMORY_UNIT, MIN_SLOT_RUNS, Profile, RunSeries, by_run_p90, slot_values,
};
use crate::stored::{Reader, Writer};
use crate::summary::sized;
use crate::tail_spans::{MEMORY_SLOTS, TailSpans, memory_slot, memory_slot_ms};

/// What a class would hold at each slot of a job's age, and how many kept runs reached each slot.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MemoryCurve {
    booking: Vec<u64>,
    reach: Vec<usize>,
    top: Vec<u64>,
    remaining: Vec<u64>,
    flat_bytes: u64,
    /// At each memory slot ([`crate::memory_slot`]), the 90th percentile by run of what the kept
    /// runs that reached it held there, with the margin, never above the flat booking; 0 where
    /// none did or the percentile is 0: what [`MemoryCurve::ahead`] reads.
    held: Vec<u64>,
    /// At each memory slot, the kept runs that reached it.
    slot_reach: Vec<usize>,
}

impl MemoryCurve {
    /// The memory curve of `profile` (with `spans`, the class's [`TailSpans`]) at `at_ms` for a
    /// class whose flat memory booking is `flat_bytes`, as the per-slot memory shadow reads it;
    /// `None` while the profile has scored fewer than [`CHECK_RUNS`] runs (the booking waits for
    /// none: [`MemoryCurve::from_first_run`]). Its booking at each slot is the charge of a job at
    /// age 0 there ([`MemoryCurve::booking`]). Its `top` holds, at a slot that at least one kept
    /// run reached, the largest value of those runs (unweighted) with the same margin and never
    /// above `flat_bytes`, and `flat_bytes` where none did. Its remaining maximum at each slot is
    /// the 90th percentile by run of the kept runs' remaining peaks there
    /// ([`MemoryCurve::remaining_max`]).
    #[must_use]
    pub fn of(
        (profile, spans): (&Profile, &TailSpans),
        flat_bytes: u64,
        at_ms: u64,
    ) -> Option<Self> {
        let scored = profile.window().runs >= CHECK_RUNS;
        scored.then(|| Self::read((profile, spans), flat_bytes, at_ms))
    }

    /// The memory curve of `profile` (with `spans`, the class's [`TailSpans`]) at `at_ms` for a
    /// class whose flat memory booking is `flat_bytes`, from its first kept run, as the job
    /// service books it: read as
    /// [`MemoryCurve::of`] reads it, with no count of scored runs to wait for; `None` only for a
    /// profile that has kept no run. A slot one to nine kept runs of equal weight reached is
    /// charged the largest of what they still held with the margin
    /// ([`MemoryCurve::remaining_max`]), so one run is enough to charge a job.
    #[must_use]
    pub fn from_first_run(
        (profile, spans): (&Profile, &TailSpans),
        flat_bytes: u64,
        at_ms: u64,
    ) -> Option<Self> {
        let kept = profile.runs() > 0;
        kept.then(|| Self::read((profile, spans), flat_bytes, at_ms))
    }

    /// The curve of `profile` and `spans` at `at_ms` for a flat booking of `flat_bytes`, whatever
    /// its runs.
    fn read((profile, spans): (&Profile, &TailSpans), flat_bytes: u64, at_ms: u64) -> Self {
        let margined = |own: Option<u32>| {
            own.map_or(flat_bytes, |mib| {
                sized(u64::from(mib) * MIB).min(flat_bytes)
            })
        };
        let (starts, tail) = profile.remaining_p90s(at_ms);
        let mut reach = Vec::with_capacity(TAIL_SLOT + 1);
        let mut top = Vec::with_capacity(TAIL_SLOT + 1);
        for slot in 0..TAIL_SLOT {
            reach.push(profile.slot_runs(slot));
            top.push(margined(profile.slot_max(slot)));
        }
        reach.push(profile.tail_runs());
        top.push(margined(profile.tail_max()));
        let remaining = starts.into_iter().chain([tail]).map(margined).collect();
        let runs = profile.held_by_slot(at_ms, spans);
        let at_slot = |slot: usize| {
            runs.iter()
                .filter_map(move |(w, held)| Some((*held.get(slot)?, *w)))
        };
        let held = (0..MEMORY_SLOTS).map(|slot| {
            let p90 = by_run_p90(at_slot(slot).collect()).unwrap_or(0);
            let bytes = sized(u64::from(p90) * MIB).min(flat_bytes);
            if p90 == 0 { 0 } else { bytes }
        });
        let slot_reach = (0..MEMORY_SLOTS).map(|slot| at_slot(slot).count());
        let mut curve = Self {
            booking: Vec::new(),
            reach,
            top,
            remaining,
            flat_bytes,
            held: held.collect(),
            slot_reach: slot_reach.collect(),
        };
        curve.booking = curve.ahead(0);
        curve
    }

    /// What a job of the class is charged at memory slot `slot` ahead when it is placed: the
    /// charge of a job at age 0 there ([`MemoryCurve::ahead`] at age 0), so a queued job is booked
    /// by the same row as the one it adds to its host once placed. It is the 90th percentile, by
    /// run, of what the kept runs that reached that age held there (after 128 s, the most each
    /// held in the span), with the margin of the flat booking and never above it, at a slot one
    /// kept run reached as at one many did; 0 at a slot no kept run reached. A slot past the last
    /// ([`MEMORY_SLOTS`]) reads the last.
    #[must_use]
    pub fn booking(&self, slot: usize) -> u64 {
        self.booking[slot.min(MEMORY_SLOTS - 1)]
    }

    /// What a running job of this curve, `age_ms` old, is charged at memory slot `k` ahead (the
    /// milliseconds [`crate::memory_slot_ms`] gives from now): the most of the class's figure at
    /// each slot of the job's age that slot ahead covers (the 90th percentile, by run, of what the
    /// kept runs that reached that age held there, with the margin, never above the flat
    /// booking); the flat booking when no kept run reached the job's own age. A job partway into
    /// a slot of its age passes into the next within each slot ahead, so that slot charges it the
    /// larger of the two, and a peak that begins inside a slot ahead is never met uncharged. The
    /// memory shadow projects a host by the same rows the booking charges it by.
    #[must_use]
    pub fn charge(&self, age_ms: u64, k: usize) -> u64 {
        if self.slot_reach[memory_slot(age_ms)] == 0 {
            return self.flat_bytes;
        }
        let (start, end) = memory_slot_ms(k);
        let from = memory_slot(age_ms.saturating_add(start));
        let to = end.map_or(MEMORY_SLOTS - 1, |end| {
            memory_slot(age_ms.saturating_add(end).saturating_sub(1))
        });
        let ages = self.held.get(from..=to).unwrap_or_default();
        ages.iter().copied().max().unwrap_or(0)
    }

    /// Kept runs that reached `slot` (for [`TAIL_SLOT`], that lasted past 128 s); a slot past
    /// it reads [`TAIL_SLOT`].
    #[must_use]
    pub fn reach(&self, slot: usize) -> usize {
        self.reach[slot.min(TAIL_SLOT)]
    }

    /// The figure at `slot`: the booking (the 90th percentile by run of what the kept runs held
    /// there, with the margin) where at least [`MIN_SLOT_RUNS`] kept runs reached it, the
    /// largest of those runs with the margin where one to three did, and the flat booking where
    /// none did.
    fn figure(&self, slot: usize) -> u64 {
        if self.reach[slot] >= MIN_SLOT_RUNS {
            self.booking[slot]
        } else {
            self.top[slot]
        }
    }

    /// What a job `age_ms` old holds now, in bytes: the figure at its own slot (the booking, the
    /// 90th percentile by run, where at least [`MIN_SLOT_RUNS`] kept runs reached it, the
    /// largest of the one to three that did with the margin, never above flat), and the flat
    /// booking when none did (the job has outlived every kept run); never above its remaining
    /// maximum, so that what a job is charged is never below what it is taken to hold, and a
    /// reading above what the charges took the jobs to hold counts in full beside them.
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

    /// What a running job `age_ms` old is charged as still to hold at each of the
    /// [`MEMORY_SLOTS`] slots ahead of it ([`MemoryCurve::charge`] at each), in bytes: at each
    /// slot, the 90th percentile, by run, of what the kept runs that reached the job's age there
    /// held (each its decay weight; from 128 s on, the most each held in its span of 32 s), with
    /// the margin of the flat booking and never above it; 0 at a slot none of them reached (every
    /// such run had ended, and so will the job). One whose own age no kept run reached is charged
    /// the flat booking at every slot.
    ///
    /// The figure at a slot is what a job still running there holds: a run that had ended is not
    /// counted as holding nothing, since a job charged at that slot has not ended. A class whose
    /// runs are mostly short and a few long and large charges a young job what the long runs
    /// held at the ages only they reached: jobs of one class placed together are charged each
    /// as a run that lasts, so many of them do not fit a host on paper and then peak together.
    /// A job past the age at which its class's runs peaked is charged what they held after it,
    /// not their peak, and jobs whose peaks fall at different times ahead are charged each at
    /// its own time. It can be above the remaining maximum (which takes the percentile over every
    /// run that reached the job's slot) at a slot only the long runs reached. Its row at age 0 is
    /// the class's booking ([`MemoryCurve::booking`]).
    #[must_use]
    pub fn ahead(&self, age_ms: u64) -> Vec<u64> {
        (0..MEMORY_SLOTS).map(|k| self.charge(age_ms, k)).collect()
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
