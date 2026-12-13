//! What a host has room for by CPU curve under `--placement-curves on`
//! (`docs/design/placement-profiles-live.md`, sections 3 to 5): the host's booked CPU at each
//! slot of the next 128 s, the packing rule over it, and what `/metrics` reads of it.
//!
//! A host the settings book by curve ([`crate::curves::CurveHosts::books`]) has, for each walk,
//! a table of 65 slots: `L(k) = sum_j C_j(k) - D(k) + R(k)`, where `C_j(k)` is what its live job
//! `j` is charged `k` slots ahead at its age ([`js_sizing::Curve::charge`] of the curve it books,
//! its class's or under `--placement-kind-curves on` its kind's; when it books flat, its flat
//! number at each slot some run of its class reached and nothing after,
//! [`js_sizing::Curve::level`], or its flat number at every slot when its class has no
//! profile), and the reading's correction fades into those predictions over the slots ahead
//! ([`FADE_PERMILLE`]): `R(k)` is the larger of what the scheduler books beyond the jobs and
//! what the host's readings show beyond the charges of the jobs they cover, faded to slot `k`,
//! and `D(k)` what the readings show below those charges, faded the same way and never more than
//! the charges at `k` of the covered jobs that book a curve ([`reading`]): a job that books flat
//! is never lowered by a reading. A job
//! fits the host when, at every slot, `L(k) + B(k)` is within the host's cores times the CPU
//! slack, `B` being the job's own booking per slot ([`booking_of`]): its curve, or its flat
//! number at every slot, each slot held to the host's cores ([`HostTable::held`]), which is the
//! most a job can use there. A charge `C_j(k)` is held to the host's cores the same way. This
//! replaces the CPU axis of the store's capacity check and the
//! scheduler's CPU test on that host; memory, disk, GPUs and the rest stay as they are. A host
//! the settings do not book, and every host under [`Curves::Off`] and [`Curves::Shadow`], is
//! judged as ever. A job whose curve fits a curve host is offered the curve host it fits best
//! first (where its fullest slot is the lowest, [`HostTable::fullest`]), and the other hosts only
//! when that one does not take it ([`Curved::rest`]): elsewhere it books its flat number, which
//! a host fills more slowly than its curve's burst, so without that a host the settings do not
//! name would take the jobs the curve hosts are named to pack.
//! Under [`Curves::Shadow`] the engine keeps the same live jobs and tables, and judges each flat
//! placement round by them only to log the jobs the curve rule would place
//! differently ([`shadow`]); nothing it places, books or refuses reads them, and a placement's
//! commit keeps the projection of its host as a record of what the placer saw ([`predict`]).
//!
//! A job allocated and not yet started is age 0, and no reading can hold its use yet; nor can the
//! newest reading hold all of the use of a job that started inside or after its window. So the
//! residual nets from the readings only the charges of the jobs that had started by the time the
//! newest reading's window opened ([`Engine::window_opened`]) and whose leases ran that whole
//! window ([`js_sched::Scheduler::covered_leases`]) ([`reading`]): a job placed and not started,
//! or started since the window opened, stays booked at its whole charge however far the running
//! jobs are above their curves, and every pass until a reading covers it counts it. Netted from
//! the reading as soon as it started, a job a few hundred milliseconds old vanished from slot 0
//! (the reading held none of its use, and its charge cancelled out of the excess), and each pass
//! between two readings, seconds apart, filled the host again. The engine learns each live job's
//! class, kind and start from the job table once a pass ([`SchedPlacer::read_live_curves`]); a job whose record cannot be read is charged its
//! flat number and, its start unknown, is netted from no reading.
//!
//! The store holds a placement on a curve host to every axis but its CPU
//! ([`Engine::commit_capacity`]), which it cannot judge by curve; what keeps two servers (an
//! update's overlap) from both booking a slot's room is that each placement carries the
//! host's live allocations it was decided on, and the store refuses it when the host holds
//! another ([`js_jobs::Placement::seen`]). A curve is booked only here: the booking a job is
//! stored and committed with, and its agent's `cpu.weight`, are its flat number in every mode.
//!
//! A job of a curve class that no curve host fits waits, however long, and is never tested with
//! its flat number instead: its flat number is its class's sustained level, below its bursts.
//! It cannot starve. The walk takes the queue in its order (the higher priority first, then the
//! earlier submit), and the first job placed nowhere holds the curve host where its curve fits
//! first, at that start ([`HostTable::earliest`], [`js_sched::walk_in_order`]): a job behind it
//! takes that host only if all it uses ends by then, so a job submitted later takes none of the
//! room it waits for there; and since its booking is held to each host's cores, the host it
//! holds fits it once the host's other bookings and readings leave room.

use std::collections::{BTreeMap, BTreeSet};

use js_jobs::{
    AllocationId, AllocationRecord, AllocationStep, Booked, Capacity, IdSource, JobId, JobRecord,
    JobStore, Needs,
};
use js_sched::{CurveTerms, LoadView, MeasuredSplit, Refusal, RefusalKind};
use js_sizing::{CURVE_SLOTS, Curve, Key, TAIL_SLOT};
use js_types::sched::{FarmTime, WorkerId};
use js_types::{CpuBasis, HostId, Slots};
use tracing::warn;

use super::jobs::JobHosts;
use super::jobs_walker::Walker;
use super::{Engine, jobs};
use crate::curves::CurveView;
use crate::map;
use crate::place::SchedPlacer;
use crate::sizes::{Curves, JobSizes, MeanKeys, SIZE_FALLBACK_LABEL, class_name, millis};

/// A live allocation on a host, as the host's table charges it, and as the memory shadow
/// projects it.
#[derive(Debug, Clone)]
pub(super) struct LiveJob {
    /// The allocation, so a job placed again is read again.
    pub(super) allocation: AllocationId,
    /// Its host.
    pub(super) host: HostId,
    /// What its allocation books, in millicores: its flat number.
    pub(super) flat_millis: u64,
    /// What its allocation books of memory, in bytes: its flat memory booking.
    pub(super) memory_bytes: u64,
    /// Its class, once its record is read, when it books by its class's curve: it left its CPU
    /// at 0 ([`leaves_cpu`]). A job that named its CPU is charged its flat number, as it was
    /// booked.
    pub(super) key: Option<Key>,
    /// Its kind, once its record is read, when it left its CPU at 0 and names one: under
    /// `--placement-kind-curves on` it is charged its kind's curve while its class has no
    /// curve ([`JobSizes::job_curve`]).
    pub(super) kind: Option<Key>,
    /// Its class, once its record is read, when it left its memory at 0 ([`leaves_memory`]):
    /// the memory shadow projects it by its class's memory curve. A job that named its memory is
    /// projected at its flat memory booking.
    pub(super) memory_key: Option<Key>,
    /// The name of its class ([`class_name`]), once its record is read, when it left its memory
    /// at 0: what a `memory-curve` refusal of its host names it by ([`super::memory_terms`]).
    pub(super) memory_class: Option<String>,
    /// What its flat memory figure is read from, once its record is read, when it left its memory
    /// at 0: the memory shadow's mean charge reads it ([`super::memory_mean`]).
    pub(super) mean_keys: Option<MeanKeys>,
    /// When it started, in milliseconds since the epoch, once it has.
    pub(super) started_ms: Option<u64>,
}

/// The CPU booking of a queued job that books by its class's curve, or its kind's.
#[derive(Debug, Clone)]
pub(super) struct Shaped {
    /// What it books at each slot.
    pub(super) curve: Curve,
}

/// The curve of a queued job's kind, when its class has no curve and its kind has one
/// (`JobCurve::kind` of `crate::sizes`), for the prediction its placement keeps.
#[derive(Debug, Clone)]
pub(super) struct KindCurve {
    /// The kind's name, its `size-fallback` label.
    pub(super) name: String,
    /// What the kind's curve books at each slot, in millicores.
    pub(super) slots: Slots,
}

/// What the live curve mode keeps beside the scheduler.
#[derive(Debug, Default)]
pub(super) struct CurveBook {
    /// The live allocations of the job table on hosts, as of the last pass, with what the
    /// engine read of their jobs.
    pub(super) live: BTreeMap<JobId, LiveJob>,
    /// The table of each curve host of the walk under way, or of the last walk.
    tables: BTreeMap<HostId, HostTable>,
    /// The fullest booked slot of each curve host as the last walk ended.
    peaks: BTreeMap<HostId, u64>,
    /// Under [`Curves::Shadow`], the queued jobs logged as placed by their curve while the flat
    /// placement placed them nowhere: logged once while they wait, until placed or gone from the
    /// queue ([`shadow`]).
    shadowed: BTreeSet<JobId>,
    /// What each job placed in the walk under way was predicted, kept until the walk hands the
    /// placements to their commits ([`predict`]).
    predictions: BTreeMap<JobId, js_types::Prediction>,
}

/// How much of what a host's reading shows beyond or below the charges of the jobs it covers is
/// still there `k` slots (2 s each) ahead, in thousandths, for `k` from 0 to 30; nothing from 60 s on.
/// MEASURED over three hours of the farm's ended jobs on its five 88-core Linux hosts
/// (`docs/design/placement-profiles-live.md`, "The packing rule"): the regression on itself of what the jobs on a host used
/// beyond what they booked, second by second, at lags of 2 to 60 s (0.76 at 2 s, 0.59 at 4 s,
/// 0.48 at 6 s, 0.39 at 8 s, 0.34 at 10 s, 0.29 at 12 s, 0.20 at 16 s, 0.15 at 20 s, 0.10 at 30
/// and 40 s, 0.02 at 60 s), joined by straight lines: slot `k` is the lag of `2k` seconds.
pub(super) const FADE_PERMILLE: [u64; 31] = [
    1000, 760, 590, 480, 390, 340, 290, 245, 200, 175, 150, 140, 130, 120, 110, 100, 100, 100, 100,
    100, 100, 92, 84, 76, 68, 60, 52, 44, 36, 28, 20,
];

/// `value` faded to `slot` ([`FADE_PERMILLE`]), rounded up: 0 from slot 31 on.
fn faded(value: u64, slot: usize) -> u64 {
    let permille = FADE_PERMILLE.get(slot).copied().unwrap_or(0);
    u64::try_from((u128::from(value) * u128::from(permille)).div_ceil(1000)).unwrap_or(u64::MAX)
}

/// A curve host's booked CPU at each slot.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct HostTable {
    /// `sum_j C_j(k)` for each slot `k`, the last being the slot from 128 s on.
    charges: Vec<u64>,
    /// The part of `charges` of the jobs that had started by the time the newest accepted
    /// reading's window opened and whose lease that reading covers (it ran the whole window,
    /// [`js_sched::Scheduler::covered_leases`]): the jobs whose use the reading holds, the only
    /// charges netted from it.
    seen: Vec<u64>,
    /// The part of `seen` of the jobs that book a curve: the only charges a reading below them
    /// lowers.
    covered: Vec<u64>,
    /// What the scheduler books beyond the jobs, at every slot ([`reading`]).
    booked: u64,
    /// What the readings show beyond the charges of the jobs they cover now, faded over the slots
    /// ahead.
    above: u64,
    /// What the readings show below the charges of the jobs they cover now, faded over the slots
    /// ahead.
    below: u64,
    /// The slot-0 charges of the jobs not seen that started by the time the newest reading's
    /// window closed, and of those charges the share of the window each ran ([`split`]): said in a
    /// refusal, never booked.
    unseen: (u64, u64),
    /// The demand the newest reading measured, split into busy and pressure ([`split`]): said in a
    /// refusal, never booked.
    measured: Option<MeasuredSplit>,
    /// The host's cores, in millicores: the most a job can use there at any slot.
    cores: u64,
    /// The most the host may be booked: its cores times the CPU slack.
    limit: u64,
}

impl HostTable {
    /// `per_slot` with each slot held to the host's cores: a job uses at most every core the
    /// host has, so a curve whose peak is above them books the whole host's cores at that slot
    /// and no more, and fits the host once nothing else is booked or read there.
    fn held(&self, per_slot: &[u64]) -> Vec<u64> {
        per_slot
            .iter()
            .map(|slot| (*slot).min(self.cores))
            .collect()
    }

    /// `R(k)`: the larger of what the scheduler books beyond the jobs and the reading's excess
    /// faded to slot `k`.
    fn residual(&self, slot: usize) -> u64 {
        self.booked.max(faded(self.above, slot))
    }

    /// `C(k) - D(k)`: the charges of the jobs at slot `k`, lowered by the reading's shortfall
    /// faded to it, never by more than the charges there of the jobs a reading covers.
    fn read_charge(&self, slot: usize) -> u64 {
        let charged = self.charges.get(slot).copied().unwrap_or(0);
        let covered = self.covered.get(slot).copied().unwrap_or(0);
        charged.saturating_sub(faded(self.below, slot).min(covered))
    }

    /// `L(k)`: the charges of the jobs at slot `k` as the readings correct them, and the residual.
    fn load(&self, slot: usize) -> u64 {
        self.read_charge(slot).saturating_add(self.residual(slot))
    }

    /// The table as a prediction records it: at each slot the load beyond what the scheduler
    /// books at every slot, which the record keeps as its residual.
    fn projected(&self) -> Vec<u64> {
        let slots = 0..self.charges.len();
        slots
            .map(|slot| self.load(slot).saturating_sub(self.booked))
            .collect()
    }

    /// The first slot at which a job booking `booking` does not fit.
    fn first_slot_over(&self, booking: &[u64]) -> Option<usize> {
        let over =
            |(slot, new): &(usize, &u64)| self.load(*slot).saturating_add(**new) > self.limit;
        booking.iter().enumerate().find(over).map(|(slot, _)| slot)
    }

    /// What filled the table at `slot`: the jobs' charges as the readings correct them, what the
    /// scheduler books beyond the jobs, and what the reading's excess faded there adds beyond
    /// that (the residual is the larger of the two), so the three sum to [`HostTable::load`].
    fn terms(&self, slot: usize) -> CurveTerms {
        CurveTerms {
            slot,
            charges: self.read_charge(slot),
            booked: self.booked,
            reading: faded(self.above, slot).saturating_sub(self.booked),
            seen: self.seen.first().copied().unwrap_or(0),
            unseen: self.unseen.0,
            overlap: self.unseen.1,
            measured: self.measured,
        }
    }

    /// The first slot at which a job booking `booking` does not fit, as a refusal that names the
    /// slot and what filled the table there ([`HostTable::terms`]).
    fn first_over(&self, booking: &[u64]) -> Option<Refusal> {
        self.first_slot_over(booking).map(|slot| Refusal {
            kind: RefusalKind::CpuCurve,
            counted: self.load(slot),
            new: booking.get(slot).copied().unwrap_or(0),
            limit: self.limit,
            measured_cpu_millis: None,
            terms: Some(self.terms(slot)),
        })
    }

    /// The first slot from now at which a job booking `booking` from its start fits at every
    /// slot of its booking, the host's load read at the slot the job would then be at; a slot
    /// past the last reads the last. [`TAIL_SLOT`] when it fits at none before it: a start the
    /// table cannot tell is no earlier than that, since the table holds what runs from then on
    /// at every slot after.
    pub(super) fn earliest(&self, booking: &[u64]) -> usize {
        let fits_from = |start: &usize| {
            let at = |slot: usize| self.load(slot.saturating_add(*start).min(TAIL_SLOT));
            let fits = |(slot, new): (usize, &u64)| at(slot).saturating_add(*new) <= self.limit;
            booking.iter().enumerate().all(fits)
        };
        (0..TAIL_SLOT).find(fits_from).unwrap_or(TAIL_SLOT)
    }

    /// The fullest slot of the host's predicted curve with `booking` added: the jobs' charges as
    /// the reading corrects them near now, in both directions ([`HostTable::read_charge`] and the
    /// reading's excess faded to each slot), but not what the scheduler books beyond the jobs.
    /// The walk offers a job first the curve host where this is the lowest
    /// ([`Engine::by_curve`]), and the pack limit reads it as the host's booked CPU.
    fn fullest(&self, booking: &[u64]) -> u64 {
        let slots = booking.iter().enumerate();
        let at = |(slot, new): (usize, &u64)| {
            let read = self
                .read_charge(slot)
                .saturating_add(faded(self.above, slot));
            read.saturating_add(*new)
        };
        slots.map(at).max().unwrap_or(0)
    }

    /// The fullest slot of the charges.
    fn peak(&self) -> u64 {
        self.charges.iter().copied().max().unwrap_or(0)
    }

    /// Adds a job's `charges` to the table; to the seen part too when the newest reading `seen`
    /// it (it had started when the reading's window opened, and the reading covers its lease),
    /// and to the covered part when it was
    /// seen and books a `curve`.
    fn add(&mut self, charges: &[u64], (seen, curve): (bool, bool)) {
        let parts = [
            (&mut self.charges, true),
            (&mut self.seen, seen),
            (&mut self.covered, seen & curve),
        ];
        for (part, adds) in parts {
            let part = part.iter_mut().filter(|_| adds);
            for (held, charge) in part.zip(charges) {
                *held = held.saturating_add(*charge);
            }
        }
    }
}

/// What a job books at each slot: `curve`'s booking, or `flat_millis` at every slot.
fn booking_of(curve: Option<&Curve>, flat_millis: u64) -> Vec<u64> {
    let slots = 0..CURVE_SLOTS;
    slots
        .map(|slot| curve.map_or(flat_millis, |curve| curve.booking(slot)))
        .collect()
}

/// What a running job `age_ms` old is charged at each slot ahead: `curve`'s charge, or
/// `flat_millis` at every slot.
fn charges_of(curve: Option<&Curve>, age_ms: u64, flat_millis: u64) -> Vec<u64> {
    let slots = 0..CURVE_SLOTS;
    let charge = |curve: &Curve, slot| curve.charge(age_ms, slot, flat_millis);
    slots
        .map(|slot| curve.map_or(flat_millis, |curve| charge(curve, slot)))
        .collect()
}

/// What a host's readings and its scheduler charge say beside its jobs' charges, as
/// `(booked, above, below)`, all saturating: `booked = bookings - flat_sum`, what the scheduler
/// books beyond the jobs at every slot; `above = measured + vm - seen`, what the readings show
/// beyond the charges of the jobs they hold now; and `below = covered - measured - vm`, what they
/// show below them (one of the two is 0). `seen` is the slot-0 charges of the started jobs whose
/// lease ran the whole newest window, the only jobs whose use the reading holds: a job that
/// started inside the window, or since, uses CPU no reading shows yet, so netting its charge from
/// the reading would hide it, and it is charged in full until a reading covers it. `covered` is
/// the part of `seen` of the jobs that book a curve: a job that books flat is booked at its flat
/// number, so it is not lowered. `bookings` is what the scheduler books on the
/// host, every action lease at its flat cost and the VMs, and no reading (a reading in it would
/// hold the host at the reading at every slot, and nothing would fade), `flat_sum` what the host's
/// live jobs book, `measured` the cores its readings show demanded, busy and waiting for a CPU
/// ([`LoadView::measured_cpu_millis`]; 0 with no usable reading, which lowers nothing) and `vm`
/// the VMs' CPU. The table fades `above` and `below` into the jobs' predictions over
/// the slots ahead ([`FADE_PERMILLE`]): the reading says what the host uses now, and the
/// further ahead, the less of it is still there.
fn reading(
    bookings: u64,
    flat_sum: u64,
    (measured, vm): (Option<u64>, u64),
    (seen, covered): (u64, u64),
) -> (u64, u64, u64) {
    let booked = bookings.saturating_sub(flat_sum);
    let read = measured.map(|measured| measured.saturating_add(vm));
    let above = read.map_or(vm.saturating_sub(seen), |read| read.saturating_sub(seen));
    let below = read.map_or(0, |read| covered.saturating_sub(read));
    (booked, above, below)
}

/// `value * num / den`, saturating.
fn scale(value: u64, num: u64, den: u64) -> u64 {
    u64::try_from(u128::from(value) * u128::from(num) / u128::from(den)).unwrap_or(u64::MAX)
}

/// Whether the queued `job` leaves its CPU at 0, to be sized from its class's history: a job
/// that names its CPU books it flat, and one that books the whole host books none.
pub(super) fn leaves_cpu(job: &JobRecord) -> bool {
    match &job.spec.needs {
        Needs::Shape(resources) => resources.cpu_millis() == 0,
        Needs::WholeHost => false,
    }
}

/// Whether the queued `job` leaves its memory at 0, to be sized from its class's history: a job
/// that names its memory is projected at it, and one that books the whole host is not projected.
pub(super) fn leaves_memory(job: &JobRecord) -> bool {
    match &job.spec.needs {
        Needs::Shape(resources) => resources.memory_bytes() == 0,
        Needs::WholeHost => false,
    }
}

/// The hosts of a round that the curve rule leaves, and the booked CPU the pack limit reads
/// on each curve host among them.
pub(super) struct Curved<'a> {
    /// The hosts to place on first: the plain hosts and the curve host the job fits best; only
    /// that curve host when it books a curve and its curve fits one.
    pub(super) hosts: Vec<&'a HostId>,
    /// The hosts held back from [`Curved::hosts`]: the plain hosts when the job's curve fits a
    /// curve host, and the curve hosts it fits other than its best fit; tried with them when none
    /// of those takes the job ([`Engine::or_on_the_rest`]). Empty when nothing was held back.
    pub(super) rest: Vec<&'a HostId>,
    /// For each curve host the job fits, the fullest slot of its predicted curve with the job added
    /// ([`HostTable::fullest`]).
    pub(super) judged: BTreeMap<WorkerId, u64>,
}

/// A lease the scheduler granted, and the worker it is on.
pub(super) type Granted = (js_types::sched::LeaseId, WorkerId);

/// The curve hosts of a round the job fits, with the refusals of those it does not.
struct Fitted<'a> {
    hosts: Vec<(&'a HostId, u64)>,
    refused: Vec<(&'a HostId, Refusal)>,
}

impl Engine {
    /// Whether `host` books by curve now: the mode is on and the settings name it.
    fn books_by_curve(&self, host: &HostId) -> bool {
        (self.curves == Curves::On) & self.curve.hosts.books(host)
    }

    /// Whether `host` has a table in a walk: the mode is on or shadow and the settings name it.
    /// Under shadow the table is only judged by ([`shadow`]), never placed by.
    fn judges_by_curve(&self, host: &HostId) -> bool {
        (self.curves != Curves::Off) & self.curve.hosts.books(host)
    }

    /// Whether `host` has room for `booked` but for its CPU, which the curve judges, when it is
    /// a curve host of the walk under [`Curves::On`]; as the ledger says otherwise.
    pub(super) fn room_fits(&self, host: &HostId, booked: Booked) -> bool {
        if (self.curves == Curves::On) & self.book.tables.contains_key(host) {
            self.room.fits_without_cpu(host, booked)
        } else {
            self.room.fits(host, booked)
        }
    }

    /// The capacity the store holds a placement on `host` to, which `capacity` is: the CPU
    /// lifted off a host that books by curve (rule 1 judged it, on a table of every live
    /// allocation the store holds there, which the placement's [`js_jobs::Placement::seen`]
    /// holds the store to), the memory lifted off a host whose memory the walk judges slot by
    /// slot ([`crate::room::Room::judge_memory`], `Engine::within_memory`, held to the store the
    /// same way), the rest as it is.
    pub(super) fn commit_capacity(
        &self,
        host: &HostId,
        capacity: Option<&Capacity>,
    ) -> Option<Capacity> {
        let held = self.room.capacity(host);
        let memory_bytes =
            |capacity: &Capacity| held.map_or(capacity.memory_bytes, |held| held.memory_bytes);
        let cpu_millis = |capacity: &Capacity| {
            if self.books_by_curve(host) {
                u64::MAX
            } else {
                capacity.cpu_millis
            }
        };
        capacity.map(|capacity| Capacity {
            cpu_millis: cpu_millis(capacity),
            memory_bytes: memory_bytes(capacity),
            ..*capacity
        })
    }

    /// What `/metrics` reads of the curve mode: under [`Curves::On`] the class counts and the
    /// hosts' peaks, under [`Curves::Shadow`] the class counts alone (nothing is booked by
    /// curve, so no host has a peak), and `None` under [`Curves::Off`].
    pub(super) fn curve_view_of(&self) -> Option<CurveView> {
        let (curve_classes, flat_classes, checks) = self.sizes.curve_counts();
        let (memory_curve_classes, memory_flat_classes, memory_checks) =
            self.sizes.memory_curve_counts();
        let host_peaks = match self.curves {
            Curves::On => self.book.peaks.clone(),
            Curves::Shadow | Curves::Off => BTreeMap::new(),
        };
        let view = CurveView {
            curve_classes,
            flat_classes,
            checks,
            host_peaks,
            memory_curve_classes,
            memory_flat_classes,
            memory_checks,
        };
        (self.curves != Curves::Off).then_some(view)
    }

    /// Brings the live curve jobs to `live`, the live allocations of the job table: an entry
    /// whose allocation is gone (or placed again) is dropped, each share allocation not held is
    /// taken up, and the jobs whose start is not known are answered, to be read. Nothing under
    /// [`Curves::Off`]; under [`Curves::Shadow`] the memory shadow projects them and the shadow of
    /// the CPU curve judges by them, and only [`Curves::On`] charges their CPU.
    pub(super) fn sync_live_curves(&mut self, live: &[AllocationRecord]) -> Vec<JobId> {
        if self.curves == Curves::Off {
            return Vec::new();
        }
        let shares = live
            .iter()
            .filter(|allocation| allocation.step != AllocationStep::Freed);
        let shares: BTreeMap<&JobId, (&AllocationRecord, u64, u64)> = shares
            .filter_map(|allocation| match allocation.booked {
                Booked::Shape {
                    cpu_millis,
                    memory_bytes,
                    ..
                } => Some((&allocation.job, (allocation, cpu_millis, memory_bytes))),
                Booked::WholeHost => None,
            })
            .collect();
        self.book.live.retain(|job, held| {
            let same = |(allocation, _, _): &(&AllocationRecord, u64, u64)| {
                allocation.allocation_id == held.allocation
            };
            shares.get(job).is_some_and(same)
        });
        for (job, (allocation, flat_millis, memory_bytes)) in shares {
            self.book
                .live
                .entry(job.clone())
                .or_insert_with(|| LiveJob {
                    allocation: allocation.allocation_id,
                    host: allocation.host.clone(),
                    flat_millis,
                    memory_bytes,
                    key: None,
                    kind: None,
                    memory_key: None,
                    memory_class: None,
                    mean_keys: None,
                    started_ms: None,
                });
        }
        let unstarted = self
            .book
            .live
            .iter()
            .filter(|(_, held)| held.started_ms.is_none());
        unstarted.map(|(job, _)| job.clone()).collect()
    }

    /// Records what the record of a live job says: its class, its kind and when it started.
    fn read_live_curve(&mut self, job: &JobRecord) {
        let started = job.started_at.map(|at| millis(at.as_duration()));
        let key = JobSizes::key_of(job);
        let kind = JobSizes::fallback_key_of(job);
        let held = self.book.live.get_mut(&job.id);
        held.into_iter().for_each(|held| {
            held.key = leaves_cpu(job).then(|| key.clone());
            held.kind = leaves_cpu(job).then(|| kind.clone()).flatten();
            held.memory_key = leaves_memory(job).then(|| key.clone());
            held.memory_class = leaves_memory(job).then(|| class_name(job));
            held.mean_keys = leaves_memory(job).then(|| JobSizes::mean_keys_of(job));
            held.started_ms = started;
        });
    }

    /// Builds the table of each of `hosts` that books by curve, as the walk at `now` finds it,
    /// and forgets the table of every other host; under [`Curves::Shadow`] the tables of the hosts
    /// `on` would book by curve, to judge by. The jobs the queue no longer holds leave the
    /// shadow's books. The memory shadow begins its walk over the same hosts.
    pub(super) fn begin_curve_walk<'a>(
        &mut self,
        hosts: impl Iterator<Item = &'a HostId>,
        queued: &[JobRecord],
        now: FarmTime,
    ) {
        let hosts: Vec<&HostId> = hosts.collect();
        self.begin_memory_walk(&hosts, queued, now);
        let ids: BTreeSet<&JobId> = queued.iter().map(|job| &job.id).collect();
        self.book.shadowed.retain(|job| ids.contains(job));
        self.book.predictions.clear();
        let curved = hosts.into_iter().filter(|host| self.judges_by_curve(host));
        let tables = curved.map(|host| (host.clone(), self.table_of(host, now)));
        self.book.tables = tables.collect();
    }

    /// The cores of `worker` and the most it may be booked, its cores times the CPU slack (0
    /// and 0 for a worker the scheduler does not know).
    fn limit_of(&self, worker: &WorkerId) -> (u64, u64) {
        let slack = u64::from(self.cpu_slack_permille);
        let cores = self
            .sched
            .capacity(worker)
            .map_or(0, |capacity| capacity.cpu_millis);
        (cores, scale(cores, 1000 + slack, 1000))
    }

    /// The table of `host` as the walk at `now` finds it.
    fn table_of(&self, host: &HostId, now: FarmTime) -> HostTable {
        let worker = map::worker(host);
        let (cores, limit) = self.limit_of(&worker);
        let mut table = HostTable {
            charges: vec![0; CURVE_SLOTS],
            seen: vec![0; CURVE_SLOTS],
            covered: vec![0; CURVE_SLOTS],
            booked: 0,
            above: 0,
            below: 0,
            unseen: (0, 0),
            measured: None,
            cores,
            limit,
        };
        let mut flat_sum = 0u64;
        let covered = self.sched.covered_leases(&worker);
        let opened = self.window_opened(host);
        let window = self.reading_window(host);
        let live = self.book.live.iter().filter(|(_, held)| held.host == *host);
        for (job, held) in live {
            let age = held.started_ms.map(|at| now.as_millis().saturating_sub(at));
            let booked = held.key.as_ref().and_then(|key| {
                let curves = self
                    .sizes
                    .job_curve(key, held.kind.as_ref(), held.flat_millis, now);
                curves.booked
            });
            // A job whose start is not read yet is charged its flat number at every slot: its
            // age is unknown, and from age 0 its class's runs would end its charges ahead.
            let life = || {
                let key = held.key.as_ref().filter(|_| age.is_some());
                key.and_then(|key| self.sizes.life_of(key, held.flat_millis))
            };
            let by_curve = booked.is_some();
            let curve = booked.or_else(life);
            let charges = charges_of(curve.as_ref(), age.unwrap_or(0), held.flat_millis);
            let charges = table.held(&charges);
            // Only a job the newest reading saw is netted from it: its lease ran the reading's
            // whole window and the job had started when the window opened. One placed or started
            // since uses CPU the reading does not hold yet, or holds only part of. Only a job
            // that books a curve is lowered by a reading below the charges: one that books flat
            // is charged a number the scheduler books it at, which a reading taken while it waits
            // on I/O or starts up would lower just ahead of its burst.
            let began = held.started_ms.zip(opened);
            let seen = began.is_some_and(|(started, opened)| started <= opened)
                && self
                    .job_lease(job)
                    .is_some_and(|lease| covered.contains(&lease));
            table.add(&charges, (seen, by_curve));
            table.add_unseen(&charges, held.started_ms.filter(|_| !seen), window);
            flat_sum = flat_sum.saturating_add(held.flat_millis);
        }
        let seen = table.seen.first().copied().unwrap_or(0);
        let covered = table.covered.first().copied().unwrap_or(0);
        let view = self.sched.load_view(&worker);
        table.measured = view.as_ref().and_then(split::measured_of);
        let read = view.map(|view| reading_of(&view, flat_sum, (seen, covered)));
        (table.booked, table.above, table.below) = read.unwrap_or((0, 0, 0));
        table
    }

    /// `walker` with the curve it books, when it books one: its job left its CPU at 0 (it is
    /// `job`'s sized form), the mode is on (or shadow, which only judges by it) and its class
    /// has a curve (it has kept a CPU run), or (under `--placement-kind-curves on`) its class
    /// has none and its kind has one ([`JobSizes::job_curve`]), however long the job has waited;
    /// with its kind's curve when that is the one it has, booked or not; and with its class's
    /// name unless the mode is off.
    pub(super) fn shaped(&self, walker: Walker, job: &JobRecord, now: FarmTime) -> Walker {
        let leaves = leaves_cpu(job);
        let flat = walker.request.resources.cpu_millis;
        let key = JobSizes::key_of(job);
        let kind = JobSizes::fallback_key_of(job);
        let curves = leaves.then(|| self.sizes.job_curve(&key, kind.as_ref(), flat, now));
        let (booked, kind) = curves.map_or((None, None), |curves| (curves.booked, curves.kind));
        let cpu_basis = match (self.curves, leaves) {
            (Curves::Off, _) => CpuBasis::NoProfile,
            (_, false) => CpuBasis::Named,
            (_, true) => self.sizes.cpu_basis(&key, booked.as_ref()),
        };
        let name = job.spec.labels.get(SIZE_FALLBACK_LABEL).map(str::to_owned);
        let slots = kind.and_then(|c| Slots::new((0..CURVE_SLOTS).map(|s| c.booking(s)).collect()));
        let kind_curve = name
            .zip(slots)
            .map(|(name, slots)| KindCurve { name, slots });
        let curve = booked.map(|curve| Shaped { curve });
        let class = (self.curves != Curves::Off).then(|| class_name(job));
        Walker {
            curve,
            class,
            cpu_basis,
            kind_curve,
            ..walker
        }
    }

    /// The hosts of `free` the unread bound ([`Engine::within_unread`]) and then the curve rule
    /// leave `walker`; under [`Curves::On`] (every host the bound leaves otherwise): those that
    /// are no curve host of the walk, and the curve hosts it fits
    /// at every slot, its booking held to each host's cores. A curve host it does not fit is
    /// refused as `cpu-curve`, with the first slot over the cap. A walker with a curve that fits
    /// none of the curve hosts is placed on none of them, however long it has waited. Of the
    /// curve hosts it fits, it is offered first the one whose fullest slot with it added is the
    /// lowest ([`HostTable::fullest`], the first of them in the walk's order on a tie): the
    /// best fit, where its predicted peaks overlap least with the running jobs'. The other curve
    /// hosts it fits are held back with [`Curved::rest`], for when the scheduler refuses that one
    /// for something else.
    pub(super) fn by_curve<'a>(&mut self, walker: &Walker, free: Vec<&'a HostId>) -> Curved<'a> {
        let free = self.within_unread(walker, free);
        let on = self.curves == Curves::On;
        let (curved, mut hosts): (Vec<&HostId>, Vec<&HostId>) = free
            .into_iter()
            .partition(|host| on & self.book.tables.contains_key(*host));
        if curved.is_empty() {
            return Curved {
                hosts,
                rest: Vec::new(),
                judged: BTreeMap::new(),
            };
        }
        let flat = walker.request.resources.cpu_millis;
        let own = walker.curve.as_ref().map(|own| &own.curve);
        let fitted = self.fit_tables(&curved, &booking_of(own, flat));
        let by_own_curve = own.is_some() & !fitted.hosts.is_empty();
        for (host, refusal) in fitted.refused {
            self.book_refusal(&walker.job, map::worker(host), refusal);
        }
        // A job its curve fits a curve host is offered its best fit among those first: a plain host
        // books it its flat number, which looks emptier than the curve's burst to the pack limit,
        // and would take it from the hosts named to pack it by curve.
        let mut rest = if by_own_curve {
            std::mem::take(&mut hosts)
        } else {
            Vec::new()
        };
        let mut by_peak: Vec<&(&HostId, u64)> = fitted.hosts.iter().collect();
        by_peak.sort_by_key(|(_, fullest)| *fullest);
        let mut by_peak = by_peak.into_iter().map(|(host, _)| *host);
        hosts.extend(by_peak.next());
        rest.extend(by_peak);
        let judged = fitted
            .hosts
            .into_iter()
            .map(|(host, fullest)| (map::worker(host), fullest));
        Curved {
            hosts,
            rest,
            judged: judged.collect(),
        }
    }

    /// The placement of a round's `operation`: `granted`, the first try's on `only`, unless it
    /// placed nothing while `rest` (the hosts [`Engine::by_curve`] held back) is not empty;
    /// then the operation is placed again at `now` on `only` and `rest` together, so that a
    /// curve host the job's curve fits but the scheduler refuses for something else (its memory,
    /// say) never keeps it off a plain host. Answers the placement and the hosts the round
    /// offered in the end.
    pub(super) fn or_on_the_rest(
        &mut self,
        (operation, granted): (js_types::sched::OperationId, Option<Granted>),
        (only, rest): (BTreeSet<WorkerId>, BTreeSet<WorkerId>),
        now: FarmTime,
    ) -> (Option<Granted>, BTreeSet<WorkerId>) {
        if granted.is_some() | rest.is_empty() {
            return (granted, only);
        }
        let all: BTreeSet<WorkerId> = only.union(&rest).cloned().collect();
        // The second try asks the curve hosts again, and they refuse again: the first try's
        // refusals are dropped, so each host's refusal of the job is counted once.
        let _ = self.sched.take_refusals();
        let granted = self.place_again(operation, all.clone(), now);
        (granted, all)
    }

    /// The hosts of `curved` whose table `booking`, held to the host's cores, fits at every slot,
    /// each with the fullest slot of its charges with that booking added, and the refusal of each
    /// it does not fit.
    fn fit_tables<'a>(&self, curved: &[&'a HostId], booking: &[u64]) -> Fitted<'a> {
        let mut fitted = Fitted {
            hosts: Vec::new(),
            refused: Vec::new(),
        };
        let tables = curved
            .iter()
            .filter_map(|host| self.book.tables.get(*host).map(|table| (*host, table)));
        for (host, table) in tables {
            let booking = table.held(booking);
            match table.first_over(&booking) {
                Some(refusal) => fitted.refused.push((host, refusal)),
                None => fitted.hosts.push((host, table.fullest(&booking))),
            }
        }
        fitted
    }

    /// The first slot from now at which `walker`'s CPU fits `host` at every slot of its
    /// booking ([`HostTable::earliest`]), held to the host's cores, when `host` books by curve in
    /// this walk under [`Curves::On`]; `None` on any other host, whose CPU the walk cannot tell
    /// ahead.
    pub(super) fn cpu_start(&self, walker: &Walker, host: &HostId) -> Option<usize> {
        let table = self.book.tables.get(host);
        let table = table.filter(|_| self.curves == Curves::On);
        let flat = walker.request.resources.cpu_millis;
        let own = walker.curve.as_ref().map(|own| &own.curve);
        table.map(|table| table.earliest(&table.held(&booking_of(own, flat))))
    }

    /// What `walker` is charged at each slot from its start, as a placement adds it to its
    /// host's table ([`Engine::placed_by_curve`]).
    pub(super) fn charges_from_start(walker: &Walker) -> Vec<u64> {
        let flat = walker.request.resources.cpu_millis;
        charges_of(walker.curve.as_ref().map(|own| &own.curve), 0, flat)
    }

    /// Tells `judged`, the fullest booked slot of each curve host the job may be placed on, to
    /// the scheduler for `operation`: its pack limit reads that figure as the host's booked CPU.
    pub(super) fn judge_cpu(
        &mut self,
        operation: js_types::sched::OperationId,
        judged: BTreeMap<WorkerId, u64>,
    ) {
        if !judged.is_empty() {
            self.sched.set_cpu_judged(operation, judged);
        }
    }

    /// Keeps the prediction of `walker`'s placement on `host` at `now` ([`predict`]), then adds
    /// `walker` to its table, charged at age 0 and held to the host's cores (under
    /// [`Curves::Shadow`] too, where the table follows the flat placements), and forgets whether
    /// the shadow logged it while it waited.
    pub(super) fn placed_by_curve(&mut self, walker: &Walker, host: &HostId, now: FarmTime) {
        self.predict(walker, host, now);
        self.book.shadowed.remove(&walker.job);
        let charges = Self::charges_from_start(walker);
        self.book
            .tables
            .get_mut(host)
            .into_iter()
            .for_each(|table| {
                let held = table.held(&charges);
                table.add(&held, (false, false));
            });
    }

    /// Keeps the fullest booked slot of each curve host as the walk ended, for `/metrics`, and
    /// ends the memory shadow's walk at `now`.
    pub(super) fn end_curve_walk(&mut self, now: FarmTime) {
        self.end_memory_walk(now);
        let peaks = self.book.tables.iter();
        self.book.peaks = peaks
            .map(|(host, table)| (host.clone(), table.peak()))
            .collect();
    }
}

/// [`reading`] of the host the scheduler's `view` shows, `seen` the slot-0 charges of its jobs
/// the newest reading covers and of those of them that book a curve; a host in fallback has no
/// usable reading.
fn reading_of(view: &LoadView, flat_sum: u64, seen: (u64, u64)) -> (u64, u64, u64) {
    let measured = view.measured_cpu_millis.filter(|_| !view.fallback);
    let bookings = view.predicted_cpu_millis.saturating_add(view.vm_cpu_millis);
    // A host with no usable reading (none yet, a stale or implausible one) keeps the scheduler's
    // own charge as the floor of what it books, as the scheduler charges it.
    let bookings = if view.fallback {
        bookings.max(view.left_cpu_millis)
    } else {
        bookings
    };
    reading(
        bookings,
        flat_sum,
        (measured.map(u64::from), view.vm_cpu_millis),
        seen,
    )
}

impl SchedPlacer {
    /// Reads from `jobs` the class and the start of each live job of `live` the engine has not
    /// read a start of, under the curve mode: a read that fails is logged and the job is
    /// charged its flat number.
    pub(super) fn read_live_curves<S: js_state::Store, I: IdSource>(
        &self,
        jobs: &JobStore<S, I>,
        live: &[AllocationRecord],
    ) {
        let unread = self.engine().sync_live_curves(live);
        for id in unread {
            match jobs.get_job(&id) {
                Ok(found) => {
                    let mut engine = self.engine();
                    found.iter().for_each(|job| engine.read_live_curve(job));
                }
                Err(error) => {
                    warn!(job = %id, %error, "a live job was not read; it is charged its flat number")
                }
            }
        }
    }

    /// The capacity the store holds a placement of `job` on `host` to: that of the host's offer
    /// in `hosts`, its CPU lifted when the host books by curve.
    pub(super) fn commit_capacity_of(
        &self,
        hosts: &JobHosts<'_>,
        host: &HostId,
    ) -> Option<Capacity> {
        let capacity = jobs::capacity_of(hosts, host);
        self.engine().commit_capacity(host, capacity)
    }
}

#[path = "curve_fill.rs"]
mod fill;
pub(super) use fill::Fill;

#[path = "curve_split.rs"]
mod split;

#[path = "curve_shadow.rs"]
pub(super) mod shadow;

#[path = "predict.rs"]
mod predict;

#[cfg(test)]
#[path = "predict_tests.rs"]
mod predict_tests;

#[cfg(test)]
#[path = "curve_room_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "curve_kind_tests.rs"]
mod kind_tests;

#[cfg(test)]
#[path = "curve_pass_tests.rs"]
mod pass_tests;

#[cfg(test)]
#[path = "curve_canary_tests.rs"]
mod canary_tests;

#[cfg(test)]
#[path = "curve_spread_tests.rs"]
mod spread_tests;

#[cfg(test)]
#[path = "curve_squeeze_tests.rs"]
mod squeeze_tests;

#[cfg(test)]
#[path = "curve_two_servers_tests.rs"]
mod two_servers_tests;

#[cfg(test)]
#[path = "curve_backfill_tests.rs"]
mod backfill_tests;

#[cfg(test)]
#[path = "curve_burst_tests.rs"]
mod burst_tests;

#[cfg(test)]
#[path = "curve_wave_tests.rs"]
mod wave_tests;

#[cfg(test)]
#[path = "curve_both_tests.rs"]
mod both_tests;
