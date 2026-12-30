//! The settings and the view of the live curve mode, `--placement-curves on`
//! (`docs/design/placement-profiles-live.md`): which hosts book by curve
//! (`server.curve_hosts`), which of them book memory by the sum of each job's memory curve at its age, point
//! by point (`server.memory_curve_hosts`, `docs/design/memory-over-time.md`), and what `/metrics`
//! reads of it and of the memory shadow. The memory shadow runs under `shadow` and `on` and books
//! nothing; the memory curves book memory on the named hosts under `on`. A job whose class books by
//! its CPU curve is placed only where its curve fits, however long it waits: no wait bound turns
//! it flat.

use std::collections::{BTreeMap, BTreeSet};

use js_types::HostId;

use crate::sizes::KindCurves;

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

/// The hosts whose memory is booked by the sum of each job's memory curve at its age under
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
/// host books by curve, and a class with no curve books its target class's when that has one,
/// else its kind's when the kind has one ([`KindCurves::On`]).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CurveSettings {
    /// The hosts that book by curve.
    pub hosts: CurveHosts,
    /// Whether a class with no curve, whose target class has none, falls back to its kind's
    /// (`--placement-kind-curves`).
    pub kinds: KindCurves,
    /// The hosts, among those that book CPU by curve, whose memory is booked by the sum of each
    /// job's memory curve at its age; every such host by default.
    pub memory_hosts: MemoryCurveHosts,
}

/// What `/metrics` reads of the curve mode: how many classes book their curve and how many book
/// flat, how many pass each of the four checks, each curve host's sum at the last walk, and what
/// the predictions of each host's sums later met. Under [`crate::sizes::Curves::Shadow`] the
/// classes are counted and no host has a sum, as nothing is booked by curve; none is read under
/// [`crate::sizes::Curves::Off`].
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
    /// The largest total of each curve host's sum, in millicores, as the last walk
    /// found it; empty under [`crate::sizes::Curves::Shadow`]. It is [`SumView::max`] of
    /// [`CurveView::host_sums`], kept as its own map for the metric
    /// `js_host_cpu_booked_peak_millicores`, whose name readers outside the server depend on.
    pub host_peaks: BTreeMap<HostId, u64>,
    /// Each curve host's sum as the last walk ended: the total now (what the host is booked), the
    /// largest total and the offset it first reaches it at; empty under
    /// [`crate::sizes::Curves::Shadow`].
    pub host_sums: BTreeMap<HostId, SumView>,
    /// What each curve host's running jobs' CPU terms add up to as the last walk began, by the
    /// history each is read from ([`TermTotals`]); empty under [`crate::sizes::Curves::Shadow`].
    pub host_terms: BTreeMap<HostId, TermTotals>,
    /// What each host's predictions of its CPU and memory sums met.
    pub predictions: Predictions,
    /// Classes whose memory profile has kept a run, whose running jobs are read by their class's
    /// curve at their age on the hosts [`CurveSettings::memory_hosts`] books under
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
/// (`docs/design/memory-over-time.md`, section 2, "The shadow's counts"): how each placement
/// compared with what the host's memory sum would have done, each host's last reading and its
/// sum. Every count is since the server started; nothing in it places a job.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct MemoryShadowView {
    /// Placements the memory sum (`docs/design/memory-over-time.md`) would have made at the same
    /// walk: the job's memory curve from age 0 fitted the sum of the host it was placed on, and
    /// fitted no host the flat memory booking refused at an earlier walk.
    pub remaining_same: u64,
    /// Placements the memory sum would have made sooner: at an earlier walk the job's curve fitted
    /// a host the flat memory booking refused, while the job was placed nowhere.
    pub remaining_sooner: u64,
    /// Placements the memory sum would not have made: the job's curve did not fit the sum of the
    /// host it was placed on.
    pub remaining_later: u64,
    /// The sum, over the placements counted in [`MemoryShadowView::remaining_sooner`], of the
    /// time from the first walk the job's curve fitted a host to the placement, in milliseconds.
    pub remaining_sooner_ms: u64,
    /// Each host's last reading and charge.
    pub hosts: BTreeMap<HostId, HostMemoryShadow>,
}

/// A host's sum as a walk ended: what it is now, its largest total and where that is first
/// reached.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct SumView {
    /// The total now, `s = 0`: what the host is booked, readings' correction included.
    pub now: u64,
    /// The largest total over every offset.
    pub max: u64,
    /// The first offset the total is `max` at, in milliseconds from the walk.
    pub max_offset_ms: u64,
}

/// One host's last reading and memory sum.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct HostMemoryShadow {
    /// The memory the host's last reading showed in use, in bytes; `None` before its first.
    pub measured_bytes: Option<u64>,
    /// The largest total of the host's memory sum (`docs/design/memory-over-time.md`), in bytes, as
    /// the last walk ended; `None` while the host has no sum: a host the walk does not judge (it
    /// books flat then) with no reading, or none fresh. A judged host has a sum from before its
    /// first reading, with no host term until then. What its readings later showed
    /// against it is in [`CurveView::predictions`].
    pub remaining_bytes: Option<u64>,
    /// The host's sum as the last walk ended, when the walk judges the host's memory by it
    /// ([`crate::sizes::Curves::On`]); `None` for a host whose memory is booked by its flat
    /// bookings.
    pub judged: Option<SumView>,
    /// Whether the last walk refused the host every queued job for want of swap
    /// (`memory-no-swap`: a host whose memory the walk judges and whose agent reports no swap to
    /// take what its jobs hold beyond their charge).
    pub no_swap: bool,
}

/// How far ahead, in milliseconds, the running jobs' CPU terms of a curve host are added up
/// ([`TermTotals`]): now and 60 s ahead, when the reading's correction has all but faded.
pub const TERM_OFFSETS_MS: [u64; 2] = [0, 60_000];

/// The history a running job's CPU term on a curve host is read from (`JobSizes::ahead_of`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum TermSource {
    /// Its own class's curve at its age.
    Class,
    /// Its target class's curve at its age (its sibling actions'), or, when that has kept none,
    /// its target kind class's (its target's actions of its kind): its own class has kept no CPU
    /// run.
    Target,
    /// Its kind's curve at its age: none of its own class, its target class and its target kind
    /// class has kept a CPU run.
    Kind,
    /// Its flat figure for 62 s: none of its classes has kept a CPU run, or it has outlived every
    /// run of the one it is read by.
    Flat,
    /// Its flat booking for its life: it named its CPU, or its record has not been read.
    Named,
}

impl TermSource {
    /// The name `/metrics` labels the source by.
    #[must_use]
    pub const fn label(self) -> &'static str {
        match self {
            Self::Class => "class",
            Self::Target => "target",
            Self::Kind => "kind",
            Self::Flat => "flat",
            Self::Named => "named",
        }
    }
}

/// What a curve host's running jobs' CPU terms add up to, in millicores, by the history each is
/// read from, at each of [`TERM_OFFSETS_MS`]: each term held to the host's cores, before what the
/// scheduler holds beyond the jobs and the reading's correction. A source no job is read from has
/// no entry. Set against what the host used, it names the terms that fill the host's sum.
pub type TermTotals = BTreeMap<TermSource, [u64; 2]>;

/// How far ahead, in milliseconds, each host's sum is predicted and later compared with what its
/// readings showed ([`Predictions`]): now, 60 s, 300 s and 900 s.
pub const RECORD_OFFSETS_MS: [u64; 4] = [0, 60_000, 300_000, 900_000];

/// The resource a host's sum is predicted for.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum RecordResource {
    /// CPU, in millicores, against the host's newest window.
    Cpu,
    /// Memory, in bytes, against the host's reading of its jobs' memory.
    Memory,
}

impl RecordResource {
    /// Both resources, in the order [`HostErrors`] keeps them.
    pub const ALL: [Self; 2] = [Self::Cpu, Self::Memory];

    /// The name `/metrics` labels the resource by.
    #[must_use]
    pub const fn label(self) -> &'static str {
        match self {
            Self::Cpu => "cpu",
            Self::Memory => "memory",
        }
    }
}

/// How a prediction of a host's total at an offset is read from the jobs' classes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum RecordDefinition {
    /// The sum as placement once read it, for measuring: each point the weighted mean over every
    /// kept run of the class that lasted as long as the job has, a run that ended counting 0.
    Ended0,
    /// The sum placement reads ([`js_sizing::ClassCurve::at`]): each point read over only the runs
    /// that reached it, which leaves out the runs that ended (for memory, the largest mean over the
    /// runs at least as long as one of them).
    Survivor,
}

impl RecordDefinition {
    /// Both definitions, in the order [`HostErrors`] keeps them.
    pub const ALL: [Self; 2] = [Self::Ended0, Self::Survivor];

    /// The name `/metrics` labels the definition by.
    #[must_use]
    pub const fn label(self) -> &'static str {
        match self {
            Self::Ended0 => "ended0",
            Self::Survivor => "survivor",
        }
    }
}

/// What the predictions of one resource at one offset by one definition met: how much was read
/// beyond what was predicted, summed with its sign, summed without it, and how many pairs.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Errors {
    /// The sum over the pairs of what was read less what was predicted.
    pub signed: i128,
    /// The sum over the pairs of the distance between what was read and what was predicted.
    pub absolute: u128,
    /// The pairs.
    pub pairs: u64,
}

impl Errors {
    /// Counts one pair: what was `read` against what was `predicted`.
    pub fn add(&mut self, read: u64, predicted: u64) {
        let error = i128::from(read) - i128::from(predicted);
        self.signed = self.signed.saturating_add(error);
        self.absolute = self.absolute.saturating_add(error.unsigned_abs());
        self.pairs = self.pairs.saturating_add(1);
    }
}

/// One host's [`Errors`], for each resource, offset of [`RECORD_OFFSETS_MS`] and definition.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct HostErrors([Errors; 16]);

impl HostErrors {
    /// Where the figures of `resource` at the offset numbered `offset` by `definition` are kept;
    /// `None` for an offset not in [`RECORD_OFFSETS_MS`].
    const fn index(
        resource: RecordResource,
        offset: usize,
        definition: RecordDefinition,
    ) -> Option<usize> {
        if offset >= RECORD_OFFSETS_MS.len() {
            return None;
        }
        Some((resource as usize) * 8 + offset * 2 + definition as usize)
    }

    /// What the predictions of `resource` at the offset numbered `offset` in
    /// [`RECORD_OFFSETS_MS`], read by `definition`, met; nothing for an offset not in it.
    #[must_use]
    pub fn of(
        &self,
        resource: RecordResource,
        offset: usize,
        definition: RecordDefinition,
    ) -> Errors {
        let at = Self::index(resource, offset, definition);
        at.map_or_else(Errors::default, |at| self.0[at])
    }

    /// Counts a pair, what was read against what was predicted, in the figures of `resource`
    /// at the offset numbered `offset` by `definition`: `(resource, offset, definition)` and
    /// `(read, predicted)`. A pair at an offset not in [`RECORD_OFFSETS_MS`] is not counted.
    pub fn add(
        &mut self,
        (resource, offset, definition): (RecordResource, usize, RecordDefinition),
        (read, predicted): (u64, u64),
    ) {
        if let Some(at) = Self::index(resource, offset, definition) {
            self.0[at].add(read, predicted);
        }
    }
}

/// What each host's predictions of its sum later met, since the server started
/// ([`crate::engine`]'s recorder): at each walk, a host with a sum and a reading keeps what the sum
/// says it holds now, 60 s, 300 s and 900 s ahead ([`RECORD_OFFSETS_MS`]), by each
/// [`RecordDefinition`]; the host's first reading at or after the moment, if it is at most 15 s
/// after it, is compared with them. A placement on the host since the prediction drops it, as does
/// a job the walk finds there that it did not know. Nothing in it places, refuses or charges a job.
pub type Predictions = BTreeMap<HostId, HostErrors>;
