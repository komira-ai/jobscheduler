//! The unread bound (`docs/design/placement-profiles-live.md`, "A host takes a bounded amount of
//! unread work between readings"): a host charged by measurement takes a job only while the CPU
//! predicted for its jobs no reading covers yet ([`js_sched::LoadView::uncovered_cpu_millis`]:
//! placed or started since its readings last held them), with the job's, is within
//! [`UNREAD_CPU_PERMILLE`] of its cores, or when it holds no such job. A job placed in a walk
//! counts at once: the scheduler charges its lease when it is granted, so one walk cannot fill a
//! host that reads low.

use js_sched::{Refusal, RefusalKind};
use js_types::HostId;

use super::Engine;
use super::jobs_walker::Walker;
use crate::map;

/// The most CPU, in thousandths of a host's cores, that the jobs no reading covers yet may be
/// charged together on a host charged by measurement. A job placed or started since the newest
/// reading uses CPU no reading shows, and it is charged its prediction (its flat or
/// curve number), below what it uses once it ramps: without a bound one walk
/// placed every queued job a low reading left room for, and the host read far above its cores
/// once they ramped. A quarter is the share of a host the score gives one key.
pub(super) const UNREAD_CPU_PERMILLE: u64 = 250;

impl Engine {
    /// The hosts of `free` that take `walker` within the unread bound; each other one is
    /// refused it as `unread-cpu`.
    pub(super) fn within_unread<'a>(
        &mut self,
        walker: &Walker,
        free: Vec<&'a HostId>,
    ) -> Vec<&'a HostId> {
        let mut kept = Vec::with_capacity(free.len());
        for host in free {
            match self.unread_refusal(host, walker.charge.cpu_millis) {
                Some(refusal) => self.book_refusal(&walker.job, map::worker(host), refusal),
                None => kept.push(host),
            }
        }
        kept
    }

    /// Why the unread bound refuses a job charged `cpu_millis` on `host`: the host is charged by
    /// measurement (a host in fallback has no reading that would come to cover its jobs, and is
    /// charged every job's prediction in full), it holds a job no reading covers yet, and their
    /// predictions with the job's (held to the host's cores) are above the bound. A host with
    /// nothing unread takes any one job, however large, so a job above the bound still runs.
    pub(super) fn unread_refusal(&self, host: &HostId, cpu_millis: u64) -> Option<Refusal> {
        let worker = map::worker(host);
        let capacity = self.sched.capacity(&worker);
        let cores = capacity.map_or(0, |capacity| capacity.cpu_millis);
        let limit = u64::try_from(u128::from(cores) * u128::from(UNREAD_CPU_PERMILLE) / 1000)
            .unwrap_or(u64::MAX);
        let new = cpu_millis.min(cores);
        let view = self.sched.load_view(&worker);
        let read = view.filter(|view| !view.fallback);
        let unread = read.map_or(0, |view| view.uncovered_cpu_millis);
        let over = (unread > 0) & (unread.saturating_add(new) > limit);
        over.then_some(Refusal {
            kind: RefusalKind::UnreadCpu,
            counted: unread,
            new,
            limit,
            measured_cpu_millis: None,
            terms: None,
        })
    }
}
