//! A queued job as a walk offers it to the engine ([`Walker`]): its request, what it books,
//! the hosts its bars keep it off and what else the walk needs of it.

use std::collections::BTreeSet;
use std::time::Duration;

use js_caps::{MOUNT_PROVIDER_PREFIX, is_mount_provider_key};
use js_jobs::{Booked, Isolation, JobId, JobRecord, Needs};
use js_sched::{Prediction, Request};
use js_sizing::JobCurve;
use js_types::sched::FarmTime;
use js_types::{HostId, JobNetwork};
use tracing::warn;

use super::curve_room::{KindCurve, Shaped};
use super::jobs::{job_network, job_request};
use super::memory_room::FOR_LIFE_MS;
use super::whole_jobs;
use crate::sizes::FLAT_TERM_MS;

/// A queued job, as a pass offers it to the engine.
#[derive(Debug, Clone)]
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
    /// The mount providers the job's layers and mounts name (its `mount-provider.<name>`
    /// capabilities): a host that reports one of them down ([`crate::room::OpenHost`]'s
    /// `providers_down`) does not take it.
    pub(super) providers: BTreeSet<String>,
    pub(super) wall: Duration,
    pub(super) charge: Prediction,
    /// The CPU curve the job is judged by when it leaves its CPU at 0 and one of its classes has a
    /// curve with a point at age 0 under `--placement-curves on`, or would be judged by under
    /// `shadow` ([`super::Engine::shaped`]); `None`: it is judged by its flat figure for the first
    /// 62 s ([`Walker::cpu_flat`]). The booking it is stored with is its flat number either way.
    pub(super) curve: Option<Shaped>,
    /// What the job is charged for its CPU when it has no curve, in millicores: what it named
    /// when it named a CPU; when it left its CPU at 0, its class's flat figure
    /// ([`js_sizing::Summary::curve_cpu_millis`]), or, while no host's bounds are known, the
    /// figure the job was sized to ([`super::Engine::shaped`]).
    pub(super) cpu_flat: u64,
    /// Whether the job named its CPU (set by [`super::Engine::shaped`], which reads the job as
    /// it was submitted, not as it was sized): the host sum charges it that figure for its life
    /// ([`FOR_LIFE_MS`]), as the memory sum charges a job that named its memory, where a job that
    /// left it at 0 is charged by its class's curve or the flat figure for the first 62 s.
    pub(super) cpu_named: bool,
    /// What the job is predicted to hold of memory from its start, in bytes, as a host's memory sum
    /// reads it ([`super::Engine::queued_memory`]): its class's, target class's or kind's curve at
    /// age 0, its flat figure for its life when none of them has one, or its booking for its life
    /// when it named its memory. Nothing under `--placement-curves off`, which judges no memory by
    /// curve.
    pub(super) memory: JobCurve,
    /// Its class's name, for the curve mode's lines, under `--placement-curves shadow` and
    /// `on`; `None` under `off`.
    pub(super) class: Option<String>,
    /// What the job's CPU is predicted from ([`super::Engine::shaped`]), for the prediction its
    /// placement keeps; meaningful under `--placement-curves shadow` and `on` only.
    pub(super) cpu_basis: js_types::CpuBasis,
    /// Its kind's curve, when its class and target class have no curve and its kind has one, for
    /// the prediction its placement keeps ([`super::Engine::shaped`]); booked only when it is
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
            open_files: resources.open_files(),
        },
        network: job_network(job.spec.network),
        host_ports: ports.into_iter().collect(),
        providers: providers_of(job),
        wall: Duration::from_secs(job.spec.wall_limit_secs),
        charge,
        curve: None,
        cpu_flat: resources.cpu_millis(),
        cpu_named: false,
        memory: JobCurve::default(),
        class: None,
        cpu_basis: js_types::CpuBasis::NoProfile,
        kind_curve: None,
    })
}

impl Walker {
    /// The job's CPU as the host sum reads it, from its start: what it named for its life
    /// ([`FOR_LIFE_MS`]) when it named its CPU, else its class's curve at age 0, or its flat
    /// figure for the first [`FLAT_TERM_MS`] when it has none; not yet held to a host's cores.
    pub(super) fn cpu_term(&self) -> JobCurve {
        match (&self.curve, self.cpu_named) {
            (_, true) => JobCurve::held(self.cpu_flat, FOR_LIFE_MS),
            (Some(shaped), false) => shaped.curve.clone(),
            (None, false) => JobCurve::held(self.cpu_flat, FLAT_TERM_MS),
        }
    }
}

/// The names of the mount providers `job` requires: its capabilities of the form
/// `mount-provider.<name>`, with the prefix taken off.
fn providers_of(job: &JobRecord) -> BTreeSet<String> {
    let keys = job.spec.constraints.capabilities.keys();
    let names = keys.filter(|key| is_mount_provider_key(key));
    names
        .filter_map(|key| key.strip_prefix(MOUNT_PROVIDER_PREFIX))
        .map(str::to_owned)
        .collect()
}
