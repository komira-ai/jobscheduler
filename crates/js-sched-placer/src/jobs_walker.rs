//! A queued job as a walk offers it to the engine ([`Walker`]): its request, what it books,
//! the hosts its bars keep it off and what else the walk needs of it.

use std::collections::{BTreeMap, BTreeSet};
use std::time::Duration;

use js_jobs::{Booked, Isolation, JobId, JobRecord, Needs};
use js_sched::{Prediction, Request};
use js_types::sched::FarmTime;
use js_types::{HostId, JobNetwork};
use tracing::warn;

use super::curve_room::{KindCurve, Shaped};
use super::jobs::{job_network, job_request};
use super::{Engine, whole_jobs};
use crate::map;

/// A queued job, as a pass offers it to the engine.
pub(super) struct Walker {
    pub(super) job: JobId,
    /// Whether the job runs on the machine itself (host isolation).
    pub(super) host_isolation: bool,
    /// The hosts its bars keep it off at the walk's time ([`whole_jobs::barred_hosts`]).
    pub(super) barred: BTreeSet<HostId>,
    pub(super) request: Request,
    pub(super) booked: Booked,
    /// The network level the job asks for.
    pub(super) network: JobNetwork,
    /// The host ports the job declares, sorted, each once.
    pub(super) host_ports: Vec<u16>,
    pub(super) wall: Duration,
    pub(super) charge: Prediction,
    /// The CPU curve the job books by when it leaves its CPU at 0 and its class passes its
    /// checks under `--placement-curves on`, or would book by under `shadow`
    /// ([`super::Engine::shaped`]); `None`: it books its flat number at every slot. The booking
    /// it is stored with is its flat number either way.
    pub(super) curve: Option<Shaped>,
    /// Its class's name, for the curve mode's lines, under `--placement-curves shadow` and
    /// `on`; `None` under `off`.
    pub(super) class: Option<String>,
    /// What the job's CPU is predicted from ([`super::Engine::shaped`]), for the prediction its
    /// placement keeps; meaningful under `--placement-curves shadow` and `on` only.
    pub(super) cpu_basis: js_types::CpuBasis,
    /// Its kind's curve, when its class has no passing curve and its kind's passes, for the
    /// prediction its placement keeps ([`super::Engine::shaped`]); booked only when it is
    /// `curve` too (`--placement-kind-curves on`).
    pub(super) kind_curve: Option<KindCurve>,
}

/// The queued `job` as a pass offers it to the engine at `now`; `None` for a job that books the
/// whole host (the pass queues it with [`super::Engine::whole_jobs`]), and for one whose constraints
/// are no platform requirements (logged).
pub(super) fn walker(job: &JobRecord, now: FarmTime) -> Option<Walker> {
    let Needs::Shape(resources) = &job.spec.needs else {
        return None;
    };
    let request = job_request(job, resources)
        .inspect_err(|error| warn!(job = %job.id, %error, "a queued job's constraints are no platform requirements; it is not placed"))
        .ok()?;
    let ports: BTreeSet<u16> = job.spec.ports.iter().map(|port| port.host).collect();
    let charge = Prediction {
        cpu_millis: resources.cpu_millis(),
        memory_bytes: resources.memory_bytes(),
        cold: false,
        life_minutes: 1,
    };
    Some(Walker {
        job: job.id.clone(),
        host_isolation: job.spec.constraints.isolation == Isolation::Host,
        barred: whole_jobs::barred_hosts(job, now),
        request,
        booked: Booked::Shape {
            cpu_millis: resources.cpu_millis(),
            memory_bytes: resources.memory_bytes(),
            disk_bytes: resources.disk_bytes(),
            accelerators: resources.gpus(),
        },
        network: job_network(job.spec.network),
        host_ports: ports.into_iter().collect(),
        wall: Duration::from_secs(job.spec.wall_limit_secs),
        charge,
        curve: None,
        class: None,
        cpu_basis: js_types::CpuBasis::NoProfile,
        kind_curve: None,
    })
}

impl Engine {
    /// The share of each of `hosts` its bookings take at the walk's start, in thousandths of its
    /// capacity (the larger of its CPU and memory shares): the lower it is, the sooner a waiting
    /// head is expected to start there ([`soonest`]). A host the scheduler has no capacity for
    /// reads as full.
    pub(super) fn booked_shares<'a>(
        &self,
        hosts: impl Iterator<Item = &'a HostId>,
    ) -> BTreeMap<HostId, u64> {
        let share = |booked: u64, capacity: u64| {
            booked
                .saturating_mul(1000)
                .checked_div(capacity)
                .unwrap_or(u64::MAX)
        };
        let of = |host: &HostId| {
            let worker = map::worker(host);
            let booked = self.sched.booked(&worker).unwrap_or_default();
            let capacity = self.sched.capacity(&worker).unwrap_or_default();
            let cpu = share(booked.cpu_millis, capacity.cpu_millis);
            cpu.max(share(booked.memory_bytes, capacity.memory_bytes))
        };
        hosts.map(|host| (host.clone(), of(host))).collect()
    }
}

/// The host of `usable` a waiting head holds ([`js_sched::walk_in_order`]): the one where it is
/// expected to start soonest, the least booked by `shares` (a host it has no share for last),
/// the first by name on a tie; `None` when `usable` is empty.
pub(super) fn soonest(shares: &BTreeMap<HostId, u64>, usable: &BTreeSet<HostId>) -> Option<HostId> {
    let share = |host: &&HostId| {
        (
            shares.get(*host).copied().unwrap_or(u64::MAX),
            (*host).clone(),
        )
    };
    usable.iter().min_by_key(share).cloned()
}

#[cfg(test)]
#[path = "jobs_walker_tests.rs"]
mod tests;
