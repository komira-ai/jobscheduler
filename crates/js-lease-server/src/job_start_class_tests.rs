//! The two classes a start carries: the egress class of a job of the class `target` and the
//! principal class of the client that submitted the job.

use std::collections::BTreeSet;

use js_agent_wire::{EgressClass, PrincipalClass};
use js_jobs::{ClientName, JobClass};

use super::*;

/// A client name.
fn client(text: &str) -> ClientName {
    ClientName::parse(text).expect("a client name")
}

/// A host whose agent gives every network level and forwards no port.
fn open_ceiling() -> NetworkCeiling {
    let capabilities = BTreeMap::from([(EGRESS_CAPABILITY.to_owned(), "open".to_owned())]);
    NetworkCeiling::from_capabilities(&capabilities).unwrap()
}

/// A container job of `class` at the network level `policy`, with no declared port.
fn classed(class: JobClass, policy: NetworkPolicy) -> (JobRecord, AllocationRecord) {
    let (mut job, allocation) = records();
    job.class = class;
    job.spec.network = policy;
    job.spec.ports = Vec::new();
    (job, allocation)
}

/// The start of `job` for `allocation` to `host-a`, whose agent gives every network level and
/// reports the egress class `target` when `egress_target`, the configuration marking `trusted`
/// trusted.
fn build_classed(
    job: &JobRecord,
    allocation: &AllocationRecord,
    egress_target: bool,
    trusted: &BTreeSet<ClientName>,
) -> Result<js_agent_wire::JobStartSpec, Unsendable> {
    let host = HostId::new("host-a").unwrap();
    start_of(
        job,
        allocation,
        &BeatContext {
            host: &host,
            ceiling: &open_ceiling(),
            host_jobs: false,
            shape: None,
            os: None,
            logs: None,
            polls_dispatch: false,
            metrics: &NoMetrics,
            layered_rootfs: false,
            vm_mounts: false,
            mount_providers: &[],
            xcodes: &[],
            vm_images: &[],
            classes: StartClasses {
                egress_target,
                trusted,
            },
            limits: crate::job_expiry::JobLimits::DEFAULT,
        },
    )
}

/// A container job of the class `target` at `allow-list`, started on a host that reports
/// `egress-target`, carries the egress class `target`; with the egress class, an agent keeps
/// the job to the target list. It catches a target job sent without its class, which would run
/// with the host's own allow-list.
#[test]
fn a_target_job_at_allow_list_in_a_container_carries_the_target_egress_class() {
    let (job, allocation) = classed(JobClass::Target, NetworkPolicy::AllowList);
    let start = build_classed(&job, &allocation, true, &BTreeSet::new()).unwrap();
    assert_eq!(start.egress_class, Some(EgressClass::Target));
    assert_eq!(start.network, Level::AllowList);
}

/// The same job to a host that does not report `egress-target` is not sent
/// ([`Unsendable::EgressTargetNotReported`]), whoever submitted it. It catches a start sent to
/// an agent from before the class, which would give the job the host's allow-list.
#[test]
fn a_target_job_at_allow_list_is_not_sent_to_a_host_that_does_not_report_the_class() {
    let (job, allocation) = classed(JobClass::Target, NetworkPolicy::AllowList);
    let trusted = BTreeSet::from([client("ci")]);
    let refused = build_classed(&job, &allocation, false, &trusted).unwrap_err();
    assert_eq!(refused, Unsendable::EgressTargetNotReported);
    assert_eq!(
        refused.to_string(),
        "the job is of the class target at allow-list and the host does not report egress-target"
    );
}

/// A target job at the level `open` or `none` carries no egress class, and is sent to a host
/// that does not report the class: the class decides only the allow-list. It catches a class
/// sent for a level that has no list, and a job at such a level refused for what it never uses.
#[test]
fn a_target_job_at_open_or_none_carries_no_egress_class() {
    for policy in [NetworkPolicy::Open, NetworkPolicy::None] {
        let (job, allocation) = classed(JobClass::Target, policy);
        for reported in [true, false] {
            let start = build_classed(&job, &allocation, reported, &BTreeSet::new()).unwrap();
            assert_eq!(start.egress_class, None, "{policy:?} {reported}");
        }
    }
}

/// A job of every other class at `allow-list` carries no egress class, and is sent to a host
/// that does not report it. It catches the class set for a job that did not come from a build
/// target, which would take away the host's allow-list from every job.
#[test]
fn a_job_of_another_class_at_allow_list_carries_no_egress_class() {
    for class in [JobClass::Default, JobClass::PrCheck, JobClass::Release] {
        let (job, allocation) = classed(class, NetworkPolicy::AllowList);
        for reported in [true, false] {
            let start = build_classed(&job, &allocation, reported, &BTreeSet::new()).unwrap();
            assert_eq!(start.egress_class, None, "{class:?} {reported}");
        }
    }
}

/// The start of the native `job` for `allocation` to `host-a`, whose agent reports the layered
/// root file system and no egress class, the configuration marking `trusted` trusted.
fn build_native(
    job: &JobRecord,
    allocation: &AllocationRecord,
    trusted: &BTreeSet<ClientName>,
) -> js_agent_wire::JobStartSpec {
    let host = HostId::new("host-a").unwrap();
    start_of(
        job,
        allocation,
        &BeatContext {
            host: &host,
            ceiling: &allow_list(),
            host_jobs: false,
            shape: None,
            os: None,
            logs: None,
            polls_dispatch: false,
            metrics: &NoMetrics,
            layered_rootfs: true,
            vm_mounts: false,
            mount_providers: &[],
            xcodes: &[],
            vm_images: &[],
            classes: StartClasses {
                egress_target: false,
                trusted,
            },
            limits: crate::job_expiry::JobLimits::DEFAULT,
        },
    )
    .unwrap()
}

/// A native (Mac) job of the class `target` at `allow-list` carries no egress class and is sent
/// to a host that does not report it: its allow-list is the host's packet filter. It catches
/// the class set for a bundle run, which no Mac agent reads.
#[test]
fn a_native_target_job_carries_no_egress_class() {
    let (mut job, allocation) = native_records("reg/kbf-task");
    job.class = JobClass::Target;
    job.spec.network = NetworkPolicy::AllowList;
    let start = build_native(&job, &allocation, &BTreeSet::new());
    assert!(start.run.is_some());
    assert_eq!(start.egress_class, None);
}

/// A job of a client the configuration marks trusted is sent as trusted; a job of any other
/// client, of a client the configuration does not name, and of no client as untrusted. Every
/// start carries the class. It catches a class that is not sent, trust read as the default,
/// and a job with no client taken for a trusted one.
#[test]
fn every_start_carries_the_principal_class_of_the_jobs_client() {
    let (mut job, allocation) = classed(JobClass::Default, NetworkPolicy::AllowList);
    let trusted = BTreeSet::from([client("trunk")]);
    for (named, wants) in [
        (Some("trunk"), PrincipalClass::Trusted),
        (Some("pr"), PrincipalClass::Untrusted),
        (Some("gone"), PrincipalClass::Untrusted),
        (None, PrincipalClass::Untrusted),
    ] {
        job.client = named.map(client);
        let start = build_classed(&job, &allocation, false, &trusted).unwrap();
        assert_eq!(start.principal, Some(wants), "{named:?}");
    }
    let nobody = BTreeSet::new();
    job.client = Some(client("trunk"));
    let start = build_classed(&job, &allocation, false, &nobody).unwrap();
    assert_eq!(
        start.principal,
        Some(PrincipalClass::Untrusted),
        "the trust is the configuration's now"
    );
}

/// A native job's start carries the principal class too, as a container job's does. It catches
/// the class sent only with container starts.
#[test]
fn a_native_start_carries_the_principal_class() {
    let (mut job, allocation) = native_records("reg/kbf-task");
    job.client = Some(client("trunk"));
    let trusted = BTreeSet::from([client("trunk")]);
    let start = build_native(&job, &allocation, &trusted);
    assert!(start.run.is_some());
    assert_eq!(start.principal, Some(PrincipalClass::Trusted));
}
