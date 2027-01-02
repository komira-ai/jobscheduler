//! A host's memory as the host sum reads it (`js_sizing::HostSum`, in bytes): each job a term, the
//! scheduler's other leases one figure and the host's reading one signed term
//! ([`super::memory_room`] says how the sum judges a host).
//!
//! At each walk, each host the room holds to a memory capacity whose memory the walk judges (with
//! its last reading, or none yet), and each other such host with a fresh reading, has the sum of:
//! - each live job's term ([`Engine::live_memory`]): for a job that left its memory at 0, its
//!   class's curve read from its age, each point the recency-weighted mean of the kept runs still
//!   running there ([`JobSizes::ahead_of`]), ending where its class's runs end, with no other
//!   class's curve following it; else, when the job has outlived every run its class kept, its
//!   flat figure for as long as it runs; else, when its class kept no run and none of its runs
//!   measured a memory figure (a new action), its target class's curve, else its kind's (under
//!   `--placement-kind-curves on`), each read from its age the same way, and whichever of them it
//!   is read by followed past its end by the next of them that lasts longer (the target class's by
//!   its kind's); a job none of whose classes has a curve with a point at its age has its flat
//!   figure for as long as it runs, with the class's last 32 peaks' mean as the figure and no
//!   margin. A class of that chain that has kept no run but whose runs measured a memory figure
//!   (the profiles' bound dropped it, or no run of it recorded a whole series) ends the chain: no
//!   class after it is read, and a job with no curve before it has, for as long as it runs, the
//!   most that class's last 32 runs measured, with no margin. A job whose memory demand is not
//!   known so keeps a term until it ends: its term never drops to nothing while it runs. A job that
//!   named its memory, or whose record is not read, is its booking for its life. A job with a
//!   fresh report of its own from its host is charged at least the report
//!   ([`js_sizing::JobTerm::reported`]): at every offset up to the end of its curve (its predicted
//!   end), the larger of its curve there and the report, and nothing past it; a job charged a flat
//!   figure for its life is the larger of the figure and the report for its life. A report only
//!   raises the term: one below the curve leaves the curve, and the report is never added to the
//!   curve, so a curve that rises above it later is charged its own figure there. A job's next
//!   fresh report replaces it, so a job that lets its memory go is charged its curve again. A job
//!   that left its memory at 0 is never charged below its own class's lower bound, the most a
//!   recent run of the class held before it was cancelled or lost: a term whose largest figure is
//!   below it is that bound, flat, for its life (`JobSizes::at_least_bound`);
//! - `L`, the host's leases that are not jobs, at the flat memory the scheduler charges them;
//! - `N`, what the host held outside its jobs at its last reading
//!   ([`js_types::sched::usage::NodeLoad::nonjob_memory_bytes`]: the storage service, the agent,
//!   the system's services and the kernel), held at every offset and never faded: a reading, not
//!   a margin, which stands until a newer one comes ([`Engine::nonjob_charged`]). A host whose
//!   last reading did not carry it with what its jobs held, and a host whose agent caps its jobs
//!   at or below its memory (whose memory is then its jobs' slice, which `N` is outside of), is
//!   charged no `N`;
//! - the host term, signed: the reading less `L` and less what each job the reading saw holds
//!   now (its report when it has a fresh one, else its curve now), faded over 62 s
//!   ([`js_sizing::FADE_PERMILLE`]). It nets a job's report, not the job's term: a job whose report
//!   raises its term is not counted again in the host term, and one whose report is below its
//!   curve is charged its curve while the host term holds what the reading shows beyond the
//!   report. A job seen by the reading is one that had started by the time the reading was taken:
//!   a job placed and not started, or started after it, is not subtracted, so the reading's
//!   memory is not counted as the job's and again in the host term. A reading that saw
//!   no job is the host's own memory and no job's: its host term is never above 0, so an idle
//!   host's own memory (where the reading is the whole host's, as a Mac's agent sends it) does not
//!   keep a job off it, as the CPU sum does not count an idle host's own use. A judged host not
//!   read since the engine took it up has no host term: its jobs and leases are its sum, as the
//!   CPU sum of a host with no reading is. The host term reads what the actions group held,
//!   which holds nothing outside the jobs, so it never holds `N`: the two are counted once each.
//!
//! A queued job is tested by its own curve from age 0 ([`Engine::queued_memory_by`]), the curve it
//! is added to its host's sum by once placed. A host fits it when, at every point of that curve
//! above 0, the largest total over the point plus the point is within the host's schedulable
//! memory: for every `s`, the jobs' terms at `s`, the new job's curve at `s`, `L`, the host term at
//! `s` and `N` together are at most the capacity.
//!
//! [`JobSizes::ahead_of`]: crate::sizes::JobSizes::ahead_of

use js_jobs::{JobId, JobRecord};
use js_sizing::{HostSum, JobCurve, JobTerm};
use js_types::HostId;
use js_types::sched::FarmTime;

use super::Engine;
use super::curve_room::{LiveJob, leaves_memory};
use super::memory_room::{FOR_LIFE_MS, HostCharge};
use crate::map;
use crate::sizes::{Ahead, Curves, MeanKeys, Resource};

/// The host term, signed: what the reading `used` shows beyond what the jobs it saw are predicted
/// to hold (`in_reading`) and the scheduler's other leases `leases`, held to the 64 bits the sum
/// reads; never above 0 when the reading saw no job (`saw_jobs` false), whose memory is then the
/// host's own and no job's (the module's doc).
fn host_term(used: u64, in_reading: u64, leases: u64, saw_jobs: bool) -> i64 {
    let signed = i128::from(used) - i128::from(in_reading) - i128::from(leases);
    let signed = if saw_jobs { signed } else { signed.min(0) };
    signed.clamp(i128::from(i64::MIN), i128::from(i64::MAX)) as i64
}

/// A job's memory term from what its classes say of it (`ahead`; `None` while no host's bounds are
/// known): its curve when one of them has a point at its age, else its flat figure, or `booked`
/// while no bounds are known, held for as long as there is ([`FOR_LIFE_MS`]). A job whose memory
/// is not known is so charged until it ends; the CPU's flat term, which a reading of the host
/// covers after 62 s, is another ([`Ahead::term`]).
fn memory_term(ahead: Option<Ahead>, booked: u64) -> JobCurve {
    let flat = ahead.as_ref().map_or(booked, |ahead| ahead.flat);
    let curve = ahead.and_then(|ahead| ahead.curve);
    curve.unwrap_or_else(|| JobCurve::held(flat, FOR_LIFE_MS))
}

impl Engine {
    /// The sum of `host`, which can book `limit` and whose reading showed `used` (`None`: no
    /// reading yet, so no host term), as the walk at `now` finds it (the module's doc).
    pub(super) fn charge_of(
        &mut self,
        host: &HostId,
        (limit, used): (u64, Option<u64>),
        now: FarmTime,
    ) -> HostCharge {
        let here = self.book.live.iter().filter(|(_, held)| held.host == *host);
        let jobs: Vec<(JobId, LiveJob, Option<u64>)> = here
            .map(|(job, held)| (job.clone(), held.clone(), self.held_now(job, host, now)))
            .collect();
        let read_ms = self.memory_reading(host).map(|(at, _)| at.as_millis());
        let mut ids = Vec::with_capacity(jobs.len());
        let mut terms = Vec::with_capacity(jobs.len());
        let (mut flat, mut seen, mut saw_jobs) = (0u64, 0u64, false);
        for (job, held, report) in jobs {
            let age = held
                .started_ms
                .map_or(0, |at| now.as_millis().saturating_sub(at));
            let curve = self.live_memory(&held, age, now);
            // What the job holds now, which the reading holds too: its report, else its curve now.
            let holds = report.unwrap_or_else(|| curve.value_at(0));
            let term = match report {
                Some(report) => JobTerm::reported(curve, report),
                None => JobTerm::new(curve),
            };
            let in_reading = held.started_ms.zip(read_ms);
            if in_reading.is_some_and(|(started, read)| started <= read) {
                seen = seen.saturating_add(holds);
                saw_jobs = true;
            }
            flat = flat.saturating_add(held.memory_bytes);
            ids.push(job);
            terms.push(term);
        }
        let leases = self.sched.load_view(&map::worker(host)).map_or(0, |view| {
            let all = view
                .predicted_memory_bytes
                .saturating_add(view.vm_memory_bytes);
            all.saturating_sub(flat)
        });
        let host_term = used.map_or(0, |used| host_term(used, seen, leases, saw_jobs));
        // `N` joins `L` in the sum's flat part, held at every offset and never faded; the host
        // term is taken off `L` alone, as the reading holds nothing outside the jobs.
        let nonjob = self.nonjob_charged(host);
        let sum = HostSum::new(terms, leases.saturating_add(nonjob), host_term);
        HostCharge::new(sum, ids, limit, nonjob)
    }

    /// What a live job `age_ms` old at `now` is predicted to hold from now, in bytes, before its
    /// own report raises it (the module's doc): the curve of its class (alone), else of its
    /// target class or kind (when its class kept no run and measured none), read from its age, but
    /// none past a class of them that kept no run and measured a memory figure, its flat figure for
    /// its life when none has a point at its age or its class kept runs it has outlived
    /// ([`JobSizes::ahead_of`]), its booking for its life when it named its memory or its record
    /// is not read, and its booking for its life while no host's bounds are known
    /// ([`memory_term`]).
    ///
    /// [`JobSizes::ahead_of`]: crate::sizes::JobSizes::ahead_of
    fn live_memory(&mut self, held: &LiveJob, age_ms: u64, now: FarmTime) -> JobCurve {
        let Some(keys) = &held.mean_keys else {
            return JobCurve::held(held.memory_bytes, FOR_LIFE_MS);
        };
        let curves = &mut self.book.curves;
        let ahead = self
            .sizes
            .ahead_of(keys, Resource::Memory, (age_ms, now), curves);
        memory_term(ahead, held.memory_bytes)
    }

    /// What the queued `job` of the walk under way, booking `booked` flat, is predicted to hold
    /// from its start, in bytes, and is tested by before it is placed and added to its host's sum by
    /// once placed: its class's, target class's or kind's curve at age 0 when it left its memory at
    /// 0 ([`Engine::live_memory`] reads a live job by the same curve at its age), its flat figure
    /// for its life when none of them has one ([`memory_term`]), `booked` for its life when it
    /// named its memory; nothing under [`Curves::Off`], which judges no memory by curve. `keys`
    /// are the job's keys ([`JobSizes::mean_keys_of`]), which the walk read once.
    ///
    /// [`JobSizes::mean_keys_of`]: crate::sizes::JobSizes::mean_keys_of
    pub(super) fn queued_memory_by(
        &mut self,
        job: &JobRecord,
        keys: &MeanKeys,
        booked: u64,
        now: FarmTime,
    ) -> JobCurve {
        if self.curves == Curves::Off {
            return JobCurve::default();
        }
        if !leaves_memory(job) {
            return JobCurve::held(booked, FOR_LIFE_MS);
        }
        let curves = &mut self.book.curves;
        let ahead = self
            .sizes
            .ahead_of(keys, Resource::Memory, (0, now), curves);
        memory_term(ahead, booked)
    }

    /// [`Engine::queued_memory_by`] of `job` under the keys it is read by now.
    #[cfg(test)]
    pub(super) fn queued_memory(
        &mut self,
        job: &JobRecord,
        booked: u64,
        now: FarmTime,
    ) -> JobCurve {
        let keys = crate::sizes::JobSizes::mean_keys_of(job);
        self.queued_memory_by(job, &keys, booked, now)
    }
}

#[cfg(test)]
#[path = "memory_sum_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "memory_own_reading_tests.rs"]
mod own_reading_tests;
