//! The queued jobs placed by the engine, and the job allocations it books (design sections
//! 5.3, steps 5 and 6, 5.4, 6.2 and 6.7, and section 8, rows 11, 12, 17 and 25).
//!
//! With the job tables, the server runs a **pass** over the
//! queue on each tick (the server's `Agents::place_jobs`) and on its placement poller
//! (`Agents::place_jobs_if_changed`) when a submit or a heartbeat of a host that speaks the
//! per-job messages pokes it: a job end, a cancel, a confirmed container, a host that joins and
//! a heartbeat that changes a host's load all come to the server as one of those. The tick's
//! pass always runs; the poller's runs only when something it depends on changed since the last
//! pass ([`SchedPlacer::place_jobs_if_changed`], `jobs_seen`), and walks only the jobs queued
//! since when they are all that changed (`jobs_resume`). A pass
//! ([`SchedPlacer::place_jobs_with`]):
//!
//! 1. **Reads the tables as they stand**: every live (booked or releasing) allocation, every
//!    queued job in queue order and every mark; taken again only when the job store wrote since
//!    the last pass read them ([`js_jobs::JobStore::written`]), and then brought up to date from
//!    the store's feed with the rows that changed ([`js_jobs::JobStore::table_changes`]), or read
//!    in full where the feed cannot tell; otherwise the rows that pass read, which are the rows
//!    the store holds. The engine holds no list of its own that a
//!    job must stay on, so no timer can drop a queued job and none is ever presented again (row
//!    12).
//! 2. **Brings the engine's bookings to the allocation table** ([`Engine::sync_jobs`]): the
//!    allocation table is the one record of what a job books on a host: its resources and
//!    its host ports. A booking freed (by the host's confirmation or the provider's absence,
//!    the server's `job_alloc`) is let go, with its ports; a booking the engine does not hold
//!    (after a restart) is taken up before anything is placed, with the ports the table
//!    records for it, so it is never offered again and its job is never placed twice. Booked
//!    and releasing allocations both book, and both hold their ports until freed.
//! 3. **Queues the jobs that need the whole host** ([`Engine::whole_jobs`], design section
//!    5.4), after telling the scheduler the machine provider of each open host
//!    ([`OpenHost::rank`]), and writes what the engine decides for them, step by step in its
//!    order. Over the hosts of every provider, a quiet host is granted at once, one of the
//!    first provider in the Default platform's order when several are quiet; otherwise the
//!    host with the cheapest tail is marked (drain cost: known tail before unknown, smaller
//!    wait, fewer allocations), whichever provider it is of: provider order breaks only a tie
//!    of drain cost, before the host id. The writes are: a mark
//!    made or changed ([`js_jobs::JobStore::put_mark`]), a mark deleted
//!    ([`js_jobs::JobStore::delete_mark`]), and a job committed on the quiet host it was
//!    granted ([`js_jobs::JobStore::place_with`]: the job placed, the whole host booked, the
//!    mark deleted and the prepare deadline set in one transaction). Only after the store
//!    reports a commit does the engine hold the allocation ([`Engine::whole_job_placed`]); a
//!    commit that failed puts the grant back and the job stays queued
//!    ([`Engine::whole_job_failed`]). A host that holds such a job's mark takes no other job,
//!    except as backfill, which the walk below decides.
//! 4. **Walks the queue** ([`Engine::walk_jobs`]) in the order of [`js_sched::walk_in_order`],
//!    with its backfill (`jobs_backfill`), one placement round of the scheduler per job, over the
//!    hosts the registry would let take a job now ([`open_to_jobs`]) and whose cordon the job
//!    store does not hold ([`js_jobs::JobStore::cordons`], read with the tables and judged
//!    against each pass's time, so a cordon placed through another server keeps the host out
//!    too), each as an [`OpenHost`]:
//!    the network ceiling its hello advertises, whether it reported that it runs host jobs and
//!    the machine provider it is of, read again on every pass. Of the hosts that could take a job
//!    now (capable, with room under the CPU slack and the memory
//!    percent and in the host's [`OpenHost::capacity`] for the summed bookings: [`crate::room`]; on a host that
//!    books by CPU curve under `--placement-curves on`, with the host's sum over time and the
//!    job's curve within the host's cores instead of the CPU of both, and a job whose curve fits
//!    such a host offered first the one where the sum is lowest at its fullest, before any other
//!    host:
//!    `Engine::by_curve`; under `shadow` the
//!    round is judged by that rule too, for a log line alone: `Engine::judge_in_shadow`), the
//!    job goes to one of the first provider in the Default platform's order (pass 1 of design
//!    section 5.6),
//!    and the scheduler's score chooses among that provider's hosts alone; a busy, draining,
//!    tainted or too small host of an earlier provider never keeps it off a free one of a
//!    later provider. A host is capable of a job only if it can run it and its
//!    ceiling covers the job's network level and each host port the job declares
//!    ([`js_sched::ceiling::within_ceiling`]); a host that advertised nothing reads as level
//!    none and no port. A job with host isolation (it runs on the machine itself) is capable
//!    only on a host that reported it runs host jobs, and a host such a job is placed on is
//!    open to no job behind it in the same walk, since the host is tainted from the job's
//!    commit on. The rules a host is held to are asked in one order (`capable::RULES`); a job
//!    no open host may take waits, and the walk that first finds it so warns once, naming the
//!    rule that left it none and what it asks that the hosts lack. The engine's free capacity
//!    on a host is what its shape leaves after the job allocations on it. A host port is a resource of the
//!    allocation too: a host where an allocation the engine holds already has a port the job
//!    declares has no room for it, so one host never holds a port twice, and the job waits
//!    as for room. Each placement is held in the engine at once, with its ports, so a job
//!    placed while the pass commits does not take its room or its port. A job is placed on a
//!    host a whole-host job marks (backfill) only if its wall limit ends, with the backfill
//!    margin to spare, by the start the mark expects, so its own wall limit is the one it is
//!    given.
//! 5. **Commits each placement** with [`js_jobs::JobStore::place_claimed`]: in one transaction the
//!    job becomes placed on the host and its allocation is written as booked, with the host ports
//!    the job declares and the wall limit of step 4, refused when the host holds a live allocation
//!    the pass did not decide on (`room::Pictured`), so two servers never book one room. Only after
//!    the store reports the commit is the host's start handed on ([`JobStarts::placed`]), and for a
//!    host-isolation job the host's taint after it ([`JobStarts::tainted`]); the taint itself is a
//!    row of the same transaction (written by the job store). A failed commit lets the engine's
//!    hold go ([`Engine::job_failed`]): nothing is booked, the job stays queued and the next pass
//!    places it. A job that books the whole host and runs on the host itself, or names host
//!    ports, is not marked or committed by the whole-host pass: it stays queued.
//! 6. **Records why each job waits** (`docs/design/queue-status.md`): what pass 2 told of a job
//!    since the last pass ([`SchedPlacer::note_outcomes`]), then the pass's own outcome for it,
//!    decided by [`js_sched::queue_status::notes`] against the code the job showed. A placement's
//!    notes ride in its commit ([`Placement::queue`]); a job the walk placed nowhere waits for
//!    capacity, and a whole-host job that was not committed waits for a whole host, naming the host
//!    its mark holds. A job whose status the notes would not change is not written
//!    ([`js_jobs::QueueTrail::changed_by`]); the others are written with
//!    [`js_jobs::JobStore::note_queue`], and one that fails is logged and counted and written by a
//!    later pass: what pass 2 told of a job whose placement or status write did not land is given
//!    back, for the job's status write after it in the pass or for the next pass, before what pass
//!    2 told since. The pass is the one writer of a job's queue status: pass 2 writes none.
//!
//! The start rides on the host's next heartbeat reply, built from the job table
//! (the server's `per_job`): so the server's [`JobStarts`] hands no start on (it only collects
//! the taints told, see [`NoStarts`] for one that hands nothing on), and a placement
//! whose start was never delivered (the server stopped after the commit) is started from the
//! table after a restart all the same.
//!
//! A job that books the whole host is not walked: step 3 places it, and the allocation it books
//! holds the whole host in the scheduler, so no job with a port is placed beside it and a request
//! for the whole host waits for every holder. The engine places jobs alone.

use std::collections::{BTreeMap, BTreeSet};
use std::time::Duration;

use js_agent_wire::Phase;
use js_jobs::{
    AllocationRecord, Booked, Capacity, IdSource, Isolation, JobId, JobRecord, JobStore,
    JobStoreError, Needs, NetworkPolicy, Placement,
};
use js_registry::{HostState, HostView, WholeNodeConfig};
use js_sched::Event;
use js_sched::queue_status::Outcome;
use js_types::Timestamp;
use js_types::sched::{FarmTime, LeaseId as SchedLeaseId, LeaseKind, OperationId, WorkKey};
use js_types::{HostId, JobNetwork};
use tracing::warn;

use super::curve_room::shadow::ShadowRound;
use super::jobs_backfill::JobWalk;
use super::jobs_noted::Noted;
use super::jobs_request::booking;
pub use super::jobs_request::{job_capabilities, job_request};
use super::jobs_resume::{Resume, WalkEnd};
use super::jobs_retry::placeable;
use super::jobs_walker::{Walker, walker};
use super::whole_jobs::{WholeJobStep, WholeJobs};
use super::{Engine, Placed, recovered_as};
use crate::map;
use crate::place::SchedPlacer;
use crate::room::{self, Room};
use crate::sizes::{bounds_of, day_of};
use capable::{NoHost, PROVIDER_DOWN, rule_hosts};

/// The network level a job's policy asks for.
pub fn job_network(policy: NetworkPolicy) -> JobNetwork {
    match policy {
        NetworkPolicy::None => JobNetwork::None,
        NetworkPolicy::AllowList => JobNetwork::AllowList,
        NetworkPolicy::Open => JobNetwork::Open,
    }
}

/// The term of the leases the engine places for jobs: each is numbered by its operation, so
/// none is a lease of the registry's (term 1) or one taken up (term 0).
pub const JOB_TERM: u64 = 2;

/// A placement the walk decided: the job, its host, what it books there and what its commit
/// writes beside the booking ([`Engine::walk_jobs`]).
pub type Decided = (JobId, HostId, Booked, Placement);

/// A job allocation the engine holds.
#[derive(Debug, Clone)]
pub struct JobHold {
    /// Its host.
    host: HostId,
    /// The host ports it holds there, sorted, each once: the job's declared ports, booked with
    /// the allocation and let go with it.
    host_ports: Vec<u16>,
    /// The engine's lease and operation for it.
    placed: Placed,
}

pub use crate::room::OpenHost;
pub use pass_metrics::PassMetrics;

#[path = "jobs_capable.rs"]
pub(super) mod capable;
#[path = "jobs_pass_metrics.rs"]
mod pass_metrics;

/// The capacity the pass holds a placement on `host` to, when the host offers one.
pub(super) fn capacity_of<'a>(hosts: &'a JobHosts<'_>, host: &HostId) -> Option<&'a Capacity> {
    hosts
        .open
        .get(host)
        .and_then(|offer| offer.capacity.as_ref())
}

impl Engine {
    /// Tells the scheduler the machine provider of each host of `open`
    /// ([`OpenHost::rank`]), read again on every pass: the placements of the pass, and the
    /// marks and quiet hosts of the jobs that need the whole host, follow it
    /// ([`js_sched::Scheduler::set_provider_rank`]).
    pub(super) fn rank_hosts(&mut self, open: &BTreeMap<HostId, OpenHost>) {
        for (host, offer) in open {
            let worker = map::worker(host);
            self.sched.set_provider_rank(&worker, offer.rank.clone());
        }
    }

    /// Whether the engine holds a job allocation on `host`.
    pub fn holds_jobs_on(&self, host: &HostId) -> bool {
        self.jobs.values().any(|hold| hold.host == *host)
    }

    /// The engine's leases of the job allocations it holds on `host`.
    pub fn job_leases_on<'a>(
        &'a self,
        host: &'a HostId,
    ) -> impl Iterator<Item = SchedLeaseId> + 'a {
        let here = self.jobs.values().filter(move |hold| hold.host == *host);
        here.map(|hold| hold.placed.lease)
    }

    /// Whether the engine holds a job allocation on `host` that holds one of the host ports
    /// `ports`; never when `ports` is empty, so no hold is looked at then.
    pub(super) fn port_held_on(&self, host: &HostId, ports: &[u16]) -> bool {
        let mut here = self.jobs.values().filter(|hold| hold.host == *host);
        !ports.is_empty() && here.any(|hold| hold.host_ports.iter().any(|p| ports.contains(p)))
    }

    /// Takes up the allocation of `job` on `host`, booking `booked` and the host ports
    /// `host_ports`, and one VM slot as a VM lease when `vm` (the job runs in a VM), as a lease
    /// recovered after a restart is: held there (on a host that has not said hello yet, until
    /// its first heartbeat lists it or the engine's grace runs out), and never placed again by
    /// the engine alone.
    pub(super) fn take_job(
        &mut self,
        job: &JobId,
        host: &HostId,
        booked: Booked,
        host_ports: Vec<u16>,
        vm: bool,
    ) {
        let placed = Placed {
            lease: SchedLeaseId::new(0, self.taken),
            operation: self.sched.next_operation(),
        };
        self.taken = self.taken.saturating_add(1);
        let key = WorkKey::new("job", job.as_str());
        let (resources, whole) = booking(booked);
        let (kind, resources) = match vm {
            true => (LeaseKind::Vm, resources.with_vms(1)),
            false => (LeaseKind::Action, resources),
        };
        let recovered = recovered_as(placed, host, (key, kind), (resources, whole));
        let _ = self.sched.take_in(recovered);
        self.hold_job(job, host, host_ports, placed);
    }

    /// Records that the engine holds the allocation of `job` on `host` as `placed`, holding
    /// the host ports `host_ports`, and holds its operation to no host.
    pub(super) fn hold_job(
        &mut self,
        job: &JobId,
        host: &HostId,
        host_ports: Vec<u16>,
        placed: Placed,
    ) {
        self.sched.place_only_on(placed.operation, BTreeSet::new());
        let hold = JobHold {
            host: host.clone(),
            host_ports,
            placed,
        };
        self.jobs.insert(job.clone(), hold);
    }

    /// Brings the job allocations the engine holds to `live`, the live allocations of the
    /// job table (design section 6.2): one the table no longer holds live, or holds on
    /// another host, is let go; one the scheduler gave up (its host silent past the engine's
    /// grace) is taken up again, since silence frees nothing; one the engine does not hold
    /// (the table's after a restart) is taken up, as a VM lease with its VM slot when `is_vm`
    /// says its job runs in a VM (asked only of an allocation the engine does not hold).
    pub fn sync_jobs(&mut self, live: &[AllocationRecord], is_vm: impl Fn(&JobId) -> bool) {
        let live: BTreeMap<&JobId, &AllocationRecord> = live
            .iter()
            .map(|allocation| (&allocation.job, allocation))
            .collect();
        let stale: Vec<JobId> = self
            .jobs
            .iter()
            .filter(|(job, hold)| {
                let listed = live.get(job).is_some_and(|live| live.host == hold.host);
                !listed | !self.still_held(hold)
            })
            .map(|(job, _)| job.clone())
            .collect();
        for job in &stale {
            self.job_failed(job);
        }
        let missing: Vec<&AllocationRecord> = live
            .into_values()
            .filter(|allocation| !self.jobs.contains_key(&allocation.job))
            .collect();
        for allocation in missing {
            let ports = allocation.host_ports.clone();
            let vm = is_vm(&allocation.job);
            self.take_job(
                &allocation.job,
                &allocation.host,
                allocation.booked,
                ports,
                vm,
            );
        }
    }

    /// Whether the scheduler still books `hold` on its host.
    fn still_held(&self, hold: &JobHold) -> bool {
        let worker = map::worker(&hold.host);
        self.sched.leases_on(&worker).contains(&hold.placed.lease)
    }

    /// Tells the scheduler the CPU time the allocation of `job` used, `cpu_usage_usec`
    /// microseconds as its result reported it, for the plausibility check of its host's load
    /// readings ([`js_sched::Scheduler::lease_cpu_used`]). A job the engine does not hold
    /// changes nothing.
    pub(crate) fn job_cpu_used(&mut self, job: &JobId, cpu_usage_usec: u64) {
        if let Some(hold) = self.jobs.get(job) {
            self.sched.lease_cpu_used(hold.placed.lease, cpu_usage_usec);
        }
    }

    /// Lets go of the allocation of `job`: its placement was not committed, or the table no
    /// longer holds it live. Its booking is free again. A job the engine does not hold
    /// changes nothing.
    pub fn job_failed(&mut self, job: &JobId) {
        let placed = self.jobs.remove(job).map(|hold| hold.placed);
        placed.into_iter().for_each(|placed| self.release(placed));
    }

    /// One walk of `queued`, the queued jobs in queue order, over `open`, the hosts that may take a
    /// job now with the network ceiling each advertises, whether it runs host jobs and the
    /// machine provider it is of, at `now`:
    /// the placements it decides, each as the job, its host, what it books and what else the
    /// commit writes (the wall limit of a job placed on a host a whole-host job marks), in queue
    /// order. Each is held in the engine from here on, so it books its host for whatever is
    /// placed after it, until its commit answers.
    ///
    /// Each open host the engine knows by a shape it can describe is heard from now, with its
    /// capacity, as at a lease's start; the others are left out. The walk is
    /// [`js_sched::walk_in_order`]: each job is placed by one placement round held to the hosts the
    /// walk offers it (the same load placement, CPU slack and memory percent as a lease). The
    /// first job placed nowhere holds, of the hosts it could run on with room (its capabilities
    /// match and it fits the host's capacity, and the host's ceiling covers the job's network
    /// level and each of its host ports, and no bar of the job keeps it off the host:
    /// [`whole_jobs::barred_hosts`]), the one where its CPU curve fits first, at that start, or
    /// every one when it can tell no start (`jobs_backfill`); a job behind it is offered every
    /// other host, and a held host where it would fit the host's sums with the held job in them
    /// from its start (on a held host the walk does not judge by its sums, only if all it uses
    /// ends by the start held there), and a job the same size as one that waited waits without a
    /// round. A host that holds a port a job declares is capable of it but has no room for it
    /// until that allocation is freed: the job waits, and can tell no start there. A job with host
    /// isolation is capable only of a host that runs host jobs, and the host it is placed on is
    /// left out of the room of every job behind it in the walk. A job that books the
    /// whole host is not walked, nor is one whose constraints are no platform requirements
    /// (logged): neither holds a host.
    ///
    /// The scheduler holds its platform matches over the walk's rounds
    /// ([`js_sched::Scheduler::hold_matches`]): each open host is matched once per platform
    /// request in the walk, not once per job, with the placements the same.
    ///
    /// Returns the placements, and each walked job placed nowhere with whether some open host
    /// could run it (it waits for room) or none could, both in queue order.
    pub fn walk_jobs(
        &mut self,
        queued: &[JobRecord],
        open: &BTreeMap<HostId, OpenHost>,
        now: FarmTime,
    ) -> (Vec<Decided>, Vec<(JobId, bool)>) {
        self.walk_holding(queued, open, now, true)
    }

    /// [`Engine::walk_jobs`], with the scheduler's platform matches held over the walk's
    /// rounds if `hold` says so, else made again in each round.
    fn walk_holding(
        &mut self,
        queued: &[JobRecord],
        open: &BTreeMap<HostId, OpenHost>,
        now: FarmTime,
        hold: bool,
    ) -> (Vec<Decided>, Vec<(JobId, bool)>) {
        let (decided, waiting, _) = self.walk_from((queued, 0, None), open, now, hold);
        (decided, waiting)
    }

    /// [`Engine::walk_holding`] of the jobs of `queued` from `from` on, behind those before it,
    /// which a walk that ended at `seed` walked (`jobs_resume`): the walk goes on from where that
    /// one ended, the hosts it held held still; with no `seed`, `from` is 0 and every job is
    /// walked. Also answers where this walk ends.
    pub(super) fn walk_from(
        &mut self,
        (queued, from, seed): (&[JobRecord], usize, Option<WalkEnd>),
        open: &BTreeMap<HostId, OpenHost>,
        now: FarmTime,
        hold: bool,
    ) -> (Vec<Decided>, Vec<(JobId, bool)>, WalkEnd) {
        let nodes: BTreeMap<HostId, (super::Node, &OpenHost)> = open
            .iter()
            .filter_map(|(host, offer)| {
                let node = self.hosts.get(host).and_then(|shape| map::host(shape).ok());
                node.map(|node| (host.clone(), (node, offer)))
            })
            .collect();
        for (host, ((capacity, caps), _)) in &nodes {
            let heard = Event::Capacity {
                worker: map::worker(host),
                capacity: *capacity,
                caps: caps.clone(),
            };
            self.feed(now, heard);
        }
        self.rank_hosts(open);
        // From here to the walk's end no worker's capabilities are written: what the hosts
        // match is held over the rounds.
        if hold {
            self.sched.hold_matches();
        }
        self.sizes.set_bounds(bounds_of(self.capacities()));
        let day = day_of(now);
        timed!("walk.begin_curve"; self.begin_curve_walk(nodes.keys(), queued, now));
        self.note_oldest(queued, open, now);
        let mut walkers: Vec<Walker> = Vec::new();
        for job in queued.iter().skip(from) {
            let sized = timed!("walk.size.sized", self.sized_job(job, day, open));
            if let Some(walker) = walker(&sized, now) {
                walkers.push(timed!("walk.size.shaped", self.shaped(walker, job, now)));
            }
        }
        // Each host that could run a job but for a provider it names that is down there, and
        // each job that no open host may take.
        let (mut down_for, mut no_host) = (Vec::new(), Vec::new());
        let usable: Vec<BTreeSet<&HostId>> = walkers
            .iter()
            .map(|walker| {
                let capacity = |host: &HostId| self.sched.capacity(&map::worker(host));
                let ruled = rule_hosts(walker, &nodes, capacity);
                let down = ruled
                    .iter()
                    .filter(|ruled| ruled.rule == Some(PROVIDER_DOWN));
                down_for.extend(down.map(|ruled| {
                    let named = ruled.offer.providers_down.intersection(&walker.providers);
                    let named: BTreeSet<String> = named.cloned().collect();
                    (&walker.job, ruled.host, named)
                }));
                let served = ruled.iter().filter(|ruled| ruled.rule.is_none());
                let served: BTreeSet<&HostId> = served.map(|ruled| ruled.host).collect();
                if served.is_empty() {
                    no_host.push(NoHost::of(walker, &ruled));
                }
                served
            })
            .collect();
        for (job, host, named) in down_for {
            self.book_provider_down(job, host, named);
        }
        let capable = walkers
            .iter()
            .zip(&usable)
            .filter(|(_, hosts)| !hosts.is_empty());
        let capable = capable.map(|(walker, _)| &walker.job);
        self.warn_no_host(queued, capable, no_host, nodes.len());
        let hosts: BTreeSet<HostId> = nodes.keys().cloned().collect();
        let ends: Vec<Option<u64>> = walkers.iter().map(|w| self.job_end(w, now)).collect();
        let seed = seed.unwrap_or_else(|| WalkEnd::start(&hosts, now));
        let began = seed.began();
        let (mut walked, holders, (walkers, usable, ends)) = seed.behind((walkers, usable, ends));
        self.hold_again(&mut walked, &holders);
        let behind = walked.waited.len();
        let order: Vec<usize> = (behind..walkers.len()).collect();
        counted!("walk.jobs", order.len() as u64);
        let mut walk = JobWalk {
            engine: self,
            walkers: &walkers,
            usable: &usable,
            ends,
            tainted: BTreeSet::new(),
            holders,
            settled: false,
            now,
        };
        let placed = timed!("walk.on", js_sched::walk_on(&order, &mut walked, &mut walk));
        let ends = std::mem::take(&mut walk.ends);
        let holders = std::mem::take(&mut walk.holders);
        #[cfg(any(test, feature = "test-support"))]
        self.note_walk_end(&walked.held, &holders);
        self.sched.drop_matches();
        self.end_curve_walk();
        let end = WalkEnd::of(began, walked, (&walkers, &ends), holders);
        let walkers = walkers.into_iter().skip(behind);
        let decided = walkers.zip(placed).zip(usable.iter().skip(behind));
        let mut placements = Vec::new();
        let mut waiting = Vec::new();
        for ((walker, host), capable) in decided {
            match host {
                Some(host) => {
                    placements.push(self.decided(walker, host));
                }
                None => waiting.push((walker.job, !capable.is_empty())),
            }
        }
        (placements, waiting, end)
    }

    /// One placement round for `walker`, held to `room`, the hosts the walk leaves open to
    /// it, those of them in `capable` (the hosts it can run on, with a ceiling that covers it)
    /// where no allocation the engine holds has a host port it declares: the host it was
    /// placed on, held in the engine, or `None`, its operation forgotten.
    ///
    /// When no host is left to try, no round is run: one held to no host places nothing, and
    /// what else it does (it numbers an operation, ticks the scheduler at `now` and forgets the
    /// operation) is done without it. The operation's number is taken all the same, so every
    /// operation after it is numbered as if the round had run; and the scheduler is ticked
    /// only when it was not ticked at `now` since the last change the walk made (`settled`),
    /// since a second tick at the same time with nothing changed in between does nothing.
    pub(super) fn try_job(
        &mut self,
        walker: &Walker,
        (room, capable): (&BTreeSet<HostId>, &BTreeSet<&HostId>),
        now: FarmTime,
        settled: &mut bool,
    ) -> Option<HostId> {
        // The whole-node requests are placed first, numbered in their own term.
        begun!(since);
        self.whole_tick(now);
        let operation = self.sched.next_operation();
        self.sched
            .recover(JOB_TERM, operation, operation.0, Vec::new());
        let open = room.iter().filter(|host| capable.contains(host));
        let open: Vec<&HostId> = open
            .filter(|host| !self.port_held_on(host, &walker.host_ports))
            .collect();
        let (free, full): (Vec<_>, Vec<_>) = open
            .iter()
            .copied()
            .partition(|host| self.room_fits(host, walker.booked));
        // A host the bookings fill by memory or open files is refused here, before the
        // scheduler sees it: say so, as the scheduler's refusals are said.
        for host in full {
            if let Some(refusal) = self.room.full_refusal(host, walker.booked) {
                self.book_refusal(&walker.job, map::worker(host), refusal);
            }
        }
        ended!("try.open", since);
        counted!("try.open.hosts", free.len() as u64);
        let free = timed!("try.memory", self.within_memory(walker, free));
        counted!("try.curve.hosts", free.len() as u64);
        let curved = timed!("try.curve", self.by_curve(walker, free));
        let only: BTreeSet<_> = curved.hosts.into_iter().map(map::worker).collect();
        let rest: BTreeSet<_> = curved.rest.into_iter().map(map::worker).collect();
        if only.is_empty() {
            let round = ShadowRound::new(&open, &only, None, &[]);
            self.judge_in_shadow(walker, &round);
            let next = OperationId(operation.0.saturating_add(1));
            self.sched.recover(JOB_TERM, next, operation.0, Vec::new());
            if !*settled {
                self.feed(now, Event::Tick);
                *settled = true;
            }
            return None;
        }
        #[cfg(any(test, feature = "test-support"))]
        {
            self.job_rounds = self.job_rounds.saturating_add(1);
        }
        let request = (operation, walker.request.clone());
        self.judge_round(operation, curved.judged, [&only, &rest]);
        let granted = self.place_one(request, (walker.wall, walker.charge), only.clone(), now);
        let (granted, only) = self.or_on_the_rest((operation, granted), (only, rest), now);
        let refused = self.book_refusals(&walker.job);
        // A placement held below changes the scheduler; a round that placed nothing ticked it
        // at `now` and changed nothing after.
        *settled = granted.is_none();
        let placed = granted.and_then(|(lease, worker)| {
            let host = room.iter().find(|host| map::worker(host) == worker);
            host.map(|host| (lease, host.clone()))
        });
        let flat_host = placed.as_ref().map(|(_, host)| host);
        self.judge_in_shadow(walker, &ShadowRound::new(&open, &only, flat_host, &refused));
        match placed {
            Some((lease, host)) => {
                let placed = Placed { lease, operation };
                self.hold_job(&walker.job, &host, walker.host_ports.clone(), placed);
                self.room.add(&host, walker.booked);
                self.placed_by_curve(walker, &host, now);
                self.sizes.placed(&walker.job, walker.booked);
                Some(host)
            }
            None => {
                let _ = self.sched.forget_queued(operation);
                None
            }
        }
    }
}

/// Where the start of each committed placement goes: a host is told of a placement only
/// through this, and only after the store reported the commit.
pub trait JobStarts {
    /// The placement of `job` on `host` is committed.
    fn placed(&self, job: &JobId, host: &HostId);
    /// The placement of `job` on `host`, called after [`JobStarts::placed`], tainted the host:
    /// the job runs with host isolation, and its commit also wrote the taint. Not called for a
    /// contained job.
    fn tainted(&self, host: &HostId, job: &JobId);
}

/// A [`JobStarts`] that hands nothing on and keeps no taint: a host's start is built from the
/// job table on its next heartbeat (the server's `per_job`), and the server's own
/// [`JobStarts`] only collects the taints told.
pub struct NoStarts;

impl JobStarts for NoStarts {
    fn placed(&self, _: &JobId, _: &HostId) {}

    fn tainted(&self, _: &HostId, _: &JobId) {}
}

/// The hosts a pass places on, as the server reads them from the registry.
#[derive(Debug, Clone, Copy)]
pub struct JobHosts<'a> {
    /// The hosts that may take a job now, each with the network ceiling it advertises,
    /// whether it runs host jobs and the machine provider it is of.
    pub open: &'a BTreeMap<HostId, OpenHost>,
    /// The hosts that said hello to this server.
    pub hello: &'a BTreeSet<HostId>,
    /// The hosts a taint closes, none of them open ([`WholeJobs::tainted`]).
    pub tainted: &'a BTreeSet<HostId>,
    /// The pool's whole-node settings, if it has any.
    pub whole: Option<&'a WholeNodeConfig>,
}

impl SchedPlacer {
    /// One pass over the queued jobs of `jobs`, on `open`, the hosts that may take a job now,
    /// each with the network ceiling it advertises, whether it runs host jobs and the machine
    /// provider it is of:
    /// [`SchedPlacer::place_jobs_with`] for a pool with no whole-node settings and no host that
    /// said hello, so no job that needs the whole host is placed.
    ///
    /// # Errors
    /// As [`SchedPlacer::place_jobs_with`].
    pub fn place_jobs<S: js_state::Store, I: IdSource>(
        &self,
        jobs: &JobStore<S, I>,
        open: &BTreeMap<HostId, OpenHost>,
        (starts, metrics): (&dyn JobStarts, &dyn PassMetrics),
    ) -> Result<Vec<JobId>, JobStoreError> {
        let none = BTreeSet::new();
        let hosts = JobHosts {
            open,
            hello: &none,
            tainted: &none,
            whole: None,
        };
        self.place_jobs_with(jobs, &hosts, (starts, metrics))
    }

    /// One pass over the queued jobs of `jobs`, on `hosts`, handing each committed placement to
    /// `starts` (the steps of the module docs): the jobs it placed, in queue order, those that
    /// need the whole host first. A write that fails is logged and let go, and a placement whose
    /// commit fails leaves its job queued for the next pass. The count of queued jobs, each
    /// committed placement with how long its job waited, and each write that did not commit
    /// are told to `metrics`.
    ///
    /// A stored mark of a whole-host job waits for its host to say hello until the time the mark
    /// stores, on the store's clock (design section 6.7, step 3). A job that needs the
    /// whole host is committed with the pool's `prepare_timeout` as its allocation's prepare
    /// deadline.
    ///
    /// The tables are taken again only when the job store wrote since the last pass read them
    /// ([`js_jobs::JobStore::written`]), and then brought up to date from the store's feed with
    /// the rows that changed, or read in full where the feed cannot tell; otherwise the rows
    /// that pass read are the rows the store holds, and are used again. What the pass found is
    /// kept for the next [`SchedPlacer::place_jobs_if_changed`] (`jobs_seen`).
    ///
    /// # Errors
    /// The [`JobStoreError`] of a failed read of the tables: nothing is placed. A failed write
    /// is counted and the job stays queued for the next pass.
    pub fn place_jobs_with<S: js_state::Store, I: IdSource>(
        &self,
        jobs: &JobStore<S, I>,
        hosts: &JobHosts<'_>,
        sinks: (&dyn JobStarts, &dyn PassMetrics),
    ) -> Result<Vec<JobId>, JobStoreError> {
        let _pass = self.pass();
        timed!("pass", {
            let taken = timed!("pass.tables", self.taken(jobs, hosts, sinks.1))?;
            self.pass_seen(jobs, hosts, sinks, taken, None)
        })
    }

    /// The steps of a pass ([`SchedPlacer::place_jobs_with`]) on `tables`, the job tables it
    /// took, under the pass's lock; the jobs it placed. With `resume`, where the walk of the
    /// last pass ended, and when the jobs it walked are still the first of the queue, on the
    /// same hosts, and every job behind them books a shape, only those behind them are walked,
    /// from there, and the whole-host jobs are left as they are (`jobs_resume`). Also answers
    /// where this pass's walk ended, when it placed nothing. The pass tells `metrics` first how
    /// many queued jobs it examines: every job `tables` hold, or those it walks from `resume`.
    pub(super) fn place_queued<S: js_state::Store, I: IdSource>(
        &self,
        jobs: &JobStore<S, I>,
        hosts: &JobHosts<'_>,
        (starts, metrics): (&dyn JobStarts, &dyn PassMetrics),
        (tables, resume): (&super::jobs_seen::Tables, Option<Resume>),
    ) -> (Vec<JobId>, Option<Resume>) {
        // A host whose cordon the job store holds takes no new job, whichever server placed the
        // cordon (the registry knows another server's only from its tick). Each cordon lapses
        // by the clock, so it is judged at this pass.
        let at = self.clock.now();
        let cordoned = |host: &HostId| tables.cordons.get(host).is_some_and(|end| *end > at);
        let open = hosts.open.iter().filter(|(host, _)| !cordoned(host));
        let open: BTreeMap<HostId, OpenHost> = open.map(|(h, o)| (h.clone(), o.clone())).collect();
        let hosts = &JobHosts {
            open: &open,
            ..*hosts
        };
        let (live, queued, marks) = (&tables.live, &tables.queued, &tables.marks);
        let (store_now, oldest) = super::jobs_oldest::read(jobs, tables);
        // The classes of every job queued or live are in use, whether this pass walks it or not,
        // before the jobs freed teach their classes (`crate::sizes`).
        timed!("pass.learn"; {
            self.engine().sizes().retain_in_use(queued, live);
            self.learn_freed(jobs, live);
        });
        let now = self.now();
        let ready = placeable(queued, live, hosts.open, now);
        let from = resume.and_then(|resume| resume.matching((hosts.open, now), &ready));
        let (behind, seed) = from.map_or((0, None), |(behind, end)| (behind, Some(end)));
        let resumed: Option<BTreeSet<&JobId>> = seed
            .as_ref()
            .map(|_| ready.iter().skip(behind).map(|job| &job.id).collect());
        metrics.jobs_examined(resumed.as_ref().map_or(queued.len(), BTreeSet::len));
        let open: BTreeSet<HostId> = hosts.open.keys().cloned().collect();
        // The whole-host engine holds a job to the capabilities it records (`layered-rootfs` and
        // each `mount-provider.<name>` for its layers and mounts), but not to the hosts that run
        // host jobs or to a host's port ceiling, so a whole-host job with host isolation or host
        // ports (refused at submit) stays queued rather than drain a host it could not start on.
        let whole: Vec<JobRecord> = ready
            .iter()
            .filter(|job| {
                let needs_whole = matches!(job.spec.needs, Needs::WholeHost);
                let contained = job.spec.constraints.isolation != Isolation::Host;
                needs_whole & contained & job.spec.host_ports.is_empty()
            })
            .cloned()
            .collect();
        let input = WholeJobs {
            queued: &whole,
            marks,
            hello: hosts.hello,
            open: &open,
            tainted: hosts.tainted,
            settings: hosts.whole,
            store_now,
        };
        let steps = timed!("pass.sync", {
            let mut engine = self.engine();
            // The job of an allocation the engine does not hold is read from the store, once,
            // after a restart; a read that fails takes it up as an action, which books no VM
            // slot, and the host's agent still refuses a VM it has no slot for.
            engine.sync_jobs(live, |job| {
                let record = jobs.get_job(job).ok().flatten();
                record.is_some_and(|record| record.spec.vm.is_some())
            });
            engine.rank_hosts(hosts.open);
            engine.set_room(Room::of(hosts.open, live));
            match &resumed {
                Some(_) => Vec::new(),
                None => engine.whole_jobs(&input, now),
            }
        });
        timed!("pass.live_curves"; self.read_live_curves(jobs, live));
        let mut noted = Noted {
            codes: queued
                .iter()
                .map(|job| (job.id.clone(), job.queue.code()))
                .collect(),
            outcomes: self.take_outcomes(),
            taken: BTreeMap::new(),
        };
        let mut emptying: BTreeMap<JobId, HostId> = marks
            .iter()
            .map(|mark| (mark.job.clone(), mark.host.clone()))
            .collect();
        let mut placed = Vec::new();
        for step in steps {
            match &step {
                WholeJobStep::Mark(mark) => {
                    drop(emptying.insert(mark.job.clone(), mark.host.clone()))
                }
                WholeJobStep::Unmark(job) => drop(emptying.remove(job)),
                WholeJobStep::Commit { .. } | WholeJobStep::WaitForHello { .. } => {}
            }
            let sinks = (starts, metrics);
            match self.write_step(jobs, (&step, hosts), sinks, &mut noted) {
                Ok(job) => placed.extend(job),
                Err(error) => {
                    warn!(?step, %error, "a write for a whole-host job was not committed; the job stays queued");
                    metrics.store_write_failed();
                }
            }
        }
        let walk = (&ready[..], behind, seed);
        let (decided, waiting, end, curved) = timed!("pass.walk", {
            let mut engine = self.engine();
            engine.watch_oldest(oldest.as_ref().map(|oldest| oldest.job().clone()));
            let (decided, waiting, end) = engine.walk_from(walk, hosts.open, now, true);
            (decided, waiting, end, engine.take_oldest_room())
        });
        if let Some(oldest) = oldest {
            oldest.told((hosts.open, live.as_slice()), curved, metrics);
        }
        let next = decided
            .is_empty()
            .then(|| Resume::new(&ready, hosts.open, end));
        self.engine().take_refused().announce(metrics);
        begun!(since);
        let mut pictured = room::Pictured::of(live);
        for (job, host, booked, mut placement) in self.sized_from_of(&ready, decided, now) {
            placement.queue = noted.placed(&job, &host);
            placement.seen = Some(pictured.on(&host));
            let capacity = self.commit_capacity_of(hosts, &host);
            let booked = room::booked_on(hosts.open, &host, booked);
            match jobs.place_claimed(&job, &host, booked, &placement, capacity.as_ref()) {
                Ok((record, allocation)) => {
                    pictured.add(&allocation);
                    self.log_sized(&record, &host, now);
                    told(&record, &host, (starts, metrics));
                    placed.push(job);
                }
                Err(error) => {
                    self.engine().job_failed(&job);
                    noted.unwritten(&job);
                    warn!(%job, %host, %error, "a queued job's placement was not committed; it stays queued");
                    // A store with a newer writer commits nothing more: the pass ends here
                    // and answers the error, for the caller to trip the fence on.
                    metrics.store_write_failed();
                }
            }
        }
        ended!("pass.commit", since);
        let mut waits: BTreeMap<JobId, Outcome> = waiting
            .into_iter()
            .map(|(job, capable)| (job, Outcome::Waiting { capable }))
            .collect();
        for job in &whole {
            let host = emptying.get(&job.id).cloned();
            waits.insert(job.id.clone(), Outcome::WholeHost { emptying: host });
        }
        let committed: BTreeSet<&JobId> = placed.iter().collect();
        let walked = |job: &&JobRecord| resumed.as_ref().is_none_or(|ids| ids.contains(&job.id));
        let unplaced = queued.iter().filter(walked);
        let unplaced = unplaced.filter(|job| !committed.contains(&job.id));
        for job in unplaced {
            let notes = noted.waiting(&job.id, waits.remove(&job.id));
            if !job.queue.changed_by(&notes) {
                continue;
            }
            match jobs.note_queue(&job.id, &notes) {
                // `None`: the job was no longer queued, or the row read changed nothing.
                Ok(written) => written.iter().for_each(|_| metrics.queue_status_written()),
                Err(error) => {
                    warn!(job = %job.id, %error, "a queued job's queue status was not written; the next pass writes it");
                    noted.unwritten(&job.id);
                    self.restore_outcomes(
                        noted.outcomes.remove_entry(&job.id).into_iter().collect(),
                    );
                    metrics.store_write_failed();
                }
            }
        }
        (placed, next)
    }

    /// Writes `step`, one decision of the engine for a whole-host job: the job a commit placed,
    /// after the engine holds its allocation and `metrics` and `starts` are told. A commit that
    /// fails puts the job's grant back in the engine.
    fn write_step<S: js_state::Store, I: IdSource>(
        &self,
        jobs: &JobStore<S, I>,
        (step, hosts): (&WholeJobStep, &JobHosts<'_>),
        (starts, metrics): (&dyn JobStarts, &dyn PassMetrics),
        noted: &mut Noted,
    ) -> Result<Option<JobId>, JobStoreError> {
        let settings = hosts.whole;
        match step {
            WholeJobStep::Mark(mark) => jobs.put_mark(mark.clone()).map(|_| None),
            WholeJobStep::Unmark(job) => jobs.delete_mark(job).map(|_| None),
            WholeJobStep::WaitForHello { job, host, by } => {
                jobs.wait_for_hello(job, host, *by).map(|_| None)
            }
            WholeJobStep::Commit { job, host } => {
                let prepare_timeout =
                    settings.map(|whole| Duration::from_millis(whole.prepare_timeout_ms));
                let placement = Placement {
                    prepare_timeout,
                    queue: noted.placed(job, host),
                    ..Placement::default()
                };
                let capacity = capacity_of(hosts, host);
                let placed = jobs.place_claimed(job, host, Booked::WholeHost, &placement, capacity);
                let (record, allocation) = match placed {
                    Ok(placed) => placed,
                    Err(error) => {
                        self.engine().whole_job_failed(job);
                        noted.unwritten(job);
                        return Err(error);
                    }
                };
                let mut engine = self.engine();
                engine.whole_job_placed(job, host, allocation.host_ports);
                engine.room_add(host, Booked::WholeHost);
                drop(engine);
                told(&record, host, (starts, metrics));
                Ok(Some(job.clone()))
            }
        }
    }
}

/// Tells `metrics` and `starts` of the placement of the job `record` shows on `host`, which the
/// store committed: its start, and for a job that runs on the host itself the host's taint.
fn told(record: &JobRecord, host: &HostId, (starts, metrics): (&dyn JobStarts, &dyn PassMetrics)) {
    let at = record.placed_at.unwrap_or(record.submitted_at);
    metrics.job_placed_as(at.since(record.submitted_at), record.class);
    starts.placed(&record.id, host);
    if record.spec.constraints.isolation == Isolation::Host {
        starts.tainted(host, &record.id);
    }
}

/// Whether the host `view` may take a job at `now`: the registry hears it, it serves, it is
/// not tainted, not set aside (for a whole-node request, or to be scaled away), not still
/// clearing its last lease and not cordoned.
pub fn open_to_jobs(view: &HostView, now: Timestamp) -> bool {
    let checks = [
        view.state == HostState::Live,
        view.phase == Phase::Serving,
        view.taint.is_none(),
        view.mark.is_none(),
        !view.releasing,
        view.cordon_until <= Some(now),
    ];
    checks.into_iter().all(|ok| ok)
}

#[cfg(any(test, feature = "test-support"))]
impl SchedPlacer {
    /// What the engine's scheduler books on `host`: its leases and job allocations.
    pub fn booked_on(&self, host: &str) -> Option<js_types::sched::Resources> {
        let worker = js_types::sched::WorkerId::new(host);
        self.engine().sched.booked(&worker)
    }

    /// What pass 2 told of each job that the next pass has still to take
    /// ([`SchedPlacer::note_outcomes`]), left as it is.
    pub fn outcomes_noted(&self) -> BTreeMap<JobId, Vec<Outcome>> {
        let taken = self.take_outcomes();
        self.restore_outcomes(taken.clone());
        taken
    }

    /// How many placement rounds the walks over the queued jobs have run in the engine
    /// built last ([`Engine::walk_jobs`]): a job with no host left to try runs none.
    pub fn job_rounds(&self) -> u64 {
        self.engine().job_rounds
    }

    /// How many operations wait in the engine's scheduler: a job a pass did not place leaves
    /// none behind, so none holds or marks a host.
    pub fn waiting(&self) -> usize {
        self.engine().sched.queued_len()
    }
}

#[cfg(test)]
#[path = "jobs_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "jobs_matches_tests.rs"]
mod matches_tests;

#[cfg(test)]
#[path = "jobs_rank_tests.rs"]
mod rank_tests;

#[cfg(test)]
#[path = "jobs_bars_tests.rs"]
mod bars_tests;

#[cfg(test)]
#[path = "jobs_providers_tests.rs"]
mod providers_tests;
