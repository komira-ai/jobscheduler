//! What a host has room for by CPU curve under `--placement-curves on`
//! (`docs/design/placement-profiles-live.md`, sections 3 to 5): the host's CPU as one sum over the
//! offsets ahead, the packing rule over it, and what `/metrics` reads of it.
//!
//! A host the settings book by curve ([`crate::curves::CurveHosts::books`]) has, for each walk, a
//! table ([`HostTable`], over [`js_sizing::HostSum`]): the exact sum, to the millisecond, of its
//! jobs' step functions. Each of its running jobs is a term: its class's curve, each point the
//! recency-weighted mean of the kept runs still running there ([`JobSizes::ahead_of`]), read from
//! the job's age on, so two jobs of a class at different ages are summed at their own ages and a
//! job's charge at a moment of its age does not change as it ages; a term ends where the class's
//! longest run ends. A job
//! whose class has no run, or that has outlived every kept run, is its flat figure for the first
//! 62 s and nothing after; a job placed and not started is a term at age 0. What the scheduler
//! holds beyond the jobs, `L`, is added at every offset, and the host's reading is one signed host
//! term `h` faded into the sum over the next 62 s ([`js_sizing::FADE_PERMILLE`]): the reading less
//! what the jobs it holds are predicted to be using and less `L` ([`reading`]), never above 0 when
//! no job ran in the reading, which is then the host's own use and no job's. Nothing is a
//! maximum of two figures and no job is counted in the reading and again as itself. A job whose
//! host reported its end is no term, though its allocation is held until the host's next listing
//! leaves it out ([`Ended`]): the sum is over running jobs.
//!
//! A job fits the host when, at every point of its curve above 0, the largest total over the
//! point plus its figure is within the host's cores ([`HostTable::first_over`]): each term is held
//! to the host's cores, the most a job can use there, and the limit is the cores, with no slack. A
//! new job's curve is the one a running job of its class at age 0 is read by. This replaces the
//! CPU axis of the store's capacity check and the scheduler's CPU test on that host; memory, disk,
//! GPUs and the rest stay as they are. A host the settings do not book, and every host under
//! [`Curves::Off`] and [`Curves::Shadow`], is judged as ever. A job whose curve fits a curve host is
//! offered the curve host it fits best first (where the sum is lowest at its fullest,
//! [`HostTable::fullest`]), and the other hosts only when that one does not take it
//! ([`Curved::rest`]): elsewhere it books its flat number, which a host fills more slowly than its
//! curve's burst, so without that a host the settings do not name would take the jobs the curve
//! hosts are named to pack. Under [`Curves::Shadow`] the engine keeps the same live jobs and
//! tables, and judges each flat placement round by them only to log the jobs the curve rule would
//! place differently ([`shadow`]); nothing it places, books or refuses reads them, and a
//! placement's commit keeps the projection of its host as a record of what the placer saw
//! ([`predict`]). The engine learns each live job's class, start and end from the job table once a pass
//! ([`SchedPlacer::read_live_curves`]); a job whose record cannot be read is charged its flat
//! number for its life, as one that named its CPU is, and, its start unknown, is in no reading. A
//! job whose class has no kept run, or that has outlived every kept run, is charged its flat
//! number for the first 62 s.
//!
//! The store holds a placement on a curve host to every axis but its CPU
//! ([`Engine::commit_capacity`]), which it cannot judge by curve; what keeps two servers (an
//! update's overlap) from both booking the room is that each placement carries the host's live
//! allocations it was decided on, and the store refuses it when the host holds another
//! ([`js_jobs::Placement::seen`]). A curve is judged only here: the booking a job is stored and
//! committed with, and its agent's `cpu.weight`, are its flat number in every mode.
//!
//! A job of a curve class that no curve host fits waits, however long, and is never tested with
//! its flat number instead: its flat number is its class's sustained level, below its bursts.
//! It cannot starve. The walk takes the queue in its order (the higher priority first, then the
//! earlier submit), and the first job placed nowhere holds the curve host where its curve fits
//! first, at that start ([`HostTable::earliest`], [`js_sched::walk_in_order`]), and its curve
//! joins that host's sum from that start for the rest of the walk (`jobs_backfill`): a job behind
//! it takes that host only if it fits the sum with the held job in it, so a job submitted later
//! takes none of the room it waits for there; and since its curve is held to each host's cores,
//! the host it holds fits it once the host's other jobs' curves and its reading leave room: a
//! host with no job running leaves all its cores but what the scheduler holds there beyond its
//! jobs, whatever its own use.

use std::collections::{BTreeMap, BTreeSet};

use js_jobs::{
    AllocationId, AllocationRecord, AllocationStep, Booked, Capacity, IdSource, JobId, JobRecord,
    JobState, JobStore, Needs,
};
use js_sched::Refusal;
use js_sizing::{HostSum, JobCurve, JobTerm, Key};
use js_types::sched::{FarmTime, WorkerId};
use js_types::{CpuBasis, HostId, Slots};
use tracing::warn;

use super::curve_oldest::{OldestRoom, OldestWatch};
use super::jobs::JobHosts;
use super::jobs_walker::Walker;
use super::memory_room::FOR_LIFE_MS;
use super::{Engine, jobs};
use crate::curves::{CurveView, SumView, TERM_OFFSETS_MS, TermSource, TermTotals};
use crate::map;
use crate::place::SchedPlacer;
use crate::sizes::{
    CurveCache, Curves, FLAT_TERM_MS, JobSizes, MeanKeys, Resource, SIZE_FALLBACK_LABEL,
    class_name, millis, prediction_slots,
};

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
    /// The keys of its class, target class and kind, once its record is read, when it left its
    /// CPU at 0 ([`leaves_cpu`]): it is read by its class's curve at its age, its target class's
    /// while its class has none, or under `--placement-kind-curves on` its kind's while neither
    /// has one ([`JobSizes::ahead_of`]). A job that named its CPU, or whose record is unread, is
    /// charged its flat number for its life ([`FOR_LIFE_MS`]), as it was booked.
    pub(super) cpu_keys: Option<MeanKeys>,
    /// Its class, once its record is read, when it left its memory at 0 ([`leaves_memory`]):
    /// the memory shadow projects it by its class's memory curve. A job that named its memory is
    /// projected at its flat memory booking.
    pub(super) memory_key: Option<Key>,
    /// What its memory curve and its flat memory figure are read from, once its record is read,
    /// when it left its memory at 0: its host's memory sum reads it ([`super::memory_sum`]).
    pub(super) mean_keys: Option<MeanKeys>,
    /// When it started, in milliseconds since the epoch, once it has.
    pub(super) started_ms: Option<u64>,
    /// How it ended, once its record is read to have, while its allocation is not freed yet.
    pub(super) ended: Option<Ended>,
}

/// How a job whose allocation is not freed yet ended.
#[derive(Debug, Clone, Copy)]
pub(super) enum Ended {
    /// Its host reported that its process ended: it uses no CPU any more, and is no term of its
    /// host's CPU sum.
    ByHost {
        /// When the store recorded the end, in milliseconds since the epoch.
        at_ms: u64,
        /// The mean CPU of its run in millicores, its measured CPU time over the time from its
        /// start to its end; 0 when its host reported no usage or its start is not known.
        mean_millis: u64,
    },
    /// Any other end (cancelled, lost, its host silent, not started): its container may still run,
    /// and it stays charged until its allocation is freed.
    Unconfirmed,
}

impl Ended {
    /// How `job` ended, by its record; `None` while it has not.
    fn of(job: &JobRecord) -> Option<Self> {
        // These two states are only ever an end the host reported ([`js_jobs::JobEnd::state`]).
        let reported = matches!(job.state, JobState::Succeeded | JobState::Failed);
        let at_ms = job.ended_at.filter(|_| reported);
        let at_ms = at_ms.map(|at| millis(at.as_duration()));
        let result = job.result.as_ref();
        let usage = result.and_then(|result| result.usage.as_ref());
        let started = job.started_at.map(|at| millis(at.as_duration()));
        let by_host = |at_ms: u64| {
            let mean = usage.zip(started).map(|(usage, started)| {
                let ran = at_ms.saturating_sub(started).max(1);
                scale(millis(usage.cpu_time), 1000, ran)
            });
            Ended::ByHost {
                at_ms,
                mean_millis: mean.unwrap_or(0),
            }
        };
        let ended = at_ms.map_or(Ended::Unconfirmed, by_host);
        job.state.is_ended().then_some(ended)
    }
}

/// The CPU curve of a queued job whose class has one, or whose kind has one under
/// `--placement-kind-curves on`.
#[derive(Debug, Clone)]
pub(super) struct Shaped {
    /// What the job is predicted to use from its start, in millicores, from the curve of its class
    /// at age 0; not yet held to a host's cores.
    pub(super) curve: JobCurve,
}

/// The curve of a queued job's kind, when its class and target class have no curve and its kind
/// has one ([`JobSizes::kind_curve_of`]), for the prediction its placement keeps.
#[derive(Debug, Clone)]
pub(super) struct KindCurve {
    /// The kind's name, its `size-fallback` label.
    pub(super) name: String,
    /// What the kind's curve predicts at each slot, in millicores, in the slots of a prediction
    /// ([`prediction_slots`]).
    pub(super) slots: Slots,
}

/// What the live curve mode keeps beside the scheduler.
#[derive(Debug, Default)]
pub(super) struct CurveBook {
    /// The live allocations of the job table on hosts, as of the last pass, with what the
    /// engine read of their jobs.
    pub(super) live: BTreeMap<JobId, LiveJob>,
    /// The table of each curve host of the walk under way, or of the last walk.
    pub(super) tables: BTreeMap<HostId, HostTable>,
    /// Each curve host of the walk under way held for a job that waits, its table with that job's
    /// CPU curve in it from its expected start ([`Engine::hold_for`]): what a job behind it is
    /// judged by there. `/metrics` and the predictions read [`CurveBook::tables`].
    pub(super) held: BTreeMap<HostId, HostTable>,
    /// The curves the walk under way has read, so a class's runs are weighed once at its time.
    pub(super) curves: CurveCache,
    /// The hosts the walk under way, or the last walk, was offered, and when it ran.
    walked: (BTreeSet<HostId>, FarmTime),
    /// Each curve host's sum as the last walk ended: its total now, the largest total it reaches
    /// ahead and where.
    sums: BTreeMap<HostId, SumView>,
    /// What each curve host's live jobs' terms added up to as the last walk began, by the history
    /// each is read from.
    terms: BTreeMap<HostId, TermTotals>,
    /// Under [`Curves::Shadow`], the queued jobs logged as placed by their curve while the flat
    /// placement placed them nowhere: logged once while they wait, until placed or gone from the
    /// queue ([`shadow`]).
    shadowed: BTreeSet<JobId>,
    /// The oldest queued job of the pass and what the walk found of its CPU room on the tables
    /// ([`super::curve_oldest`]).
    pub(super) oldest: OldestWatch,
    /// What each job placed in the walk under way was predicted, kept until the walk hands the
    /// placements to their commits ([`predict`]).
    predictions: BTreeMap<JobId, js_types::Prediction>,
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
    /// For each curve host the job fits, the fullest the host's sum gets with the job added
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
    /// holds the store to), the memory lifted off a host whose memory the walk judges by the sum of
    /// its jobs' memory curves ([`crate::room::Room::judge_memory`], `Engine::within_memory`, held to the store the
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
        let (host_sums, host_terms) = match self.curves {
            Curves::On => (self.book.sums.clone(), self.book.terms.clone()),
            Curves::Shadow | Curves::Off => (BTreeMap::new(), BTreeMap::new()),
        };
        let host_peaks = host_sums.iter().map(|(host, sum)| (host.clone(), sum.max));
        let view = CurveView {
            curve_classes,
            flat_classes,
            checks,
            host_peaks: host_peaks.collect(),
            host_sums,
            host_terms,
            predictions: self.records.view.clone(),
            memory_curve_classes,
            memory_flat_classes,
            memory_checks,
        };
        (self.curves != Curves::Off).then_some(view)
    }

    /// Brings the live curve jobs to `live`, the live allocations of the job table: an entry
    /// whose allocation is gone (or placed again) is dropped, each share allocation not held is
    /// taken up, and the jobs to be read are answered: those not known to have ended whose start is
    /// not known, or whose allocation is releasing (the job ended, or is asked to). Nothing under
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
                    cpu_keys: None,
                    memory_key: None,
                    mean_keys: None,
                    started_ms: None,
                    ended: None,
                });
        }
        let releasing = live
            .iter()
            .filter(|allocation| allocation.step == AllocationStep::Releasing);
        let releasing: BTreeSet<AllocationId> = releasing
            .map(|allocation| allocation.allocation_id)
            .collect();
        let unread = self.book.live.iter().filter(|(_, held)| {
            held.ended.is_none()
                & (held.started_ms.is_none() | releasing.contains(&held.allocation))
        });
        unread.map(|(job, _)| job.clone()).collect()
    }

    /// Records what the record of a live job says: its class and kind, when it started and how it
    /// ended.
    fn read_live_curve(&mut self, job: &JobRecord) {
        let started = job.started_at.map(|at| millis(at.as_duration()));
        let key = JobSizes::key_of(job);
        self.sizes.name_in_use(job);
        let held = self.book.live.get_mut(&job.id);
        held.into_iter().for_each(|held| {
            held.cpu_keys = leaves_cpu(job).then(|| JobSizes::mean_keys_of(job));
            held.memory_key = leaves_memory(job).then(|| key.clone());
            held.mean_keys = leaves_memory(job).then(|| JobSizes::mean_keys_of(job));
            held.started_ms = started;
            held.ended = Ended::of(job);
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
        let offered: BTreeSet<HostId> = hosts.iter().map(|host| (*host).clone()).collect();
        // The classes of the jobs walked are in use: the profiles let none of them go.
        self.sizes.name_all_in_use(queued);
        self.book.curves.clear();
        self.book.held.clear();
        self.remaining.held.clear();
        self.begin_memory_walk(&hosts, queued, now);
        let ids: BTreeSet<&JobId> = queued.iter().map(|job| &job.id).collect();
        self.book.shadowed.retain(|job| ids.contains(job));
        self.book.predictions.clear();
        let curved: Vec<&HostId> = hosts
            .into_iter()
            .filter(|host| self.judges_by_curve(host))
            .collect();
        let mut tables = BTreeMap::new();
        for host in curved {
            let table = self.table_of(host, now);
            tables.insert(host.clone(), table);
        }
        self.book.tables = tables;
        self.record_walk(&offered, now);
        self.book.walked = (offered, now);
    }

    /// Whether `term`, a new job's CPU from its start, fits the table of some curve host of the
    /// walk, and which hosts the walk judges by their tables ([`super::curve_oldest`]).
    pub(super) fn room_for(&self, term: &JobCurve) -> OldestRoom {
        let tables = &self.book.tables;
        OldestRoom {
            fits: tables.values().any(|table| table.fits(term)),
            hosts: tables.keys().cloned().collect(),
        }
    }

    /// The CPU sum `host` is judged by in this walk: its table with the job it is held for in it
    /// ([`Engine::hold_for`]), else its table.
    pub(super) fn cpu_table(&self, host: &HostId) -> Option<&HostTable> {
        let held = self.book.held.get(host);
        held.or_else(|| self.book.tables.get(host))
    }

    /// The cores of `worker` and the most a host judged by the scheduler's own CPU test may be
    /// booked, its cores times the CPU slack (0 and 0 for a worker the scheduler does not know). A
    /// curve host is held to its cores alone.
    fn limit_of(&self, worker: &WorkerId) -> (u64, u64) {
        let slack = u64::from(self.cpu_slack_permille);
        let cores = self
            .sched
            .capacity(worker)
            .map_or(0, |capacity| capacity.cpu_millis);
        (cores, scale(cores, 1000 + slack, 1000))
    }

    /// What the newest window of `host` read, as its table charges it ([`reading::reading_of`]):
    /// `None` for a host with no usable reading.
    pub(super) fn cpu_reading(&self, host: &HostId) -> Option<u64> {
        let worker = map::worker(host);
        let (cores, _) = self.limit_of(&worker);
        let view = self.sched.load_view(&worker);
        view.and_then(|view| reading::reading_of(&view, cores))
    }

    /// The table of `host` as the walk at `now` finds it: a term for each of its live jobs but those
    /// its host reported ended ([`Ended::ByHost`]), held to the host's cores, `L` and the host term
    /// of its reading ([`reading`]), with what the terms add up to by the history each is read from
    /// ([`TermTotals`]). The scheduler holds an ended job's booking until its allocation is freed,
    /// so `L` leaves it out as it does a running job's.
    pub(super) fn table_of(&mut self, host: &HostId, now: FarmTime) -> HostTable {
        let worker = map::worker(host);
        let (cores, _) = self.limit_of(&worker);
        let live = self.book.live.values().filter(|held| held.host == *host);
        let (mut ended, mut running) = (Vec::new(), Vec::new());
        let mut flat_sum = 0u64;
        for held in live {
            flat_sum = flat_sum.saturating_add(held.flat_millis);
            if let Some(Ended::ByHost { at_ms, mean_millis }) = held.ended {
                ended.push((mean_millis, held.started_ms.unwrap_or(at_ms), at_ms));
            } else {
                running.push((held.flat_millis, held.cpu_keys.clone(), held.started_ms));
            }
        }
        let mut terms = Vec::with_capacity(running.len());
        let mut started_at = Vec::with_capacity(running.len());
        let mut by_source = TermTotals::new();
        for (flat, keys, started) in running {
            let (curve, source) = self.live_curve((flat, keys.as_ref(), started), now);
            let term = JobTerm::new(curve.capped(cores));
            let totals = by_source.entry(source).or_insert([0; 2]);
            for (total, offset) in totals.iter_mut().zip(TERM_OFFSETS_MS) {
                *total = total.saturating_add(term.at(offset));
            }
            terms.push(term);
            started_at.push(started);
        }
        let view = self.sched.load_view(&worker);
        let leases = view
            .as_ref()
            .map_or(0, |view| reading::leases_of(view, flat_sum));
        let read = view
            .as_ref()
            .and_then(|view| reading::reading_of(view, cores));
        let read = read.zip(self.reading_window(host));
        let host_term = read.map_or(0, |(read, window)| {
            let ran = started_at
                .iter()
                .any(|started| reading::ran_in(*started, window));
            let held = terms.iter().zip(&started_at);
            let held = held.map(|(term, started)| {
                reading::in_reading(term.curve().value_at(0), *started, window)
            });
            let gone = ended.iter().map(|(mean, started, ended)| {
                reading::ended_in_reading(*mean, (*started, *ended), window)
            });
            let held = held.chain(gone).fold(0u64, u64::saturating_add);
            let ended_in = ended
                .iter()
                .any(|(_, started, ended)| reading::ran_ms((*started, *ended), window) > 0);
            let signed = reading::host_term(read, held, leases, ran | ended_in);
            signed.clamp(i128::from(i64::MIN), i128::from(i64::MAX)) as i64
        });
        HostTable::new(HostSum::new(terms, leases, host_term), cores).with_terms(by_source)
    }

    /// What a live job is predicted to use from now, in millicores, not yet held to the host's
    /// cores, and the history it is read from: its class's curve read from its age (age 0 for a
    /// job placed and not started), its target class's or its kind's while its class has none, its
    /// flat figure for the first 62 s when none of them has a run or it has outlived every kept run
    /// of the one it is read by ([`JobSizes::ahead_of`]), and its booked flat number for its life
    /// ([`FOR_LIFE_MS`]) when it named its CPU or its record is not read (`keys` is `None`), as the
    /// memory sum charges a job that named its memory.
    fn live_curve(
        &mut self,
        (flat, keys, started): (u64, Option<&MeanKeys>, Option<u64>),
        now: FarmTime,
    ) -> (JobCurve, TermSource) {
        let Some(keys) = keys else {
            return (JobCurve::held(flat, FOR_LIFE_MS), TermSource::Named);
        };
        let held = || (JobCurve::held(flat, FLAT_TERM_MS), TermSource::Flat);
        let age = started.map_or(0, |at| now.as_millis().saturating_sub(at));
        let curves = &mut self.book.curves;
        let ahead = self.sizes.ahead_of(keys, Resource::Cpu, (age, now), curves);
        ahead.map_or_else(held, |ahead| (ahead.term(), ahead.source))
    }

    /// `walker` with the CPU curve it is judged by, when it has one: its job left its CPU at 0 (it
    /// is `job`'s sized form), the mode is on (or shadow, which only judges by it) and its class
    /// has a curve (it has kept a CPU run), or its class has none and its target class has one, or
    /// (under `--placement-kind-curves on`) neither has one and its kind has one
    /// ([`JobSizes::ahead_of`]), however long the job has waited; with the
    /// flat figure it is charged for the first 62 s when it has none ([`Walker::cpu_flat`]); with
    /// its kind's curve when that is the one it has, judged by it or not; and with its class's name
    /// unless the mode is off.
    pub(super) fn shaped(&mut self, walker: Walker, job: &JobRecord, now: FarmTime) -> Walker {
        let leaves = leaves_cpu(job);
        let reads = leaves & (self.curves != Curves::Off);
        let keys = JobSizes::mean_keys_of(job);
        let curves = &mut self.book.curves;
        let ahead = reads.then(|| self.sizes.ahead_of(&keys, Resource::Cpu, (0, now), curves));
        let ahead = ahead.flatten();
        let kind = reads.then(|| self.sizes.kind_curve_of(&keys, now, curves));
        let curve = ahead.as_ref().and_then(|ahead| ahead.curve.clone());
        let cpu_flat = ahead.map_or(walker.cpu_flat, |ahead| ahead.flat);
        let cpu_basis = match (self.curves, leaves) {
            (Curves::Off, _) => CpuBasis::NoProfile,
            (_, false) => CpuBasis::Named,
            (_, true) => self.sizes.cpu_basis(&keys.own, curve.as_ref()),
        };
        let name = job.spec.labels.get(SIZE_FALLBACK_LABEL).map(str::to_owned);
        let slots = kind.flatten().as_ref().and_then(prediction_slots);
        let kind_curve = name
            .zip(slots)
            .map(|(name, slots)| KindCurve { name, slots });
        let class = (self.curves != Curves::Off).then(|| class_name(job));
        let memory = self.queued_memory(job, walker.charge.memory_bytes, now);
        Walker {
            curve: curve.map(|curve| Shaped { curve }),
            memory,
            cpu_flat,
            cpu_named: !leaves,
            class,
            cpu_basis,
            kind_curve,
            ..walker
        }
    }

    /// The hosts of `free` the curve rule leaves `walker`; under [`Curves::On`]: those that are no
    /// curve host of the walk, and the curve hosts it fits at every point of its curve above 0, its
    /// curve held to each host's cores. A curve host it does not fit is refused as `cpu-curve`,
    /// with the first point over the cores. A walker with a curve that fits none of the curve hosts
    /// is placed on none of them, however long it has waited. Of the curve hosts it fits, it is
    /// offered first the one whose sum is lowest at its fullest with it added
    /// ([`HostTable::fullest`], the first of them in the walk's order on a tie): the best fit,
    /// where its predicted peaks overlap least with the running jobs'. The other curve hosts it fits
    /// are held back with [`Curved::rest`], for when the scheduler refuses that one for something
    /// else.
    pub(super) fn by_curve<'a>(&mut self, walker: &Walker, free: Vec<&'a HostId>) -> Curved<'a> {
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
        let fitted = self.fit_tables(&curved, &walker.cpu_term());
        let by_own_curve = walker.curve.is_some() & !fitted.hosts.is_empty();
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

    /// The hosts of `curved` whose sum `term`, held to the host's cores, fits at every point of it
    /// above 0, each with the fullest the sum gets with that term added, and the refusal of each it
    /// does not fit.
    fn fit_tables<'a>(&self, curved: &[&'a HostId], term: &JobCurve) -> Fitted<'a> {
        let mut fitted = Fitted {
            hosts: Vec::new(),
            refused: Vec::new(),
        };
        let tables = curved
            .iter()
            .filter_map(|host| self.cpu_table(host).map(|table| (*host, table)));
        for (host, table) in tables {
            match table.first_over(term) {
                Some(refusal) => fitted.refused.push((host, refusal)),
                None => fitted.hosts.push((host, table.fullest(term))),
            }
        }
        fitted
    }

    /// Where, at or after `from_ms` from now, `walker`'s CPU fits `host` ([`HostTable::earliest`]),
    /// held to the host's cores, when `host` books by curve in this walk under [`Curves::On`];
    /// [`CpuStart::NotCurved`] on any other host, whose CPU the walk cannot tell ahead.
    pub(super) fn cpu_start(&self, walker: &Walker, host: &HostId, from_ms: u64) -> CpuStart {
        let table = self.cpu_table(host);
        let table = table.filter(|_| self.curves == Curves::On);
        table.map_or(CpuStart::NotCurved, |table| {
            table
                .earliest(&walker.cpu_term(), from_ms)
                .map_or(CpuStart::Never, CpuStart::At)
        })
    }

    /// Tells `judged`, the fullest sum of each curve host the job may be placed on, to the
    /// scheduler for `operation`: its pack limit reads that figure as the host's booked CPU.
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
    /// `walker` to its table, as a term at age 0 held to the host's cores (under
    /// [`Curves::Shadow`] too, where the table follows the flat placements), and forgets whether
    /// the shadow logged it while it waited.
    pub(super) fn placed_by_curve(&mut self, walker: &Walker, host: &HostId, now: FarmTime) {
        self.predict(walker, host, now);
        self.record_placed_by_walk(walker, host, now);
        self.book.shadowed.remove(&walker.job);
        let term = walker.cpu_term();
        let table = self.book.tables.get_mut(host).into_iter();
        let held = self.book.held.get_mut(host);
        table.chain(held).for_each(|table| table.add(&term));
    }

    /// Keeps each curve host's sum as the walk ended (its total now, its largest total and where
    /// that is first reached) and what its live jobs' terms added up to by source, for
    /// `/metrics`, and ends the memory shadow's walk. A host the walk
    /// did not offer (cordoned, draining or held) that books by curve has its table built at the
    /// walk's time all the same ([`Engine::table_of`]): what `/metrics` books of it is its sum, as
    /// of every curve host, not its flat bookings.
    pub(super) fn end_curve_walk(&mut self) {
        let (offered, now) = self.book.walked.clone();
        self.end_memory_walk(&offered, now);
        let mut sums = BTreeMap::new();
        let mut terms = BTreeMap::new();
        for (host, table) in &self.book.tables {
            sums.insert(host.clone(), table.view());
            terms.insert(host.clone(), table.terms().clone());
        }
        let unoffered = self.hosts.keys().filter(|host| !offered.contains(*host));
        let unoffered = unoffered.filter(|host| self.books_by_curve(host));
        let unoffered: Vec<HostId> = unoffered.cloned().collect();
        for host in unoffered {
            let table = self.table_of(&host, now);
            sums.insert(host.clone(), table.view());
            terms.insert(host, table.terms().clone());
        }
        self.book.sums = sums;
        self.book.terms = terms;
    }
}

/// Where a job's CPU fits a host ([`Engine::cpu_start`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum CpuStart {
    /// The host is no curve host of the walk: nothing tells when its CPU has room.
    NotCurved,
    /// A curve host whose sum has no start from which the job fits, even with every job ended.
    Never,
    /// The first start, in milliseconds from now, from which the job fits.
    At(u64),
}

impl SchedPlacer {
    /// Reads from `jobs` the class, the start and the end of each live job of `live` the engine
    /// has to read ([`Engine::sync_live_curves`]), under the curve mode: a read that fails is
    /// logged, and the job is charged as the last read left it, its flat number before the first.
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

#[path = "curve_reading.rs"]
mod reading;

#[path = "curve_table.rs"]
mod table;
use table::HostTable;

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
#[path = "curve_peak_tests.rs"]
mod peak_tests;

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
