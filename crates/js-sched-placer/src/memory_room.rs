//! Memory booked by the host's memory over time, under `--placement-curves on`, on the memory curve
//! hosts (every host that books CPU by curve, unless `--memory-curve-hosts` narrows them:
//! [`crate::curves::MemoryCurveHosts`]) whose agent reports what the host holds outside its jobs
//! ([`js_types::sched::usage::NodeLoad::nonjob_memory_bytes`], with what its jobs hold, in its last
//! reading), a memory cap on its jobs ([`js_caps::MEMORY_CAP_BYTES`]) at or below the host's memory
//! or, on a Mac, whether macOS's compressor and swap are active ([`js_caps::COMPRESSOR`]): a host's
//! memory is judged by the sum of its jobs' memory curves at their own ages
//! ([`js_sizing::HostSum`], in bytes), not by the sum of its jobs' flat memory bookings.
//!
//! A judged host is judged only when its agent also last said (in its hello, or a heartbeat since:
//! [`Engine::host_reshaped`]) that it has a swap to fall back on when its jobs hold more than they
//! were predicted to: swap of more than 0 bytes ([`js_caps::SWAP_BYTES`]) with zswap on
//! ([`js_caps::ZSWAP`]), or macOS's compressor and swap active ([`js_caps::COMPRESSOR`] `true`).
//! The swap is the host's emergency fallback for a prediction that was wrong: the sum never counts
//! it as room, and the aim is that no job's memory goes to it under full load. At each walk, each such
//! host that the room holds to a memory capacity has a sum ([`HostCharge`]): from its last reading
//! however old, or, before its first, of its jobs' terms and the scheduler's other leases alone,
//! with no host term. A reading stands until a newer one comes, so a host whose agent is late (a
//! thrashing host's agent samples and sends slowly), or whose heartbeats bring no reading, is
//! judged by what it last showed and never reads as room. The sum's total `s` ahead is
//! ([`super::memory_sum`] says how each term is read): - each live job's term: its class's memory
//! curve read from the job's age on, each point the   recency-weighted mean of the kept runs still
//! running there (a run that ended is left out of   the points past its end, never counted 0, so
//! what a job is charged at a moment of its age does   not change as it outlives the shorter runs;
//! the term ends where the class's runs end; a job that has outlived every kept run of its class is
//! its class's flat figure, below, not its target class's curve); a   job whose class has kept no
//! run and none of whose runs measured a memory figure is read by its target class's curve, else
//! its kind's (the class its `size-fallback`
//! label names, under   `--placement-kind-curves on`), from its age, the kind's following from
//! where the target class's ends; a class of that chain that has kept no run but whose runs
//! measured a memory figure (the profiles' bound dropped it) ends the chain, and a job with no
//! curve before it is the most that class's last 32 runs measured, with no margin;
//! a job none of whose classes has a curve with a point at its age is its flat figure (the mean
//! of its own class's last 32 peaks, else the larger of the mean and the 90th percentile, nearest
//! rank, of its target class's, its target kind's, its kind's, its fallback's or its client's, else the cold memory)
//! for as long as it runs: a job whose   memory demand is not known never drops out of
//! the sum while it runs, so a burst of a class   whose memory grows over minutes, which no reading
//! has seen yet, is charged the growth to come;   a job that named its memory is its booking for
//! its life. A job with a fresh report of its own   from its host (at most [`FRESH_MS`] old) is
//! charged at least the report for as long as it is predicted to run: at each offset up to its
//! curve's end, the larger of its curve there and the report (for life, the larger of its flat
//! figure and the report), never the two added; a report below the curve leaves the curve. There
//! is no 90th percentile, margin, cap at the flat booking or floor: the only figures are the
//! class's curve and the job's own reading; - `L`, the leases on the host that are not jobs
//! (action leases and VMs), at the flat memory the   scheduler charges them: its sum of every
//! lease's flat memory and the VMs' booked memory, less   the flat bookings of the host's jobs; -
//! `N`, what the host held outside its jobs at its last reading (the storage service, the agent,
//! the system's services and the kernel), at every offset ([`Engine::nonjob_charged`]); none on a
//! host whose last reading did not carry it, and none on a host whose agent caps its jobs at or
//! below its memory, whose memory is then the jobs' slice, which `N` is outside of; - the host
//! term, signed: the host's reading less what the jobs that had started by the time it   was taken
//! are predicted to hold and less `L`, faded over 62 s (a job with a fresh report is taken off it at its report, so
//! what the job holds is counted once, in its own term). The reading is what the actions   group
//! held ([`js_types::sched::usage::NodeLoad::jobs_memory_bytes`], the parent of every   lease's
//! group, swap and zswap counted once); an agent that does not send it is read by the   host's
//! non-file memory with its swap in use
//! ([`js_types::sched::usage::NodeLoad::host_swap_used_bytes`]), which holds what is outside the
//! jobs, so such a host is charged no `N`. A reading that saw no job is the host's own memory and
//! no job's: its host term is never above 0 (`memory_sum`).
//!
//! So the total now is the reading and `N` once the reading saw a job, and a reading that falls
//! lowers the sum as it rises raise it. A queued job fits such a host when, at every point of its
//! memory curve above 0, the largest total over the point plus the point's figure is within the
//! host's schedulable memory ([`Engine::within_memory`]): jobs whose peaks come at different times
//! share the host, and one that would meet the growth they still have to make, at the moment they
//! make it, does not. A host it does not fit is refused as `memory-curve`, with the sum at the
//! first point over, the job's figure there, the offset the sum is largest at and the readings'
//! correction in it ([`js_sched::CurveTerms`]). A job placed on it is added to the sum by the same
//! curve from age 0, as the walks after charge it. Where the jobs then hold more than they were
//! predicted to, the prediction was wrong: the jobs' slice (on a Mac, the whole host) gives their
//! memory to zswap (on a Mac, to its compressor and swap files) and the jobs slow down, nothing of
//! the scheduler's ends a job for it, and each job's next report raises its own term to what it
//! holds for the rest of its predicted run, so the walks place nothing more onto that memory.
//!
//! A judged host whose last hello (or a heartbeat since, [`Engine::host_reshaped`]) said no such
//! swap (no swap, zswap off or not reported, the
//! compressor or its swap inactive, or an agent of a release that reports neither; a host judged by
//! its cap or its compressor, as one that reports what it holds outside its jobs is judged only
//! with a swap) is not judged at all: every queued job is refused there as `memory-no-swap`, with
//! the swap facts its agent stated ([`Engine::book_no_swap`]), whatever its reading. It is refused
//! so until a hello or a heartbeat says otherwise; the facts are read from the host's shape at each
//! walk. Its start and end of such refusals are each said once ([`super::memory_no_swap`]).
//!
//! On a judged host the room leaves the host's memory to this test
//! ([`crate::room::Room::judge_memory`]), and the store is handed its capacity with the memory
//! lifted ([`Engine::commit_capacity`]): as for the CPU of a curve host, what keeps two servers
//! from both booking the room is the host's live allocations each placement carries
//! ([`js_jobs::Placement::seen`]). The scheduler is told that it does not judge such a host's
//! memory ([`js_sched::Scheduler::set_memory_judged`]): none of its memory tests of the job is made
//! there, the flat memory guard included. A Linux host is judged when its last reading carried what
//! the host held outside its jobs with what its jobs held and its agent last said a swap backs its
//! jobs: its sum charges that memory (`N`), so the jobs and the rest of the host are held together
//! within the host's memory, with no cap on the jobs. A Linux host whose last reading did not carry
//! it (an agent of an earlier release), or with no swap behind its jobs, is judged only when its
//! agent reports a memory cap on its jobs together at or below the host's memory
//! ([`js_caps::MEMORY_CAP_BYTES`], a `memory.max` on the agent's cgroup path, which the js-agent
//! package sets none of and a host may set by hand): the jobs together never take the memory
//! outside that cgroup. So hosts take an agent that reports it in any order: each is judged by what
//! its own agent reports. A Mac has no such cap; it is judged once its agent reports its
//! compressor, on or off. A host that reports none of them (a Linux agent of an earlier release on
//! a host with no `memory.max` on its agent's path, a Mac agent of a release before the compressor
//! fact), a host the settings do not book for memory, and every host under `shadow` keep the flat
//! test and the scheduler's flat memory guard.
//! The cap and the compressor are read from the host's last hello at each walk, what the host held
//! outside its jobs from its last reading. The stored booking stays the flat one in every mode.
//!
//! Under `shadow` and `on` every other host the room holds to a memory capacity and whose reading
//! is at most [`FRESH_MS`] old has the sum computed the same way, for the memory shadow's counts
//! ([`super::memory_shadow`]) and the record of what each prediction met ([`super::recorder`]).

use std::collections::{BTreeMap, BTreeSet};

use js_caps::{COMPRESSOR, FLAG_SET, MEMORY_CAP_BYTES, SWAP_BYTES, ZSWAP};
use js_jobs::JobId;
use js_sched::{CurveTerms, Refusal, RefusalKind};
use js_sizing::{HostSum, JobCurve, JobTerm, Peak};
use js_types::PREDICTION_SLOTS;
use js_types::sched::{FarmTime, OperationId, WorkerId};
use js_types::{HostId, Shape};

use super::Engine;
use super::jobs_walker::Walker;
use super::memory_shadow::FRESH_MS;
use crate::curves::SumView;
use crate::map;
use crate::sizes::{Curves, PREDICTION_SLOT_MS};

/// How far ahead, in milliseconds, a job charged for its life ends. A job that named its memory, or
/// whose record is unread, is charged for as long as there is: where it ends is no moment the host
/// has room, so a start that is only where it ends is no start ([`HostCharge::earliest`]).
pub(super) const FOR_LIFE_MS: u64 = 1 << 62;

/// A host's memory over the offsets ahead at a walk ([`js_sizing::HostSum`], in bytes), and the
/// memory it can book.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct HostCharge {
    /// What the host's jobs and leases are predicted to hold at each offset, the readings'
    /// correction faded in.
    sum: HostSum,
    /// The jobs of the sum's terms, in order: the live jobs, then the walk's placements.
    jobs: Vec<JobId>,
    /// The memory the host can book: its schedulable memory.
    limit: u64,
    /// `N`: what the host held outside its jobs at its last reading, charged at every offset in
    /// the sum's flat part beside `L` ([`Engine::nonjob_charged`]); 0 on a host not charged it.
    nonjob: u64,
}

impl HostCharge {
    /// The charge of `sum`, whose terms are those of `jobs` in order, on a host that can book
    /// `limit`, whose flat part holds `nonjob` (`N`) beside `L`.
    pub(super) fn new(sum: HostSum, jobs: Vec<JobId>, limit: u64, nonjob: u64) -> Self {
        Self {
            sum,
            jobs,
            limit,
            nonjob,
        }
    }

    /// The memory the host can book.
    pub(super) fn limit(&self) -> u64 {
        self.limit
    }

    /// `L`: what the scheduler holds on the host beyond its jobs, at every offset: the sum's flat
    /// part less `N`.
    pub(super) fn leases(&self) -> u64 {
        self.sum.leases().saturating_sub(self.nonjob)
    }

    /// What the total `s_ms` ahead says the actions group then holds, the jobs' reading: the
    /// total less `N`, which the reading does not hold, never below 0.
    pub(super) fn held_at(&self, s_ms: u64) -> u64 {
        self.sum.total_at(s_ms).saturating_sub(self.nonjob)
    }

    /// What `job`'s term is `s_ms` ahead, when it is one of the sum's.
    #[cfg(test)]
    pub(super) fn job_at(&self, job: &JobId, s_ms: u64) -> Option<u64> {
        let at = self.jobs.iter().position(|held| held == job)?;
        self.sum.terms().get(at).map(|term| term.at(s_ms))
    }

    /// The most the host's total reaches ahead, and where it first does.
    pub(super) fn peak(&self) -> Peak {
        self.sum.peak()
    }

    /// The sum as `/metrics` reads it: the total now, the largest total and where it first is.
    pub(super) fn view(&self) -> SumView {
        let peak = self.peak();
        SumView {
            now: self.sum.total_at(0),
            max: peak.total,
            max_offset_ms: peak.at_ms,
        }
    }

    /// Whether a job charged `term` from now fits the host at every point of it above 0.
    pub(super) fn fits(&self, term: &JobCurve) -> bool {
        self.sum.fit(term, 0, self.limit).is_ok()
    }

    /// Why a job charged `term` from now does not fit: a `memory-curve` refusal that names the sum
    /// at the first point that does not, the job's figure there, the limit, the offset at which the
    /// sum is largest over the point and the readings' correction in it ([`CurveTerms`]). `None`
    /// when it fits.
    pub(super) fn first_over(&self, term: &JobCurve) -> Option<Refusal> {
        let over = self.sum.fit(term, 0, self.limit).err()?;
        Some(Refusal {
            kind: RefusalKind::MemoryCurve,
            counted: over.total,
            new: over.new_term,
            limit: over.limit,
            measured_cpu_millis: None,
            terms: Some(CurveTerms {
                offset_ms: over.at_ms,
                correction: i128::from(over.correction),
            }),
        })
    }

    /// The first start at or after `from_ms`, in milliseconds from now, from which a job charged
    /// `term` fits at every point of it above 0 ([`HostSum::earliest_start_from`]); `None` when it
    /// fits from no start, even once every job has ended and the fade is gone, and when its first
    /// point above 0 would come only where a job charged for its life ends ([`FOR_LIFE_MS`]).
    pub(super) fn earliest(&self, term: &JobCurve, from_ms: u64) -> Option<u64> {
        let lead = term
            .steps()
            .find(|step| step.2 > 0)
            .map_or(0, |step| step.0);
        let start = self.sum.earliest_start_from(term, self.limit, from_ms);
        start.filter(|start| start.saturating_add(lead) < FOR_LIFE_MS)
    }

    /// The fullest the sum gets over a job's `term` with the term added ([`HostSum::fullest`]).
    pub(super) fn fullest(&self, term: &JobCurve) -> u64 {
        self.sum.fullest(term)
    }

    /// The charge with `job`, which waits for the host, in it: charged `term` from `start_ms` from
    /// now, when it is expected to start ([`JobTerm::starting`]).
    pub(super) fn with_waiter(&self, job: &JobId, term: &JobCurve, start_ms: u64) -> Self {
        let mut with = self.clone();
        with.sum.add(JobTerm::starting(term.clone(), start_ms));
        with.jobs.push(job.clone());
        with
    }

    /// Adds `job`, placed now and charged `term` from age 0, with no correction.
    pub(super) fn add(&mut self, job: &JobId, term: &JobCurve) {
        self.sum.add(JobTerm::new(term.clone()));
        self.jobs.push(job.clone());
    }

    /// The sum as a stored prediction records it, in the 65 slots it keeps (the first 64 of 2 s and
    /// one of the rest, each the largest total over it), less what the scheduler holds beyond the
    /// jobs, which the prediction keeps apart ([`HostCharge::leases`]), and less `N`, which it does
    /// not record: what is left is what the jobs' readings would show.
    pub(super) fn projected(&self) -> Vec<u64> {
        let leases = self.sum.leases();
        let totals = self.sum.peaks(PREDICTION_SLOT_MS, PREDICTION_SLOTS);
        totals
            .into_iter()
            .map(|total| total.saturating_sub(leases))
            .collect()
    }
}

#[cfg(any(test, feature = "test-support"))]
impl HostCharge {
    /// Each job of the sum with its term's curve, the readings' correction left out, in the
    /// sum's order ([`super::last_walk`]).
    pub(super) fn curves(&self) -> Vec<(JobId, JobCurve)> {
        let curves = self.sum.terms().iter().map(|term| term.curve().clone());
        self.jobs.iter().cloned().zip(curves).collect()
    }
}

#[cfg(test)]
impl HostCharge {
    /// What the readings add to the total `s_ms` ahead ([`HostSum::correction_at`]).
    pub(super) fn correction_at(&self, s_ms: u64) -> i64 {
        self.sum.correction_at(s_ms)
    }

    /// The total `s_ms` ahead ([`HostSum::total_at`]), `N` included.
    pub(super) fn total_at(&self, s_ms: u64) -> u64 {
        self.sum.total_at(s_ms)
    }

    /// `N`: what the host held outside its jobs at its last reading, charged at every offset.
    pub(super) fn nonjob(&self) -> u64 {
        self.nonjob
    }
}

/// What a running job's agent last reported it holds ([`Engine::jobs_memory_heard`]).
#[derive(Debug, Clone, PartialEq, Eq)]
struct HeldNow {
    /// The host whose beat reported it.
    host: HostId,
    /// When that beat was heard.
    at: FarmTime,
    /// What the job held, in bytes.
    bytes: u64,
}

/// What the memory charge keeps for the walk under way.
#[derive(Debug, Default)]
pub(super) struct RemainingBook {
    /// What each running job's agent last reported it holds, by job: replaced for a host at
    /// each of its beats, and kept for the live jobs alone.
    held_now: BTreeMap<JobId, HeldNow>,
    /// The memory sum of each host of the walk the room holds to a memory capacity and that is not
    /// refused for want of swap (`no_swap`): when the walk judges its memory, from its last
    /// reading however old, or with no host term before its first; else only with a fresh reading,
    /// from it.
    pub(super) charges: BTreeMap<HostId, HostCharge>,
    /// Each host of [`RemainingBook::charges`] held for a job that waits, with that job's memory
    /// curve in its sum from its expected start ([`Engine::hold_for`]): what a job behind it is
    /// judged by there.
    pub(super) held: BTreeMap<HostId, HostCharge>,
    /// The hosts whose memory the walk judges, as the scheduler names them: those whose sum it
    /// reads and those it refuses for want of swap.
    pub(super) judged: BTreeSet<WorkerId>,
    /// The hosts the walk would judge but whose agent last said no swap backs what their jobs
    /// hold beyond their prediction, with the swap facts it stated ([`swap_facts`]): every queued
    /// job is refused there as `memory-no-swap`.
    pub(super) no_swap: BTreeMap<HostId, String>,
    /// The hosts that stand refused for want of swap, with the swap facts of the walk that last
    /// refused each: kept across walks, unlike every other field here, so that a host's start
    /// and end of such refusals are each said once ([`super::memory_no_swap`]).
    pub(super) standing: BTreeMap<HostId, String>,
}

/// Whether a host's capabilities, as its agent last reported them, say a swap backs what
/// its jobs hold beyond their charge, the host's fallback for a wrong prediction: swap of more than 0 bytes ([`SWAP_BYTES`]) with zswap on
/// ([`ZSWAP`], [`FLAG_SET`]), or macOS's compressor and swap active ([`COMPRESSOR`],
/// [`FLAG_SET`]).
fn swap_backed(capabilities: &BTreeMap<String, String>) -> bool {
    let swap = capabilities.get(SWAP_BYTES);
    let swap = swap.and_then(|bytes| bytes.parse::<u64>().ok());
    let zswap = capabilities.get(ZSWAP).is_some_and(|on| on == FLAG_SET);
    let compressor = capabilities
        .get(COMPRESSOR)
        .is_some_and(|on| on == FLAG_SET);
    (swap.is_some_and(|bytes| bytes > 0) & zswap) | compressor
}

/// The swap facts a host's capabilities state, as a `memory-no-swap` refusal says them:
/// `swap-bytes=<bytes> zswap=<value> compressor=<value>`, `none` for each one its agent did not
/// state.
pub(super) fn swap_facts(capabilities: &BTreeMap<String, String>) -> String {
    let fact = |key: &str| capabilities.get(key).map_or("none", String::as_str);
    format!(
        "{SWAP_BYTES}={} {ZSWAP}={} {COMPRESSOR}={}",
        fact(SWAP_BYTES),
        fact(ZSWAP),
        fact(COMPRESSOR)
    )
}

impl Engine {
    /// Whether the walk judges `host`'s memory: the mode is on, the settings book it for memory,
    /// it books CPU by curve, and its agent reports a cap on its jobs' memory that the kernel
    /// holds them to ([`Engine::memory_capped`]), macOS's compressor
    /// ([`Engine::reports_compressor`]) or what the host holds outside its jobs
    /// ([`Engine::reports_nonjob`]).
    fn books_memory_by_curve(&self, host: &HostId) -> bool {
        let named = self.curve.memory_hosts.books(host) & self.curve.hosts.books(host);
        let reported =
            self.memory_capped(host) | self.reports_compressor(host) | self.reports_nonjob(host);
        (self.curves == Curves::On) & named & reported
    }

    /// Whether `host`'s agent last said a swap backs what its jobs hold beyond their charge
    /// ([`swap_backed`]) and its last reading carried what the host held outside its jobs with
    /// what its jobs held ([`Engine::nonjob_reading`]): such a host's sum charges the memory
    /// outside its jobs (`N`, [`Engine::nonjob_charged`]), so it needs no cap on its jobs to be
    /// judged by curve. A host whose last reading did not carry it (an agent of an earlier
    /// release), and one with no swap behind its jobs, is judged as before: by its cap or its
    /// compressor, else by the flat test.
    fn reports_nonjob(&self, host: &HostId) -> bool {
        let shape = self.hosts.get(host);
        let swapped = shape.is_some_and(|shape| swap_backed(shape.capabilities()));
        swapped & self.nonjob_reading(host).is_some()
    }

    /// `N`, what `host`'s sum charges at every offset for the memory outside its jobs: its last
    /// non-job reading ([`Engine::nonjob_reading`]), 0 when it has none. A host whose agent
    /// reports a cap on its jobs at or below its memory ([`Engine::memory_capped`]) is charged 0:
    /// the memory it offers is its jobs' slice, and what it holds outside its jobs is outside the
    /// slice and outside that memory, so charging it there would count it against a capacity it
    /// does not take.
    pub(super) fn nonjob_charged(&self, host: &HostId) -> u64 {
        let reading = self.nonjob_reading(host).unwrap_or(0);
        if self.memory_capped(host) { 0 } else { reading }
    }

    /// Whether `host`'s last hello reported a memory cap on its jobs together
    /// ([`MEMORY_CAP_BYTES`], a number of bytes) at or below the memory it offers: the share the
    /// engine books (`memory_schedulable_percent`) and the share that leaves for the system. That
    /// is the memory of the shape the engine was told of the host, which is the host's whole
    /// memory as its hello reported it, uncut: the engine cuts it to the percent itself, and the
    /// registry tells it that shape at a hello, at an adoption and for a host it knows by its
    /// row alone (`js_registry::Registry::told_shape_in`). A host that reports no cap, a value
    /// that is not a number of bytes, or a cap above its memory (which bounds nothing it could
    /// hold) is not capped: its jobs could take the memory outside the slice, so it keeps the
    /// flat memory test.
    fn memory_capped(&self, host: &HostId) -> bool {
        self.hosts.get(host).is_some_and(|shape| {
            let cap = shape.capabilities().get(MEMORY_CAP_BYTES);
            let cap = cap.and_then(|cap| cap.parse::<u64>().ok());
            cap.is_some_and(|cap| cap <= shape.resources().memory_bytes())
        })
    }

    /// Whether `host`'s last hello reported macOS's compressor and swap ([`COMPRESSOR`]), active
    /// or not: only a Mac's agent reports it.
    fn reports_compressor(&self, host: &HostId) -> bool {
        let shape = self.hosts.get(host);
        shape.is_some_and(|shape| shape.capabilities().contains_key(COMPRESSOR))
    }

    /// What `job`'s agent last reported it holds, in bytes, when the report came from `host`,
    /// where the walk holds the job, and is at most [`FRESH_MS`] old at `now`.
    pub(super) fn held_now(&self, job: &JobId, host: &HostId, now: FarmTime) -> Option<u64> {
        let held = self.remaining.held_now.get(job)?;
        let age = now.as_millis().saturating_sub(held.at.as_millis());
        (held.host == *host && age <= FRESH_MS).then_some(held.bytes)
    }

    /// What the running jobs of a heartbeat of `host` heard at `now` hold, as its agent
    /// reported them ([`js_registry::Placer::jobs_memory`]): `memory`, in bytes by job id. It
    /// replaces what earlier beats of the host reported, so a job the beat does not name is
    /// charged as if nothing was reported of it. A job id that does not parse is left out.
    /// Nothing under [`Curves::Off`], which charges no memory curve.
    pub(crate) fn jobs_memory_heard(
        &mut self,
        host: &HostId,
        memory: &BTreeMap<String, u64>,
        now: FarmTime,
    ) {
        if self.curves == Curves::Off {
            return;
        }
        let held = &mut self.remaining.held_now;
        held.retain(|_, held| held.host != *host);
        for (job, bytes) in memory {
            let Ok(job) = JobId::parse(job) else {
                continue;
            };
            let at = HeldNow {
                host: host.clone(),
                at: now,
                bytes: *bytes,
            };
            held.insert(job, at);
        }
    }

    /// Begins the memory sum's walk at `now` over `hosts`: the sum of each host the room holds to
    /// a memory capacity (when the walk judges its memory, from its last reading however old, or
    /// with no host term before its first; else only with a fresh reading), the hosts refused for
    /// want of swap, and, under `on`, the room
    /// leaving each host the walk judges to the walk's test.
    pub(super) fn begin_remaining_walk(&mut self, hosts: &[&HostId], now: FarmTime) {
        self.remaining.judged.clear();
        self.remaining.no_swap.clear();
        let live = &self.book.live;
        self.remaining
            .held_now
            .retain(|job, _| live.contains_key(job));
        let mut charges = BTreeMap::new();
        let mut judged = Vec::new();
        let mut held_to = Vec::new();
        for host in hosts {
            let limit = self.room.memory_capacity(host);
            let Some(limit) = limit else {
                continue;
            };
            held_to.push(*host);
            // A host judged by curve has a shape: it reported a memory cap, the compressor or, with
            // its shape known, its memory outside its jobs.
            let shape = self.hosts.get(*host);
            let unswapped = shape
                .map(Shape::capabilities)
                .filter(|caps| !swap_backed(caps));
            let by_curve = self.books_memory_by_curve(host);
            if let Some(capabilities) = unswapped.filter(|_| by_curve) {
                let facts = swap_facts(capabilities);
                self.remaining.no_swap.insert((*host).clone(), facts);
                judged.push(*host);
                continue;
            }
            // A host the walk judges is charged by its last reading, of any age: a late or
            // missing heartbeat must not read as room; and before its first reading by its jobs
            // and leases alone, with no host term. Any other host, which keeps the flat test, is
            // charged (for the shadow's counts) by a fresh reading alone.
            if by_curve {
                let charge = self.charge_of(host, (limit, self.last_reading(host)), now);
                charges.insert((*host).clone(), charge);
                judged.push(*host);
            } else if let Some(used) = self.fresh_reading(host, now) {
                let charge = self.charge_of(host, (limit, Some(used)), now);
                charges.insert((*host).clone(), charge);
            }
        }
        for host in judged {
            self.room.judge_memory(host);
            self.remaining.judged.insert(map::worker(host));
        }
        self.remaining.charges = charges;
        self.say_no_swap(&held_to);
    }

    /// The memory sum at `now` of each host the engine knows that the walk did not offer
    /// (`offered`) and whose memory a walk would judge by its sum were it offered: the settings
    /// book it for memory under `on` and its agent last said a swap backs it. Each is built as a
    /// judged host's is, from its last reading however old, or with no host term before its first
    /// ([`Engine::charge_of`]); for `/metrics`, which reads no limit of it. The room, which holds
    /// only the offered hosts, holds none of them to a capacity, so none is asked for one.
    pub(super) fn unoffered_charges(
        &mut self,
        offered: &BTreeSet<HostId>,
        now: FarmTime,
    ) -> Vec<(HostId, HostCharge)> {
        let unoffered = self
            .hosts
            .iter()
            .filter(|(host, _)| !offered.contains(*host));
        let judged = unoffered.filter(|(host, shape)| {
            self.books_memory_by_curve(host) & swap_backed(shape.capabilities())
        });
        let judged: Vec<HostId> = judged.map(|(host, _)| host.clone()).collect();
        let mut charges = Vec::with_capacity(judged.len());
        for host in judged {
            let used = self.last_reading(&host);
            let charge = self.charge_of(&host, (0, used), now);
            charges.push((host, charge));
        }
        charges
    }

    /// The hosts of `free` whose memory `walker` fits: each host whose memory the walk judges
    /// ([`Engine::judges_memory`]) where its memory curve from age 0 ([`Walker::memory`]) fits the
    /// host's sum at every point of it above 0, and every other host of `free` that the walk does
    /// not refuse for want of swap (the room tested its memory). A judged host it does not fit is
    /// refused as `memory-curve`, with the first point over; a host refused for want of swap
    /// ([`Engine::refuses_unswapped`]) as `memory-no-swap`.
    pub(super) fn within_memory<'a>(
        &mut self,
        walker: &Walker,
        free: Vec<&'a HostId>,
    ) -> Vec<&'a HostId> {
        let judged = |engine: &Self, host: &HostId| {
            engine.judges_memory(host) | engine.refuses_unswapped(host)
        };
        if !free.iter().any(|host| judged(self, host)) {
            return free;
        }
        let mut kept = Vec::with_capacity(free.len());
        for host in free {
            if let Some(facts) = self.remaining.no_swap.get(host) {
                let facts = facts.clone();
                self.book_no_swap(&walker.job, host, facts);
                continue;
            }
            let charge = self
                .memory_charge(host)
                .filter(|_| self.judges_memory(host));
            let over = charge.and_then(|charge| charge.first_over(&walker.memory));
            match over {
                Some(refusal) => {
                    let worker = map::worker(host);
                    self.book_refusal(&walker.job, worker, refusal);
                }
                None => kept.push(host),
            }
        }
        kept
    }

    /// The memory sum `host` is judged by in this walk: its charge with the job it is held for in
    /// it ([`Engine::hold_for`]), else its charge.
    pub(super) fn memory_charge(&self, host: &HostId) -> Option<&HostCharge> {
        let held = self.remaining.held.get(host);
        held.or_else(|| self.remaining.charges.get(host))
    }

    /// Whether the walk under way judges `host`'s memory by its sum: the settings book it for
    /// memory under `on`, its agent last said a swap backs it, and the room holds it to a memory
    /// capacity. A job the walk places on such a host fitted its sum
    /// ([`Engine::within_memory`]).
    pub(super) fn judges_memory(&self, host: &HostId) -> bool {
        let judged = self.remaining.judged.contains(&map::worker(host));
        judged & self.remaining.charges.contains_key(host)
    }

    /// Whether the walk under way refuses every queued job on `host` as `memory-no-swap`: the
    /// settings book it for memory under `on`, the room holds it to a memory capacity, and its
    /// agent last said no swap backs what its jobs hold beyond their charge.
    pub(super) fn refuses_unswapped(&self, host: &HostId) -> bool {
        self.remaining.no_swap.contains_key(host)
    }

    /// The last reading of `host`, when it is at most [`FRESH_MS`] old at `now`: the memory it
    /// showed held, its non-file memory and its swap in use together.
    pub(super) fn fresh_reading(&self, host: &HostId, now: FarmTime) -> Option<u64> {
        let (at, used) = self.memory_reading(host)?;
        let age = now.as_millis().saturating_sub(at.as_millis());
        (age <= FRESH_MS).then_some(used)
    }

    /// The last reading of `host`, however old: the memory it showed held, its non-file memory
    /// and its swap in use together. It stands until a newer one comes.
    fn last_reading(&self, host: &HostId) -> Option<u64> {
        self.memory_reading(host).map(|(_, used)| used)
    }

    /// Tells the scheduler what the walk judges itself of `operation`: the CPU of the curve hosts
    /// of `cpu` ([`Engine::judge_cpu`]), and the memory of the hosts of `offered` (the hosts of
    /// both of its tries) whose memory the walk judges: it did ([`Engine::within_memory`]).
    pub(super) fn judge_round(
        &mut self,
        operation: OperationId,
        cpu: BTreeMap<WorkerId, u64>,
        offered: [&BTreeSet<WorkerId>; 2],
    ) {
        self.judge_cpu(operation, cpu);
        let judged = offered.into_iter().flatten();
        let judged = judged.filter(|worker| self.remaining.judged.contains(*worker));
        let judged: BTreeSet<WorkerId> = judged.cloned().collect();
        if !judged.is_empty() {
            self.sched.set_memory_judged(operation, judged);
        }
    }
}

#[cfg(test)]
#[path = "memory_aging_tests.rs"]
mod aging_tests;

#[cfg(test)]
#[path = "memory_backfill_tests.rs"]
mod backfill_tests;

#[cfg(test)]
#[path = "memory_burst_tests.rs"]
mod burst_tests;

#[cfg(test)]
#[path = "memory_cancelled_tests.rs"]
mod cancelled_tests;

#[cfg(test)]
#[path = "memory_cap_tests.rs"]
mod cap_tests;

#[cfg(test)]
#[path = "memory_late_tests.rs"]
mod late_tests;

#[cfg(test)]
#[path = "memory_live_tests.rs"]
mod live_tests;

#[cfg(test)]
#[path = "memory_new_key_tests.rs"]
mod new_key_tests;

#[cfg(test)]
#[path = "memory_no_run_tests.rs"]
mod no_run_tests;

#[cfg(test)]
#[path = "memory_nonjob_tests.rs"]
mod nonjob_tests;

#[cfg(test)]
#[path = "memory_outgrown_tests.rs"]
mod outgrown_tests;

#[cfg(test)]
#[path = "memory_own_class_tests.rs"]
mod own_class_tests;

#[cfg(test)]
#[path = "memory_own_short_tests.rs"]
mod own_short_tests;

#[cfg(test)]
#[path = "memory_paths_tests.rs"]
mod paths_tests;

#[cfg(test)]
#[path = "memory_per_second_tests.rs"]
mod per_second_tests;

#[cfg(test)]
#[path = "memory_rest_of_life_tests.rs"]
mod rest_of_life_tests;

#[cfg(test)]
#[path = "memory_room_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "memory_own_dropped_tests.rs"]
mod own_dropped_tests;

#[cfg(test)]
#[path = "memory_room_pass_tests.rs"]
mod pass_tests;

#[cfg(test)]
#[path = "memory_short_kin_tests.rs"]
mod short_kin_tests;

#[cfg(test)]
#[path = "memory_slots_tests.rs"]
mod slots_tests;

#[cfg(test)]
#[path = "memory_stand_in_tests.rs"]
mod stand_in_tests;

#[cfg(test)]
#[path = "memory_swap_tests.rs"]
mod swap_tests;

#[cfg(test)]
#[path = "memory_switch_tests.rs"]
mod switch_tests;

#[cfg(test)]
#[path = "memory_target_kind_tests.rs"]
mod target_kind_tests;
