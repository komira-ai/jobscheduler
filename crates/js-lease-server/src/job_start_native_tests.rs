//! How a start follows from the capabilities `unix-sockets` and `local-mounts` of a native job:
//! the level of its run's network and whether its run may mount.

use js_caps::{FLAG_SET, LOCAL_MOUNTS, UNIX_SOCKETS};

use super::*;

/// A native job holding the capabilities `keys` (each `true`), its network `policy`.
fn holding(keys: &[&str], policy: NetworkPolicy) -> (JobRecord, AllocationRecord) {
    let (mut job, allocation) = native_records("reg/kbf-task");
    job.spec.network = policy;
    for key in keys {
        job.spec
            .constraints
            .capabilities
            .insert((*key).to_owned(), FLAG_SET.to_owned());
    }
    (job, allocation)
}

/// The start of `job` to a host whose agent gives the open network.
fn start_open(job: &JobRecord, allocation: &AllocationRecord) -> js_agent_wire::JobStartSpec {
    let ceiling = NetworkCeiling::from_capabilities(&BTreeMap::from([(
        EGRESS_CAPABILITY.to_owned(),
        "open".to_owned(),
    )]))
    .unwrap();
    build_layered(job, allocation, &ceiling, true).unwrap()
}

/// A native job with no network that holds `unix-sockets` runs at `loopback_unix`, while the
/// start's own network stays the job's (none); a job with no network and without the
/// capability still runs at `off`, and one that holds only `local-mounts` does too. It catches
/// the capability left out of the run's level, which would leave the job without its sockets,
/// and a level raised for a job that did not ask.
#[test]
fn a_native_job_with_unix_sockets_and_no_network_runs_at_loopback_unix() {
    let (job, allocation) = holding(&[UNIX_SOCKETS], NetworkPolicy::None);
    let start = start_open(&job, &allocation);
    let run = start.run.as_ref().unwrap();
    assert_eq!(run.network, NetworkLevel::LoopbackUnix);
    assert!(!run.local_mounts);
    assert_eq!(start.network, Level::None);

    for keys in [vec![], vec![LOCAL_MOUNTS]] {
        let (job, allocation) = holding(&keys, NetworkPolicy::None);
        let start = start_open(&job, &allocation);
        assert_eq!(start.run.unwrap().network, NetworkLevel::Off, "{keys:?}");
    }
}

/// A native job at the allow-list or the open network keeps that level when it also holds
/// `unix-sockets`: the level already allows Unix sockets below the run's directory. It catches
/// a job that asked for more network narrowed to the loopback.
#[test]
fn a_native_job_with_a_network_keeps_its_level_beside_unix_sockets() {
    for (policy, level) in [
        (NetworkPolicy::AllowList, NetworkLevel::On),
        (NetworkPolicy::Open, NetworkLevel::Open),
    ] {
        let (job, allocation) = holding(&[UNIX_SOCKETS], policy);
        let start = start_open(&job, &allocation);
        assert_eq!(start.run.unwrap().network, level, "{policy:?}");
    }
}

/// A native job that holds `local-mounts` has a run with `local_mounts` set, and one that
/// holds `unix-sockets` alone, or neither, has it clear; a job that holds both has both set.
/// It catches the capability left out of the run, which would deny the job its mounts, and a
/// run that may mount for a job that did not ask.
#[test]
fn a_native_job_with_local_mounts_has_a_run_that_may_mount() {
    let cases = [
        (vec![LOCAL_MOUNTS], (true, NetworkLevel::Off)),
        (vec![UNIX_SOCKETS], (false, NetworkLevel::LoopbackUnix)),
        (vec![], (false, NetworkLevel::Off)),
        (
            vec![LOCAL_MOUNTS, UNIX_SOCKETS],
            (true, NetworkLevel::LoopbackUnix),
        ),
    ];
    for (keys, (mounts, level)) in cases {
        let (job, allocation) = holding(&keys, NetworkPolicy::None);
        let run = start_open(&job, &allocation).run.unwrap();
        let seen = (run.local_mounts, run.network);
        assert_eq!(seen, (mounts, level), "{keys:?}");
    }
}

/// A job that does not run natively has no run, so the capabilities change nothing in its
/// start. It catches a container start that carries a run for a capability it holds.
#[test]
fn a_container_job_holding_the_capabilities_has_no_run() {
    let (mut job, allocation) = holding(&[LOCAL_MOUNTS, UNIX_SOCKETS], NetworkPolicy::None);
    job.spec.constraints.exec = Some(ExecMode::Container);
    let start = start_open(&job, &allocation);
    assert_eq!(start.run, None);
}
