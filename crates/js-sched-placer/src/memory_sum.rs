//! A host's memory as the host sum reads it (`js_sizing::HostSum`, in bytes): each job a term, the
//! scheduler's other leases one figure and the host's reading one signed term
//! ([`super::memory_room`] says how the sum judges a host).
//!
//! At each walk, each host the room holds to a memory capacity whose memory the walk judges (with
//! its last reading, or none yet), and each other such host with a fresh reading, has the sum of:
//! - each live job's term ([`Engine::live_memory`]): for a job that left its memory at 0, its
//!   class's curve read from its age, each point the recency-weighted mean of the kept runs still
//!   running there ([`JobSizes::ahead_of`]); the curve of its target class
//!   when its own has kept no memory run; its flat figure for the first 62 s when no kept run of
//!   either remains, with the class's last 32 peaks' mean as the figure and no margin; a job that
//!   named its memory, or whose record is not read, is its booking for its life. A job with a
//!   fresh report of its own from its host is corrected by it ([`js_sizing::JobTerm::reported`]):
//!   its term now is the report, and the correction fades over 62 s, so a report lowers the term
//!   as it raises it, and nothing is a maximum of the report and the curve;
//! - `L`, the host's leases that are not jobs, at the flat memory the scheduler charges them;
//! - the host term, signed: the reading less `L` and less what each job the reading saw is
//!   predicted to hold now (its report when it has a fresh one, else its curve now), faded the
//!   same way. A job seen by the reading is one that had started by the time the reading was
//!   taken: a job placed and not started, or started after it, is not subtracted, so the
//!   reading's memory is not counted as the job's and again in the host term. A reading that saw
//!   no job is the host's own memory and no job's: its host term is never above 0, so an idle
//!   host's own memory (where the reading is the whole host's, as a Mac's agent sends it) does not
//!   keep a job off it, as the CPU sum does not count an idle host's own use. A judged host not
//!   read since the engine took it up has no host term: its jobs and leases are its sum, as the
//!   CPU sum of a host with no reading is.
//!
//! A queued job is tested by its own curve from age 0 ([`Engine::queued_memory`]), the curve it is
//! added to its host's sum by once placed. A host fits it when, at every point of that curve above
//! 0, the largest total over the point plus the point is within the host's schedulable memory.

use js_jobs::{JobId, JobRecord};
use js_sizing::{HostSum, JobCurve, JobTerm};
use js_types::HostId;
use js_types::sched::FarmTime;

use super::Engine;
use super::curve_room::{LiveJob, leaves_memory};
use super::memory_room::{FOR_LIFE_MS, HostCharge};
use crate::map;
use crate::sizes::{Curves, FLAT_TERM_MS, JobSizes, Resource};

/// The host term, signed: what the reading `used` shows beyond what the jobs it saw are predicted
/// to hold (`in_reading`) and the scheduler's other leases `leases`, held to the 64 bits the sum
/// reads; never above 0 when the reading saw no job (`saw_jobs` false), whose memory is then the
/// host's own and no job's (the module's doc).
fn host_term(used: u64, in_reading: u64, leases: u64, saw_jobs: bool) -> i64 {
    let signed = i128::from(used) - i128::from(in_reading) - i128::from(leases);
    let signed = if saw_jobs { signed } else { signed.min(0) };
    signed.clamp(i128::from(i64::MIN), i128::from(i64::MAX)) as i64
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
            let term = match report {
                Some(report) => JobTerm::reported(curve, report),
                None => JobTerm::new(curve),
            };
            let in_reading = held.started_ms.zip(read_ms);
            if in_reading.is_some_and(|(started, read)| started <= read) {
                seen = seen.saturating_add(term.at(0));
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
        let sum = HostSum::new(terms, leases, host_term);
        HostCharge::new(sum, ids, limit)
    }

    /// What a live job `age_ms` old at `now` is predicted to hold from now, in bytes, before its
    /// own report corrects it (the module's doc): its class's curve read from its age, its
    /// flat figure for [`FLAT_TERM_MS`] when its class has none or it has outlived every kept run
    /// ([`JobSizes::ahead_of`]), its booking for its life when it named its memory or its record is
    /// not read, and its booking for [`FLAT_TERM_MS`] while no host's bounds are known.
    fn live_memory(&mut self, held: &LiveJob, age_ms: u64, now: FarmTime) -> JobCurve {
        let Some(keys) = &held.mean_keys else {
            return JobCurve::held(held.memory_bytes, FOR_LIFE_MS);
        };
        let curves = &mut self.book.curves;
        let ahead = self
            .sizes
            .ahead_of(keys, Resource::Memory, (age_ms, now), curves);
        ahead.map_or_else(
            || JobCurve::held(held.memory_bytes, FLAT_TERM_MS),
            |ahead| ahead.term(),
        )
    }

    /// What the queued `job` of the walk under way, booking `booked` flat, is predicted to hold
    /// from its start, in bytes, and is tested by before it is placed and added to its host's sum by
    /// once placed: its class's curve at age 0 when it left its memory at 0 ([`Engine::live_memory`]
    /// reads a live job by the same curve at its age), its flat figure for [`FLAT_TERM_MS`] when its
    /// class has none, `booked` for its life when it named its memory; nothing under
    /// [`Curves::Off`], which judges no memory by curve.
    pub(super) fn queued_memory(
        &mut self,
        job: &JobRecord,
        booked: u64,
        now: FarmTime,
    ) -> JobCurve {
        if self.curves == Curves::Off {
            return JobCurve::default();
        }
        if !leaves_memory(job) {
            return JobCurve::held(booked, FOR_LIFE_MS);
        }
        let keys = JobSizes::mean_keys_of(job);
        let curves = &mut self.book.curves;
        let ahead = self
            .sizes
            .ahead_of(&keys, Resource::Memory, (0, now), curves);
        ahead.map_or_else(
            || JobCurve::held(booked, FLAT_TERM_MS),
            |ahead| ahead.term(),
        )
    }
}

#[cfg(test)]
#[path = "memory_sum_tests.rs"]
mod tests;
