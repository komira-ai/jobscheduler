//! The backfill of a walk of the queued jobs ([`js_sched::walk_in_order`], with [`JobWalk`] as its
//! [`QueueBackfill`]): the hosts the first job that waits holds, the start it expects there, and
//! when a job behind it ends.
//!
//! **What a job that waits holds** ([`Engine::reservation`]). Of the hosts it could run on that no
//! job ahead of it holds, the one where it fits first: where its CPU curve fits
//! ([`Engine::cpu_start`], the host's sum of the running jobs' curves at their own ages, ahead of
//! now) and, on a host whose memory the walk judges by curve, its memory charge too
//! ([`Engine::memory_start`], the running jobs' memory charges at each slot ahead), whichever is
//! later; of the hosts with that start, the one it would fill least by both curves
//! ([`Engine::fill_of`]), the first in the walk's order on a tie. It holds that host alone, at that
//! start, in milliseconds from now, unless a host it could use is held already for a job ahead of
//! it, when it holds nothing and waits its turn. A start can be told only on a host that books by
//! curve under `--placement-curves on` and has room for the job now on every other axis (its disk
//! and GPUs, its memory on a host whose memory the room judges, and no host port it declares held
//! there), and whose memory charge, if the walk judges it, frees room for the job within 128 s.
//! A CPU start is searched to the end of the host's sum, with no cap of 128 s: a start of the
//! first moment from which the job's curve fits what the host's jobs are predicted to use then; a
//! job whose curve fits from no start, even once every job has ended, has none. A job with no
//! such host but some curve host it could run on holds the one of those it would fill least alone,
//! at start 0, which takes no job behind it, so the host drains for it. A job with no curve host
//! it could run on holds every host it could run on at start 0, behind another job or not: the
//! walk's order before backfill, which `--placement-curves off` and `shadow` keep.
//!
//! A job that waits for memory so holds the host whose memory frees for it first, at that start,
//! and the jobs behind it that end by then still run there. Held at start 0 on the first curve host
//! in the walk's order, as it was, each job of much memory that waited drained that same host: its
//! cores idled while it took the jobs of most memory one after another.
//!
//! **When a job ends** ([`Engine::job_end`]). A job ends, in milliseconds from its start, where
//! the last point of its CPU curve above 0 ends (its class's curve at age 0, as a placement adds
//! it to its host's sum) and where its memory charge ends (what its class's kept runs held at each
//! slot from age 0, as a placement charges it to its host's memory:
//! [`js_sizing::MemoryCurve::ahead`]), whichever is later: every kept run of its class had ended
//! by then. A job whose CPU or memory it named, or whose class has kept no run of either, has no
//! end the walk can tell, and is placed on a held host never; so is a job some of whose memory
//! runs lasted past 128 s.
//!
//! **Same size.** Two jobs are the same size when they ask the same of a host and the walk would
//! offer and judge them alike: the same request but for its key (each job's own id), the same
//! booking, network, host ports, isolation, bars, wall limit and CPU curve, and the same end
//! ([`same_size`]).

use std::collections::{BTreeMap, BTreeSet};

use js_sched::{QueueBackfill, Request};
use js_sizing::{SLOT_SECS, in_curve_slots};
use js_types::HostId;
use js_types::sched::FarmTime;

use super::Engine;
use super::curve_room::{CpuStart, Fill};
use super::jobs_walker::Walker;
use crate::sizes::Curves;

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
        let walkers = (&self.walkers[*at], &self.walkers[*other]);
        (self.ends[*at] == self.ends[*other]) & same_size(walkers)
    }

    fn ends_by(&self, at: &usize, start: &u64) -> bool {
        self.ends[*at].is_some_and(|end| end <= *start)
    }

    fn place(&mut self, at: &usize, offered: &BTreeSet<HostId>) -> Option<HostId> {
        let walker = &self.walkers[*at];
        let room: BTreeSet<HostId> = offered.difference(&self.tainted).cloned().collect();
        let place = (&room, &self.usable[*at]);
        let host = self
            .engine
            .shadowed_try(walker, place, self.now, &mut self.settled);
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
        self.engine.reservation(walker, (hosts, behind), self.now)
    }
}

impl Engine {
    /// The hosts of `hosts` that `walker`, which waits, holds, each with the start it expects
    /// there in milliseconds from now; `behind` when a host it could use is held for a job ahead of it
    /// (the module's doc). Its memory is judged as a placement at `now` judges it: by the room,
    /// or slot by slot on a host whose memory the walk judges, from the first slot its charge fits
    /// there ([`Engine::memory_start`]). Of the hosts with the earliest start, and of the curve
    /// hosts when none has a start it can tell, it holds the one it would fill least
    /// ([`Engine::fill_of`]), the first in the walk's order on a tie.
    pub(super) fn reservation<'h>(
        &mut self,
        walker: &Walker,
        (hosts, behind): (impl Iterator<Item = &'h HostId>, bool),
        now: FarmTime,
    ) -> BTreeMap<HostId, u64> {
        let hosts: Vec<&HostId> = hosts.collect();
        let memory = self.memory_booking(walker, &hosts, now);
        let mut starts: Vec<(&HostId, Option<u64>, bool, Fill)> = Vec::new();
        for host in hosts {
            let cpu = self.cpu_start(walker, host);
            let at = match cpu {
                CpuStart::At(at) => Some(at),
                CpuStart::NotCurved | CpuStart::Never => None,
            };
            let memory_start = self.memory_start(host, &memory).map(slot_ms);
            let start = at.zip(memory_start);
            let start = start.map(|(cpu, memory)| cpu.max(memory));
            let room = self.room_fits(host, walker.booked);
            let room = room & !self.port_held_on(host, &walker.host_ports);
            let fill = self.fill_of(walker, host, &memory);
            starts.push((
                host,
                start.filter(|_| room),
                cpu != CpuStart::NotCurved,
                fill,
            ));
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
            Some(_) if behind => BTreeMap::new(),
            Some((start, host)) => BTreeMap::from([(host.clone(), start)]),
            None => starts
                .iter()
                .map(|(host, ..)| ((*host).clone(), 0))
                .collect(),
        }
    }

    /// When all that `walker` uses ends if it starts now, in milliseconds from now (the module's
    /// doc), under [`Curves::On`]; `None` when the walk cannot tell, and under any other mode.
    pub(super) fn job_end(&mut self, walker: &Walker, now: FarmTime) -> Option<u64> {
        let on = self.curves == Curves::On;
        let cpu = on.then_some(walker.curve.as_ref()).flatten();
        let cpu = cpu.map(|shaped| shaped.curve.end_ms());
        let key = cpu.and(self.memory_key_of(&walker.job));
        let flat = walker.charge.memory_bytes;
        let curve = key.and_then(|key| self.memory_charge(&key, flat, now));
        let memory = curve.and_then(|curve| ends(&in_curve_slots(&curve.ahead(0))));
        let memory = memory.map(slot_ms);
        cpu.zip(memory).map(|(cpu, memory)| cpu.max(memory))
    }
}

/// The slot from which every charge of `charges` is 0, the last slot standing for every slot
/// after it; `None` when the last is not 0.
fn ends(charges: &[u64]) -> Option<usize> {
    let tail = charges.last().copied().unwrap_or(0);
    let last = charges.iter().rposition(|charge| *charge > 0);
    (tail == 0).then(|| last.map_or(0, |slot| slot.saturating_add(1)))
}

/// Milliseconds from now of the start of slot `slot` of the memory rows, which are in slots of 2 s
/// ([`js_sizing::SLOT_SECS`]) for the first 128 s.
fn slot_ms(slot: usize) -> u64 {
    let slot = u64::try_from(slot).unwrap_or(u64::MAX);
    slot.saturating_mul(u64::from(SLOT_SECS) * 1_000)
}

/// Whether `a` and `b` ask the same of a host and the walk would offer and judge them alike: the
/// same request but for its key, booking, network, host ports, isolation, bars, wall limit and
/// CPU curve.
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
    let curve = a.cpu_term() == b.cpu_term();
    request
        & (a.booked == b.booked)
        & (a.network == b.network)
        & (a.host_ports == b.host_ports)
        & (a.host_isolation == b.host_isolation)
        & (a.barred == b.barred)
        & (a.wall == b.wall)
        & curve
}
