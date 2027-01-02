//! The backfill of a walk of the queued jobs ([`js_sched::walk_in_order`], with [`JobWalk`] as its
//! [`QueueBackfill`]): the hosts the first job that waits holds, the start it expects there, and
//! when a job behind it ends.
//!
//! **What a job that waits holds** ([`Engine::reservation`]). Of the hosts it could run on that no
//! job ahead of it holds, the one where it fits first: where its CPU curve fits
//! ([`Engine::cpu_start`], the host's sum of the running jobs' curves at their own ages, ahead of
//! now) and, on a host whose memory the walk judges by curve, its memory curve too
//! ([`Engine::memory_start`], the host's memory sum of the running jobs at their own ages), both
//! at once ([`Engine::start_on`]): the first start at which the fit test would accept the job on
//! both sums, which is not the later of the two earliest starts, as one sum may fit again only
//! after the other has stopped fitting; of the hosts with that start, the one it would fill least
//! by both curves ([`Engine::fill_of`]), the first in the walk's order on a tie. It holds that
//! host alone, at that start, in milliseconds from now, unless a host it could use is held already
//! for a job ahead of it, when it holds nothing and waits its turn. A start can be told only on a host that books by
//! curve under `--placement-curves on` and has room for the job now on every other axis (its disk
//! and GPUs, its memory on a host whose memory the room judges, and no host port it declares held
//! there), and whose memory sum, if the walk judges it, frees room for the job at some start. A
//! start is searched to the end of the host's sums, with no cap of 128 s: the first moment from
//! which the job's curve fits what the host's jobs are predicted to use then; a job whose curve
//! fits from no start, even once every job has ended, has none. A job with no such host but some
//! curve host it could run on holds the one of those it would fill least alone, at start 0: its
//! curves join that host's sums from now, and a job behind it takes the host when it fits them,
//! as behind any held job (below); where the host has no sum of its memory to put the job in and
//! the room judges its memory by the flat bookings, only a job that ends by start 0 would take it,
//! which none does, so that host drains for it. A job with no curve host it could run on holds
//! every host it could run on at start 0, behind another job or not: the walk's order before
//! backfill, which `--placement-curves off` and `shadow` keep.
//!
//! **A job behind it on a held host** ([`Engine::hold_for`], [`JobWalk::takes_held`]). The job a
//! host is held for joins the host's sums from its start: its CPU curve, held to the host's cores,
//! the host's CPU sum, and its memory curve the host's memory sum where the walk judges it, each
//! from the start it holds, so the sums are what the host is expected to hold with it started
//! then. A job behind it is offered the host and placed there when it fits those sums, as any
//! placement fits a host: its curves, from now, beside every running job's and the held job's. So
//! a job that ends before the start takes the host, and so does one that runs past it but leaves
//! room for the held job at every moment both run, whether the walk can tell its end or not (its
//! class has kept no run, or it named its CPU or memory); one whose curve meets the held job's over
//! the host's cores or memory is refused, as `cpu-curve` or `memory-curve`. The terms stay in the
//! sums the walk judges by to its end, the placements made beside them added to both; `/metrics`
//! and the stored predictions read the sums without them. A held host whose memory the room judges
//! by the flat bookings (no sum of its memory to put the held job in), and every host held with no
//! CPU sum (the start-0 holds of a walk that cannot tell starts), take only a job that ends by the
//! start held there.
//!
//! A job that waits for memory so holds the host whose memory frees for it first, at that start,
//! and the jobs behind it that leave it room by then still run there. Held at start 0 on the first curve host
//! in the walk's order, as it was, each job of much memory that waited drained that same host: its
//! cores idled while it took the jobs of most memory one after another.
//!
//! **When a job ends** ([`Engine::job_end`]), for a held host not judged by its sums. A job ends,
//! in milliseconds from its start, where the last point of its CPU curve above 0 ends (its class's
//! curve at age 0, as a placement adds it to its host's sum) and where the last point of its
//! memory curve above 0 ends (its class's memory curve at age 0, as a placement adds it to its
//! host's memory sum), whichever is later: every kept run of its class had ended by then. A job
//! whose CPU or memory it named, or whose class has kept no run for its CPU curve, or none of whose
//! class, target class and kind (under `--placement-kind-curves on`) has kept a run for its memory
//! curve before a class of them whose runs measured a memory figure and that kept none, has no end
//! the walk can tell, and is placed on such a held host never. Its memory curve is its own class's
//! when that has kept a run, else the first of its target class's and its kind's with a point at
//! age 0, none past a class that kept no run and measured a memory figure (`JobSizes::ahead_of`).
//!
//! **Behind a held job, past its class's runs.** On a host whose memory the walk judges by its sum,
//! a job behind a held job is judged by its memory curve from now, which for a job whose own class
//! has kept a run ends where its class's runs end (and [`Engine::job_end`] reads the same end on a
//! held host not judged by its sums). A job that runs on past every run of its class is charged
//! its class's flat figure from then on, so the held job, whose start counted it gone, can be
//! refused at that start and wait until both fit or the job behind ends (`memory_backfill_tests`).
//! This is accepted, measured on the farm's recorded runs (`docs/design/placement-replay.md`,
//! section 3): of the held jobs with jobs placed behind them, 6 of 93 in the evening and 42 of 689
//! at night were so delayed, 20 s in all in the evening and 112 s at night, none by more than 9 s.
//!
//! **Same size.** Two jobs are the same size when they ask the same of a host and the walk would
//! offer and judge them alike: the same request but for its key (each job's own id), the same
//! booking, network, host ports, isolation, bars, wall limit, CPU curve and memory curve, and the
//! same end ([`same_size`]).

use std::collections::{BTreeMap, BTreeSet};

use js_sched::{QueueBackfill, Request};
use js_types::HostId;
use js_types::sched::FarmTime;

use js_sched::Walked;

use super::Engine;
use super::curve_room::Fill;
use super::jobs_walker::Walker;
use crate::sizes::{Curves, Resource};

/// The job each host of a walk is held for, by host.
pub(super) type Holders = BTreeMap<HostId, Walker>;

/// One walk of a pass's queued jobs, each named by its index in `walkers`.
pub(super) struct JobWalk<'a> {
    pub(super) engine: &'a mut Engine,
    pub(super) walkers: &'a [Walker],
    /// The hosts each job could run on with room.
    pub(super) usable: &'a [BTreeSet<&'a HostId>],
    /// When each job ends ([`Engine::job_end`]).
    pub(super) ends: Vec<Option<u64>>,
    /// The hosts a host-isolation job was placed on in this walk: tainted from its commit on, so
    /// open to no job behind it.
    pub(super) tainted: BTreeSet<HostId>,
    /// The job each held host is held for ([`QueueBackfill::reserve`]), kept with where the walk
    /// ends so that a walk resumed from there holds the host for it again ([`Engine::hold_again`]).
    pub(super) holders: Holders,
    /// Whether the scheduler was ticked at `now` after the last change the walk made to it (the
    /// capacity fed before the walk, a placement held): a round with no host to try changes
    /// nothing a tick would not, so it is left out ([`Engine::try_job`]).
    pub(super) settled: bool,
    pub(super) now: FarmTime,
}

impl QueueBackfill<usize, HostId> for JobWalk<'_> {
    /// Milliseconds from now.
    type Start = u64;

    fn can_use(&self, at: &usize, host: &HostId) -> bool {
        self.usable[*at].contains(host)
    }

    fn same_size(&self, at: &usize, other: &usize) -> bool {
        // The ends are compared first: they tell most jobs apart, and the rest compares whole
        // curves, for each job that waits against each that waited before it.
        if self.ends[*at] != self.ends[*other] {
            return false;
        }
        same_size((&self.walkers[*at], &self.walkers[*other]))
    }

    /// On a host the walk judges with its held job in its sums ([`Engine::judges_held`]), every
    /// job: the placement's own fit decides. On any other, a job all it uses ends by `start`.
    fn takes_held(&self, at: &usize, host: &HostId, start: &u64) -> bool {
        let ends_by = self.ends[*at].is_some_and(|end| end <= *start);
        self.engine.judges_held(host) | ends_by
    }

    fn place(&mut self, at: &usize, offered: &BTreeSet<HostId>) -> Option<HostId> {
        let walker = &self.walkers[*at];
        let room: BTreeSet<HostId> = offered.difference(&self.tainted).cloned().collect();
        counted!("walk.place.offered", room.len() as u64);
        let place = (&room, &self.usable[*at]);
        let host = timed!(
            "walk.place",
            self.engine
                .shadowed_try(walker, place, self.now, &mut self.settled)
        );
        #[cfg(any(test, feature = "test-support"))]
        {
            let holders = &self.holders;
            let held = host
                .as_ref()
                .and_then(|host| holders.get(host).map(|holder| (host, &holder.job)));
            self.engine.note_backfilled(&walker.job, held);
        }
        self.tainted
            .extend(host.clone().filter(|_| walker.host_isolation));
        host
    }

    fn reserve(
        &mut self,
        at: &usize,
        open: &BTreeSet<HostId>,
        behind: bool,
    ) -> BTreeMap<HostId, u64> {
        let usable = &self.usable[*at];
        let hosts = open.iter().filter(|host| usable.contains(host));
        let hosts = hosts.filter(|host| !self.tainted.contains(*host));
        let walker = &self.walkers[*at];
        let held = timed!(
            "walk.reserve",
            self.engine.reservation(walker, (hosts, behind))
        );
        for (host, start) in &held {
            self.engine.hold_for(walker, host, *start);
            self.holders.insert(host.clone(), walker.clone());
        }
        held
    }
}

impl Engine {
    /// The hosts of `hosts` that `walker`, which waits, holds, each with the start it expects
    /// there in milliseconds from now; `behind` when a host it could use is held for a job ahead of it
    /// (the module's doc). Its memory is judged as a placement at `now` judges it: by the room, or
    /// by the host's memory sum on a host whose memory the walk judges, from the first start its
    /// curve fits there with its CPU curve ([`Engine::start_on`]). Of the hosts with the earliest
    /// start, and of the curve hosts when none has a start it can tell, it holds the one it would
    /// fill least ([`Engine::fill_of`]), the first in the walk's order on a tie. A job behind another
    /// with a curve host among `hosts` holds nothing, whatever its start, so none is searched for.
    pub(super) fn reservation<'h>(
        &mut self,
        walker: &Walker,
        (hosts, behind): (impl Iterator<Item = &'h HostId>, bool),
    ) -> BTreeMap<HostId, u64> {
        let hosts: Vec<&HostId> = hosts.collect();
        let curved = |host: &&HostId| (self.curves == Curves::On) & self.cpu_table(host).is_some();
        if behind & hosts.iter().any(curved) {
            return BTreeMap::new();
        }
        let mut starts: Vec<(&HostId, Option<u64>, bool, Fill)> = Vec::new();
        for host in hosts {
            #[cfg(test)]
            {
                self.start_searches += 1;
            }
            let (curved, start) = self.told_start(walker, host);
            let fill = self.fill_of(walker, host);
            starts.push((host, start, curved, fill));
        }
        let known = starts
            .iter()
            .filter_map(|(host, start, _, fill)| start.map(|start| (start, *fill, *host)));
        let earliest = known.min_by_key(|(start, fill, _)| (*start, *fill));
        let curved = starts.iter().filter(|(_, _, curved, _)| *curved);
        let fewest = curved.min_by_key(|(.., fill)| *fill);
        let earliest = earliest.map(|(start, _, host)| (start, host));
        let held = earliest.or(fewest.map(|(host, ..)| (0, *host)));
        match held {
            Some((start, host)) => BTreeMap::from([(host.clone(), start)]),
            None => starts
                .iter()
                .map(|(host, ..)| ((*host).clone(), 0))
                .collect(),
        }
    }

    /// Whether `host` books by curve in this walk, and the start `walker` can be told there
    /// ([`Engine::start_on`]) when the host has room for it now on every other axis and holds no
    /// host port it declares; no start otherwise.
    fn told_start(&self, walker: &Walker, host: &HostId) -> (bool, Option<u64>) {
        let (curved, start) = self.start_on(walker, host);
        let room = self.room_fits(host, walker.booked);
        let room = room & !self.port_held_on(host, &walker.host_ports);
        (curved, start.filter(|_| room))
    }

    /// Puts `walker`, which waits and holds `host` from `start_ms` from now, into the sums the
    /// walk judges the host by, to the walk's end (the module's doc): its CPU curve, held to the
    /// host's cores, into the host's CPU sum when the host books by curve under
    /// [`Curves::On`], and its memory curve into the host's memory sum when the walk judges the
    /// host's memory. Nothing on any other host.
    pub(super) fn hold_for(&mut self, walker: &Walker, host: &HostId, start_ms: u64) {
        let on = self.curves == Curves::On;
        let table = self.book.tables.get(host).filter(|_| on);
        let table = table.map(|table| table.with_waiter(&walker.cpu_term(), start_ms));
        self.book
            .held
            .extend(table.map(|table| (host.clone(), table)));
        let charge = self.remaining.charges.get(host);
        let charge = charge.filter(|_| self.judges_memory(host));
        let job = &walker.job;
        let charge = charge.map(|charge| charge.with_waiter(job, &walker.memory, start_ms));
        self.remaining
            .held
            .extend(charge.map(|charge| (host.clone(), charge)));
    }

    /// Whether the walk judges a job behind the one `host` is held for by the host's sums with
    /// the held job in them ([`Engine::hold_for`]): its CPU sum has it, and its memory sum has it
    /// too, unless the room holds the host to no memory capacity (nothing tests its memory).
    pub(super) fn judges_held(&self, host: &HostId) -> bool {
        let cpu = self.book.held.contains_key(host);
        let unheld = self.room.memory_capacity(host).is_none();
        let memory = self.remaining.held.contains_key(host) | unheld;
        cpu & memory
    }

    /// Holds again, in a walk that resumes where an earlier one ended (`jobs_resume`), each host of
    /// `walked` that earlier walk held for a job of `holders`: from the start the sums this walk
    /// built tell for it there ([`Engine::told_start`], start 0 on a curve host where it has none,
    /// as [`Engine::reservation`] holds it), which `walked` then holds, and with its terms in
    /// those sums ([`Engine::hold_for`]). The start the earlier walk held was told from its own
    /// sums, at its own time: a job behind is judged beside the held job where it is expected to
    /// start now. A host that books no CPU by curve keeps the start it was held at.
    pub(super) fn hold_again(
        &mut self,
        walked: &mut Walked<usize, HostId, u64>,
        holders: &Holders,
    ) {
        for (host, holder) in holders {
            let (curved, start) = self.told_start(holder, host);
            if curved {
                let start = start.unwrap_or(0);
                walked.held.insert(host.clone(), start);
                self.hold_for(holder, host, start);
            }
        }
    }

    /// When all that `walker` uses ends if it starts now, in milliseconds from now (the module's
    /// doc), under [`Curves::On`]; `None` when the walk cannot tell, and under any other mode.
    pub(super) fn job_end(&mut self, walker: &Walker, now: FarmTime) -> Option<u64> {
        let on = self.curves == Curves::On;
        let cpu = on.then_some(walker.curve.as_ref()).flatten();
        let cpu = cpu.map(|shaped| shaped.curve.end_ms());
        let keys = cpu.and(self.mean_keys_of(&walker.job));
        let curves = &mut self.book.curves;
        let ahead = keys.and_then(|keys| {
            let at = (0, now);
            self.sizes.ahead_of(&keys, Resource::Memory, at, curves)
        });
        let memory = ahead.filter(|ahead| ahead.has_run);
        let memory = memory.map(|_| walker.memory.end_ms());
        cpu.zip(memory).map(|(cpu, memory)| cpu.max(memory))
    }
}

/// Whether `a` and `b` ask the same of a host and the walk would offer and judge them alike: the
/// same request but for its key, booking, network, host ports, isolation, bars, wall limit, CPU
/// curve and memory curve.
fn same_size((a, b): (&Walker, &Walker)) -> bool {
    let Request {
        key: _,
        qos,
        kind,
        resources,
        needs,
        hermetic,
        do_not_cache,
        whole_worker,
        pin,
    } = &a.request;
    let other = &b.request;
    let request = (*qos == other.qos)
        & (*kind == other.kind)
        & (*resources == other.resources)
        & (*needs == other.needs)
        & (*hermetic == other.hermetic)
        & (*do_not_cache == other.do_not_cache)
        & (*whole_worker == other.whole_worker)
        & (*pin == other.pin);
    let curve = (a.cpu_term() == b.cpu_term()) & (a.memory == b.memory);
    request
        & (a.booked == b.booked)
        & (a.network == b.network)
        & (a.host_ports == b.host_ports)
        & (a.host_isolation == b.host_isolation)
        & (a.barred == b.barred)
        & (a.wall == b.wall)
        & curve
}
