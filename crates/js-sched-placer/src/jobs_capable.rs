//! Which open hosts a walk may offer a queued job ([`rule_hosts`]), held to the rules of
//! [`RULES`] in order, and the one warning a walk logs for a job it finds no such host for
//! ([`Engine::warn_no_host`]).
//!
//! A job that no open host may take waits, and its queue status says no open host can run it.
//! The warning says why, once: which rule left it no host (the last rule, in the order of
//! [`RULES`], that ruled out an open host: asked in that order, the one after which none was
//! left) and what the job asks that the first open host whose report misses its platform
//! requirements lacks (`fuse-device=true`). A job is warned of again only after a walk found it
//! a host, or after it left the queue and came back.

use std::collections::{BTreeMap, BTreeSet};

use js_caps::NodeCaps;
use js_jobs::{JobId, JobRecord};
use js_sched::ceiling::within_ceiling;
use js_types::HostId;
use js_types::sched::Resources;
use tracing::warn;

use crate::engine::jobs_walker::Walker;
use crate::engine::{Engine, Node};
use crate::room::OpenHost;

/// The rules a walk holds an open host to for a job, in the order it asks them: the job's
/// platform requirements met by the host's report, its booking within what the scheduler holds
/// of the host (with a driver of its kind), the host's network ceiling covering the job's level
/// and host ports, host jobs run by the host for a job that runs on the machine, the job's bars
/// kept, the host's open-file budget taking the job's open files, and no mount provider the job
/// names down on the host.
pub(super) const RULES: [&str; 7] = [
    "capabilities",
    "size",
    "network ceiling",
    "host jobs",
    "bars",
    "open files",
    "mount provider down",
];

/// The index in [`RULES`] of a mount provider the job names down on the host: a host ruled out
/// by it alone is booked as refused for it (`Engine::book_provider_down`).
pub(super) const PROVIDER_DOWN: usize = 6;

/// An open host, as a walk judged it for one job.
pub(super) struct Ruled<'a> {
    /// The host.
    pub(super) host: &'a HostId,
    /// The capabilities its node report carries.
    caps: &'a NodeCaps,
    /// How the pass offers it.
    pub(super) offer: &'a OpenHost,
    /// The first rule of [`RULES`] it fails for the job, by index; `None`: it may take the job.
    pub(super) rule: Option<usize>,
}

/// Each host of `nodes`, the open hosts with their node reports, judged for `walker`, with
/// `capacity` the scheduler's capacity of a host (`None`: it holds none).
pub(super) fn rule_hosts<'a>(
    walker: &Walker,
    nodes: &'a BTreeMap<HostId, (Node, &'a OpenHost)>,
    capacity: impl Fn(&HostId) -> Option<Resources>,
) -> Vec<Ruled<'a>> {
    let request = &walker.request;
    let ports = &walker.host_ports;
    nodes
        .iter()
        .map(|(host, ((_, caps), offer))| {
            let passed = [
                request.needs.matches(caps),
                capacity(host).is_some_and(|capacity| request.runnable_on(caps, &capacity)),
                within_ceiling(&offer.ceiling, walker.network, ports).is_ok(),
                !walker.host_isolation | offer.host_jobs,
                !walker.barred.contains(host),
                offer.takes_open_files(walker.booked),
                offer.providers_down.is_disjoint(&walker.providers),
            ];
            let rule = passed.iter().position(|passed| !passed);
            Ruled {
                host,
                caps,
                offer,
                rule,
            }
        })
        .collect()
}

/// A job that a walk found no open host for.
pub(super) struct NoHost {
    job: JobId,
    /// The rule of [`RULES`] that left it none, by index; `None`: no host was open.
    rule: Option<usize>,
    /// What it asks that the first open host whose report misses its platform requirements
    /// lacks, each in request syntax (`fuse-device=true`); empty when every open host meets them.
    unmet: Vec<String>,
}

impl NoHost {
    /// The job of `walker`, for which `ruled` holds no host that may take it.
    pub(super) fn of(walker: &Walker, ruled: &[Ruled<'_>]) -> Self {
        let needs = &walker.request.needs;
        let unmet = ruled
            .iter()
            .map(|ruled| needs.unmet(ruled.caps))
            .find(|unmet| !unmet.is_empty())
            .unwrap_or_default();
        Self {
            job: walker.job.clone(),
            rule: ruled.iter().map(|ruled| ruled.rule).max().flatten(),
            unmet: unmet.iter().map(ToString::to_string).collect(),
        }
    }
}

/// The jobs a walk warned of as having no open host, and found none for since.
#[derive(Debug, Default)]
pub(crate) struct Warned(BTreeSet<JobId>);

impl Engine {
    /// Logs one warning for each job of `none`, the jobs a walk over `queued` found no open host
    /// for (`hosts` being how many hosts were open), unless a walk warned of it before and found
    /// it none since: a job of `capable`, one the walk found a host for, or a job no longer in
    /// `queued`, is warned of again the next time a walk finds it none.
    pub(super) fn warn_no_host<'j>(
        &mut self,
        queued: &[JobRecord],
        capable: impl Iterator<Item = &'j JobId>,
        none: Vec<NoHost>,
        hosts: usize,
    ) {
        let queued: BTreeSet<&JobId> = queued.iter().map(|job| &job.id).collect();
        let warned = &mut self.refused.no_host.0;
        warned.retain(|job| queued.contains(job));
        for job in capable {
            warned.remove(job);
        }
        for NoHost { job, rule, unmet } in none {
            let rule = rule.map_or("no open host", |rule| RULES[rule]);
            if warned.insert(job.clone()) {
                warn!(job = %job, rule = %rule, ?unmet, hosts, "no open host can run the job");
            }
        }
    }
}
