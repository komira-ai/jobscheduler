//! The limits a job's process starts with, as its bundle states them, read from the daemon's own
//! hard limits: each test gives the backend a stand-in for `getrlimit`, the limits of an agent
//! started one way or another, and reads the `process.rlimits` of the `config.json` it writes.

use std::path::Path;
use std::sync::Arc;

use rustix::process::{Resource, Rlimit};
use serde_json::{Value, json};

use super::Oci;
use super::tests::{NoImages, config, scratch};
use crate::container::{ContainerLimits, NPROC_HIGH};

/// The limit `soft` and `hard`, as `getrlimit` reports it (`None` for no limit).
fn limit(soft: Option<u64>, hard: Option<u64>) -> Rlimit {
    Rlimit {
        current: soft,
        maximum: hard,
    }
}

/// An agent its package started: the unit's `LimitNOFILE=1048576` (soft and hard), and a
/// process limit below [`NPROC_HIGH`]. A bundle is written after both are read.
fn packaged(resource: Resource) -> Rlimit {
    let both = if resource == Resource::Nofile {
        1_048_576
    } else {
        1_029_574
    };
    limit(Some(both), Some(both))
}

/// An agent whose unit sets no `LimitNOFILE=`: systemd's default for a service, 1024 soft and
/// 524288 hard, and no process limit.
fn os_default(resource: Resource) -> Rlimit {
    if resource == Resource::Nofile {
        limit(Some(1024), Some(524_288))
    } else {
        limit(None, None)
    }
}

/// An agent with no limit at all (which the kernel never reports for open files: it refuses a
/// hard limit above `fs.nr_open`).
fn unlimited(_: Resource) -> Rlimit {
    limit(None, None)
}

/// The `process.rlimits` of the bundle that a backend reading its own limits with `getrlimit`
/// writes for a job whose limits are `limits`, in `dir`.
async fn rlimits(
    dir: &Path,
    getrlimit: fn(Resource) -> Rlimit,
    limits: ContainerLimits,
) -> Vec<Value> {
    let daemon = (
        rustix::process::getuid().as_raw(),
        rustix::process::getgid().as_raw(),
    );
    let oci = Oci::on_with(
        &config(dir, true),
        Arc::new(NoImages),
        &dir.join("scratch"),
        "/actions",
        "x86_64",
        daemon,
        getrlimit,
    )
    .expect("started");
    let mut spec = crate::container::tests::spec();
    spec.dir = dir.join("lease");
    spec.limits = limits;
    oci.create(&spec).await.expect("bundle");
    let config: Value =
        serde_json::from_slice(&std::fs::read(spec.dir.join("bundle/config.json")).expect("read"))
            .expect("json");
    config["process"]["rlimits"]
        .as_array()
        .expect("rlimits")
        .clone()
}

/// The entry of `kind` (`RLIMIT_NOFILE`, `RLIMIT_NPROC`) in `rlimits`.
fn of<'a>(rlimits: &'a [Value], kind: &str) -> &'a Value {
    rlimits
        .iter()
        .find(|r| r["type"] == kind)
        .unwrap_or_else(|| panic!("no {kind} in {rlimits:?}"))
}

/// Proves that a job's process starts with `RLIMIT_NOFILE`, soft and hard, equal to the agent's
/// own hard limit, whatever that is: 1,048,576 for an agent its package started, and 524,288
/// (not its soft 1024) for one whose unit sets none. Catches a fixed limit that is not the
/// agent's (the 65,536 every job got before), and the agent's soft limit taken for the job's.
#[tokio::test]
async fn a_job_starts_with_the_agents_hard_open_file_limit() {
    let dir = scratch("rlimit-nofile");
    for (name, getrlimit, want) in [
        (
            "packaged",
            packaged as fn(Resource) -> Rlimit,
            1_048_576_u64,
        ),
        ("os-default", os_default, 524_288),
    ] {
        let rlimits = rlimits(&dir.join(name), getrlimit, ContainerLimits::DEFAULT).await;
        assert_eq!(
            of(&rlimits, "RLIMIT_NOFILE"),
            &json!({"type": "RLIMIT_NOFILE", "soft": want, "hard": want}),
            "{name}"
        );
    }
}

/// Proves that an agent reporting no open-file limit gives its jobs the kernel's largest
/// `fs.nr_open` (2,147,483,584 on a 64-bit machine), never "unlimited", which `setrlimit`
/// refuses for open files. Catches the agent's "no limit" written into the bundle as is.
#[tokio::test]
async fn an_agent_with_no_open_file_limit_gives_the_kernels_largest() {
    let dir = scratch("rlimit-nofile-unlimited");
    let rlimits = rlimits(&dir, unlimited, ContainerLimits::DEFAULT).await;
    assert_eq!(
        of(&rlimits, "RLIMIT_NOFILE"),
        &json!({"type": "RLIMIT_NOFILE", "soft": 2_147_483_584_u64, "hard": 2_147_483_584_u64})
    );
}

/// Proves that a caller that sets an open-file limit below the agent's keeps it: the agent's
/// hard limit is a ceiling, not a value put in its place. Catches a job's own lower limit
/// replaced by the agent's.
#[tokio::test]
async fn a_lower_open_file_limit_the_caller_sets_is_kept() {
    let dir = scratch("rlimit-nofile-lower");
    let limits = ContainerLimits {
        nofile: 4096,
        ..ContainerLimits::DEFAULT
    };
    let rlimits = rlimits(&dir, packaged, limits).await;
    assert_eq!(
        of(&rlimits, "RLIMIT_NOFILE"),
        &json!({"type": "RLIMIT_NOFILE", "soft": 4096, "hard": 4096})
    );
}

/// Proves that the process limit is read the same way: cut to the agent's hard limit when that
/// is lower than [`NPROC_HIGH`], and left at [`NPROC_HIGH`] when the agent has none. Catches the
/// process limit read from somewhere other than the backend's own reading.
#[tokio::test]
async fn the_process_limit_is_cut_to_the_agents_hard_limit() {
    let dir = scratch("rlimit-nproc");
    for (name, getrlimit, want) in [
        (
            "packaged",
            packaged as fn(Resource) -> Rlimit,
            1_029_574_u64,
        ),
        ("unlimited", unlimited, NPROC_HIGH),
    ] {
        let rlimits = rlimits(&dir.join(name), getrlimit, ContainerLimits::DEFAULT).await;
        assert_eq!(
            of(&rlimits, "RLIMIT_NPROC"),
            &json!({"type": "RLIMIT_NPROC", "soft": want, "hard": want}),
            "{name}"
        );
    }
}
