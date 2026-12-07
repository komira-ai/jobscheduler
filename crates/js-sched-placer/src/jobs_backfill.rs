//! The backfill of a walk of the queued jobs ([`js_sched::walk_in_order`], with [`JobWalk`] as its
//! [`QueueBackfill`]): the hosts the first job that waits holds, the start it expects there, and
//! when a job behind it ends.
//!
//! **What a job that waits holds** ([`Engine::reservation`]). Of the hosts it could run on that no
//! job ahead of it holds, the one where its CPU curve fits first ([`Engine::cpu_start`], the
//! running jobs' curves as the host's table charges them, ahead of now), the first in the walk's
//! order on a tie: it holds that host alone, at that start, in slots of 2 s from now, unless a host
//! it could use is held already for a job ahead of it, when it holds nothing and waits its turn. A
//! start can be told only on a host that books by curve under `--placement-curves on` and has room
//! for the job now on every other axis (its memory, disk and GPUs, and no host port it declares
//! held there): the walk cannot tell when a host's memory frees. A job with no such host but some
//! curve host it could run on holds the first of those alone, at start 0, which takes no job
//! behind it, so the host drains for it. A job with no curve host it could run on holds every host
//! it could run on at start 0, behind another job or not: the walk's order before backfill, which
//! `--placement-curves off` and `shadow` keep.
//!
//! **When a job ends** ([`Engine::job_end`]). A job ends at the first slot from its start from
//! which both its CPU charge (its class's curve, weighted by how many of the class's runs lasted
//! to each slot, as a placement charges it to its host's table) and its memory charge (what its
//! class's kept runs held at each slot from age 0, as a placement charges it to its host's memory:
//! [`js_sizing::MemoryCurve::ahead`]) are 0 at every slot: every kept run of its class had ended
//! by then. A job whose CPU or memory it named, whose class has kept no run of
//! either, or some of whose runs lasted past 128 s has no end the walk can tell, and is placed on
//! a held host never.
//!
//! **Same size.** Two jobs are the same size when they ask the same of a host and the walk would
//! offer and judge them alike: the same request but for its key (each job's own id), the same
//! booking, network, host ports, isolation, bars, wall limit and CPU curve, and the same end
//! ([`same_size`]).

use std::collections::{BTreeMap, BTreeSet};

use js_sched::{QueueBackfill, Request};
use js_sizing::in_curve_slots;
use js_types::HostId;
use js_types::sched::FarmTime;

use super::Engine;
use super::jobs_walker::Walker;
use crate::sizes::Curves;

/// One walk of a pass's queued jobs, each named by its index in `walkers`.
pub(super) struct JobWalk<'a> {
    pub(super) engine: &'a mut Engine,
    pub(super) walkers: &'a [Walker],
    /// The hosts each job could run on with room.
    pub(super) usable: &'a [BTreeSet<&'a HostId>],
    /// When each job ends ([`Engine::job_end`]).
    pub(super) ends: Vec<Option<usize>>,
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
    /// Slots of 2 s from now.
    type Start = usize;

    fn can_use(&self, at: &usize, host: &HostId) -> bool {
        self.usable[*at].contains(host)
    }

    fn same_size(&self, at: &usize, other: &usize) -> bool {
        let walkers = (&self.walkers[*at], &self.walkers[*other]);
        (self.ends[*at] == self.ends[*other]) & same_size(walkers)
    }

    fn ends_by(&self, at: &usize, start: &usize) -> bool {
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
    ) -> BTreeMap<HostId, usize> {
        let usable = &self.usable[*at];
        let hosts = open.iter().filter(|host| usable.contains(host));
        let hosts = hosts.filter(|host| !self.tainted.contains(*host));
        let walker = &self.walkers[*at];
        self.engine.reservation(walker, (hosts, behind), self.now)
    }
}

impl Engine {
    /// The hosts of `hosts` that `walker`, which waits, holds, each with the start it expects
    /// there in slots from now; `behind` when a host it could use is held for a job ahead of it
    /// (the module's doc). Its memory is judged as a placement at `now` judges it: by the room,
    /// or slot by slot on a host whose memory the walk judges ([`Engine::memory_fits`]).
    pub(super) fn reservation<'h>(
        &mut self,
        walker: &Walker,
        (hosts, behind): (impl Iterator<Item = &'h HostId>, bool),
        now: FarmTime,
    ) -> BTreeMap<HostId, usize> {
        let mut starts: Vec<(&HostId, Option<usize>, bool)> = Vec::new();
        for host in hosts {
            let cpu = self.cpu_start(walker, host);
            let room = self.room_fits(host, walker.booked) & self.memory_fits(walker, host, now);
            let room = room & !self.port_held_on(host, &walker.host_ports);
            starts.push((host, cpu.filter(|_| room), cpu.is_some()));
        }
        let known = starts
            .iter()
            .filter_map(|(host, start, _)| start.zip(Some(*host)));
        let curved = starts.iter().find(|(_, _, curved)| *curved);
        let held = known.min().or(curved.map(|(host, _, _)| (0, *host)));
        match held {
            Some(_) if behind => BTreeMap::new(),
            Some((start, host)) => BTreeMap::from([(host.clone(), start)]),
            None => starts
                .iter()
                .map(|(host, ..)| ((*host).clone(), 0))
                .collect(),
        }
    }

    /// When all that `walker` uses ends if it starts now, in slots from now (the module's doc),
    /// under [`Curves::On`]; `None` when the walk cannot tell, and under any other mode.
    pub(super) fn job_end(&mut self, walker: &Walker, now: FarmTime) -> Option<usize> {
        let on = self.curves == Curves::On;
        let cpu = on
            .then(|| ends(&Self::charges_from_start(walker)))
            .flatten();
        let key = cpu.and(self.memory_key_of(&walker.job));
        let flat = walker.charge.memory_bytes;
        let curve = key.and_then(|key| self.memory_charge(&key, flat, now));
        let memory = curve.and_then(|curve| ends(&in_curve_slots(&curve.ahead(0))));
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
    let curves = (a.curve.as_ref(), b.curve.as_ref());
    let curve = curves.0.map(|own| &own.curve) == curves.1.map(|own| &own.curve);
    request
        & (a.booked == b.booked)
        & (a.network == b.network)
        & (a.host_ports == b.host_ports)
        & (a.host_isolation == b.host_isolation)
        & (a.barred == b.barred)
        & (a.wall == b.wall)
        & curve
}
