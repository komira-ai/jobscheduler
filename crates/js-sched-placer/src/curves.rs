//! The settings and the view of the live curve mode, `--placement-curves on`
//! (`docs/design/placement-profiles-live.md`): which hosts book by curve
//! (`server.curve_hosts`), which of them book memory by each job's memory curve at its age, slot
//! by slot (`server.memory_curve_hosts`, `docs/design/memory-over-time.md`), and what `/metrics`
//! reads of it and of the memory shadow. The memory shadow runs under `shadow` and `on` and books
//! nothing; the memory curves book memory on the named hosts under `on`. A job whose class books by
//! its CPU curve is placed only where its curve fits, however long it waits: no wait bound turns
//! it flat.

use std::collections::{BTreeMap, BTreeSet};

use js_types::HostId;

use crate::sizes::KindCurves;
use crate::telemetry::RatioHistogram;

/// The hosts whose jobs are booked by curve under [`crate::sizes::Curves::On`]: those named,
/// or every host when none is named.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CurveHosts(BTreeSet<HostId>);

impl CurveHosts {
    /// The hosts `named` names; every host when it names none.
    #[must_use]
    pub fn new(named: BTreeSet<HostId>) -> Self {
        Self(named)
    }

    /// Whether `host` books by curve: it is named, or no host is.
    #[must_use]
    pub fn books(&self, host: &HostId) -> bool {
        self.0.is_empty() || self.0.contains(host)
    }
}

/// The hosts whose memory is booked by each job's memory curve at its age, slot by slot, under
/// [`crate::sizes::Curves::On`] (`docs/design/memory-over-time.md`, section 5), among the hosts
/// that book CPU by curve: those named, or every host when none is named.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct MemoryCurveHosts(BTreeSet<HostId>);

impl MemoryCurveHosts {
    /// The hosts `named` names; every host when it names none.
    #[must_use]
    pub fn new(named: BTreeSet<HostId>) -> Self {
        Self(named)
    }

    /// Whether `host` books memory by its jobs' memory curves under [`crate::sizes::Curves::On`]: it
    /// is named, or no host is.
    #[must_use]
    pub fn books(&self, host: &HostId) -> bool {
        self.0.is_empty() || self.0.contains(host)
    }

    /// The hosts named, in id order.
    pub fn named(&self) -> impl Iterator<Item = &HostId> {
        self.0.iter()
    }
}

/// The settings of the live curve mode, read once at the server's start; by default, every
/// host books by curve, and a class with no curve books its kind's when the kind has one
/// ([`KindCurves::On`]).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CurveSettings {
    /// The hosts that book by curve.
    pub hosts: CurveHosts,
    /// Whether a class with no curve falls back to its kind's
    /// (`--placement-kind-curves`).
    pub kinds: KindCurves,
    /// The hosts, among those that book CPU by curve, whose memory is booked by each job's memory
    /// curve at its age, slot by slot; every such host by default.
    pub memory_hosts: MemoryCurveHosts,
}

/// What `/metrics` reads of the curve mode: how many classes book their curve and how many book
/// flat, how many pass each of the four checks, and the fullest booked slot of each curve host
/// at the last walk. Under [`crate::sizes::Curves::Shadow`] the classes are counted and no host
/// has a peak, as nothing is booked by curve; none is read under [`crate::sizes::Curves::Off`].
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CurveView {
    /// Classes whose CPU profile has kept a run, which book their curve under
    /// [`crate::sizes::Curves::On`]; a kind's profile counts as the class it is keyed as.
    pub curve_classes: u64,
    /// Classes with a profile that has kept no CPU run, which book their flat number.
    pub flat_classes: u64,
    /// How many classes with a profile pass each of the four checks, which measure their curves
    /// and gate none of them.
    pub checks: ClassChecks,
    /// The fullest slot of each curve host's booked curve, in millicores, as the last walk
    /// found it; empty under [`crate::sizes::Curves::Shadow`].
    pub host_peaks: BTreeMap<HostId, u64>,
    /// Classes whose memory profile has kept a run, whose running jobs are charged their remaining
    /// maximum on the hosts [`CurveSettings::memory_hosts`] books under
    /// [`crate::sizes::Curves::On`] (`docs/design/memory-over-time.md`, section 2).
    pub memory_curve_classes: u64,
    /// Classes with a profile that has kept no memory run, whose jobs are charged their flat
    /// memory booking.
    pub memory_flat_classes: u64,
    /// How many classes with a profile pass each of the six memory checks, which measure their
    /// memory curves and gate none of them.
    pub memory_checks: MemoryClassChecks,
}

/// How many classes with a profile pass each of the six checks of their memory curve
/// (`js_sizing::MemoryChecks`, `docs/design/memory-over-time.md` section 4), and all six; they
/// measure the curves and gate none.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct MemoryClassChecks {
    /// Check 1: the memory profile scored 16 runs.
    pub scored: u64,
    /// Check 2: the curve's error is at most 80% of the flat line's.
    pub shaped: u64,
    /// Check 3: none of the last 16 runs held more than its remaining maximum.
    pub held_out: u64,
    /// Check 4: none of the last 16 runs' exact peak passed its age-0 charge.
    pub exact_peak: u64,
    /// Check 5: at least 12 of the last 16 runs recorded a whole memory series.
    pub series_whole: u64,
    /// Check 6: the 95th percentile of the kept runs' peaks is at most twice their median.
    pub spread: u64,
    /// All six, and no run its host's memory ended above its booking among the last 16.
    pub all: u64,
}

/// How many classes with a profile pass each of the four checks of their CPU curve
/// (`js_sizing::Checks`), and all four.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct ClassChecks {
    /// Check 1: the profile scored 16 runs.
    pub scored: u64,
    /// Check 2: the curve's error is at most 80% of the flat line's.
    pub shaped: u64,
    /// Check 3: at most 3 of the last 16 scored runs overran their predicted peak.
    pub calibrated: u64,
    /// Check 4: at least 12 of the last 16 runs carried a usable CPU series.
    pub usable: u64,
    /// All four.
    pub all: u64,
}

/// What `/metrics` reads of the memory shadow under `--placement-curves shadow` and `on`
/// (`docs/design/placement-profiles-live.md`, "Memory over time, in shadow"): how each placement
/// compared with what a booking that follows the classes' memory curves would have done, and
/// how each host's projected memory compared with what its readings then showed. Every count is
/// since the server started; nothing in it places a job.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct MemoryShadowView {
    /// Placements the memory curve would have made at the same walk: it fitted the host the flat
    /// booking chose, and fitted no host the flat memory booking refused at an earlier walk.
    pub same: u64,
    /// Placements the memory curve would have made sooner: at an earlier walk it fitted a host
    /// the flat memory booking refused, while the job was placed nowhere.
    pub sooner: u64,
    /// Placements the memory curve would not have made: its projection of the host the flat
    /// booking chose, with the job's curve added, was over the host's memory at some slot.
    pub later: u64,
    /// Of the placements counted in [`MemoryShadowView::later`], those on a host whose memory
    /// the walk judged by each running job's memory charge under `--placement-curves on`: the
    /// charge admitted the job and the shadow's projection refused it. The two charge a job by
    /// one rule, so a count here is a class the shadow books flat (before its profile has scored
    /// sixteen runs, or while its held-out check holds a miss) or a defect in one of the two
    /// tables, not a second opinion.
    pub on_admitted_shadow_refused: u64,
    /// The sum, over the placements counted in [`MemoryShadowView::sooner`], of the time from
    /// the first walk the memory curve fitted a host to the placement, in milliseconds.
    pub sooner_ms: u64,
    /// Placements a booking by each running job's remaining maximum
    /// (`docs/design/memory-over-time.md`, section 2) would have made at the same walk, judged
    /// as [`MemoryShadowView::same`] is, with that booking in place of the per-slot curve.
    pub remaining_same: u64,
    /// Placements the remaining maximum would have made sooner: at an earlier walk it fitted a
    /// host the flat memory booking refused, while the job was placed nowhere.
    pub remaining_sooner: u64,
    /// Placements the remaining maximum would not have made: the host the flat booking chose
    /// was over its memory by it.
    pub remaining_later: u64,
    /// The sum, over the placements counted in [`MemoryShadowView::remaining_sooner`], of the
    /// time from the first walk the remaining maximum fitted a host to the placement, in
    /// milliseconds.
    pub remaining_sooner_ms: u64,
    /// Each host's projection and its comparisons with its readings.
    pub hosts: BTreeMap<HostId, HostMemoryShadow>,
    /// Each host's and each running job's predicted memory against what was later held.
    pub held: MemoryHeld,
}

/// One host's memory projection and how it compared with what the host then used.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct HostMemoryShadow {
    /// What the host's live jobs are projected to hold now, by their classes' memory curves
    /// (their flat memory booking where a class has none), in bytes, as the last walk found it.
    pub projected_bytes: u64,
    /// The memory the host's last reading showed in use, in bytes; `None` before its first.
    pub measured_bytes: Option<u64>,
    /// Readings compared with the projection the walk before them made of their moment.
    pub checks: u64,
    /// The comparisons in which the reading showed more than that projection.
    pub too_low: u64,
    /// The sum, over the comparisons counted in [`HostMemoryShadow::too_low`], of what the reading
    /// showed beyond the projection, in bytes.
    pub short_bytes: u64,
    /// The host's memory charge by remaining maximum, `H = S + L + R`
    /// (`docs/design/memory-over-time.md`, section 3), in bytes, as the last walk ended; `None`
    /// while the host has no fresh reading (it books flat then). What its readings later showed
    /// against it is in [`MemoryShadowView::held`].
    pub remaining_bytes: Option<u64>,
}

/// The slots ahead ([`js_sizing::memory_slot_ms`]) at which each prediction of a host's memory
/// charge, and of each running job's row, is kept and later compared with what was held
/// (`docs/design/memory-host-charge.md`, section 6, step A): now, 16 s, 64 s, 128 s, 960 s and
/// the last slot, from 1888 s on.
pub const HELD_SLOTS: [usize; 6] = [0, 8, 32, 64, 90, 119];

/// What the predictions at one slot ahead, by one charge, recorded against what was later held.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct HeldCount {
    /// What was held over what was predicted, one observation per pair, in thousandths; a
    /// prediction of 0 is taken as one byte.
    pub ratio: RatioHistogram,
    /// The pairs in which what was held was above the prediction.
    pub above: u64,
    /// The sum, over the pairs counted in [`HeldCount::above`], of what was held beyond the
    /// prediction, in bytes; it stops at `u64::MAX`.
    pub above_bytes: u64,
}

/// One host's pairs, at each slot of [`HELD_SLOTS`] in order, by today's charge
/// (`docs/design/memory-over-time.md`) and by the mean charge
/// (`docs/design/memory-host-charge.md`, section 1).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct HeldPairs {
    /// By today's charge.
    pub today: [HeldCount; 6],
    /// By the mean charge.
    pub mean: [HeldCount; 6],
}

/// What step A of `docs/design/memory-host-charge.md` recorded since the server started: each
/// prediction against what was later held. Nothing in it places, refuses or charges a job.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct MemoryHeld {
    /// Each host's charge `H(k)` against its first reading at or after the moment `k` is for,
    /// counted only while no job was placed on the host since the prediction.
    pub hosts: BTreeMap<HostId, HeldPairs>,
    /// The rows of the jobs running on each host against each job's own first report at or
    /// after the moment, whatever was placed since.
    pub jobs: BTreeMap<HostId, HeldPairs>,
}
