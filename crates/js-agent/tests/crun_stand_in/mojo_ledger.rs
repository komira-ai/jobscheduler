//! A Rust agent that starts over the lease a Mojo agent left: the sidecar the Mojo writer
//! makes (`tests/fixtures/crun_ledger/mojo-running.json`, the bytes its own test checks) with
//! the lease's directory, cgroup, scratch directory and exit record it names, is adopted.
//! The other direction is the Mojo test `test_a_ledger_written_by_the_rust_agent_is_adopted`
//! of `src/js_agent_crun/tests/test_adopt_fixtures.mojo`.
//!
//! The run's supervisor is not a process, so the run is adopted from its exit record; the
//! record is the fixture the supervisor's own tests read.

use std::sync::Arc;

use js_agent::crun::CrunRuntime;
use js_agent::lifecycle::{Exit, RunHandle, Runtime, Status};
use js_agent_wire::LogTail;

use crate::node::{LONG, NoImages, Node};

/// The literal the fixtures write in place of the root of a scratch directory.
const ROOT: &str = "@ROOT@";

/// The name of the lease of the fixture's run `m1`, of the agent `agent-a`.
const LEASE: &str = "js-9c3f6a8a5ba885b0-m1";

/// The sidecar of the Mojo agent's run `m1`.
const MOJO_RUNNING: &str = include_str!("../fixtures/crun_ledger/mojo-running.json");

/// The record a supervisor leaves when its run exits with 7 having written `out\n` and `err\n`.
const EXITED: &str = include_str!("../../../js-supervise/tests/fixtures/exited.json");

/// Proves a Rust agent takes over a lease the Mojo agent wrote: the run `m1` of the fixture (no
/// disk, no GPU, a 40-bit memory, the largest pid, a label with JSON's escapes) is adopted by
/// an agent `agent-a` whose layout is the fixture's (leases beside the runs, the leases'
/// cgroups in `/js.slice/actions`), listed with no running time, and reports the exit code and
/// the log tails of its exit record. Catches a sidecar a Mojo agent writes that the Rust
/// reader refuses or reads as another entry, and a path or label of the Mojo layout the
/// Rust checks do not agree with.
#[test]
fn the_rust_agent_adopts_a_lease_the_mojo_agent_wrote() {
    let node = Node::new("mojo-ledger");
    let root = node.dir.display().to_string();
    let lease_dir = node.dir.join("runs").join(format!(".lease-{LEASE}"));
    let actions = node.cgroups.join("js.slice/actions");
    for dir in [
        node.dir.join("runs").join("m1"),
        lease_dir.clone(),
        actions.join(LEASE),
    ] {
        std::fs::create_dir_all(dir).expect("a directory of the lease");
    }
    // The files the runtime gives to the job user exist in the cgroup directory it makes leases in.
    for file in ["cgroup.procs", "cgroup.threads", "cgroup.subtree_control"] {
        std::fs::write(actions.join(file), b"").expect("a cgroup file");
    }
    std::fs::create_dir_all(node.scratch.join("oci-labels")).expect("the ledger");
    std::fs::write(node.sidecar(LEASE), MOJO_RUNNING.replace(ROOT, &root)).expect("the sidecar");
    std::fs::write(lease_dir.join("exit.json"), EXITED).expect("the exit record");

    let mut settings = node.settings("/root");
    settings.host_id = "agent-a".to_owned();
    settings.oci.leases_in = Some(node.dir.join("runs"));
    settings.cgroups.actions = "/js.slice/actions".to_owned();
    let mut runtime =
        CrunRuntime::open_with(settings, Arc::new(NoImages), Node::hooks(LONG, LONG))
            .expect("opens");

    assert_eq!(runtime.swept().adopted, ["m1"], "{:?}", runtime.swept());
    assert!(runtime.swept().removed.is_empty(), "{:?}", runtime.swept());
    assert!(runtime.swept().failed.is_empty(), "{:?}", runtime.swept());
    let found = runtime.list_labelled().expect("lists");
    assert_eq!(found.len(), 1);
    assert_eq!(found[0].id, RunHandle(LEASE.to_owned()));
    assert_eq!(found[0].running_ms, 0);
    let id = &found[0].id;
    let want = Exit {
        code: 7,
        oom_killed: false,
    };
    assert_eq!(runtime.poll(id), Ok(Status::Exited(want)));
    let tail = runtime.log_tail(id).expect("the tail").expect("a tail");
    let LogTail { stdout, stderr, .. } = tail;
    assert_eq!(stdout, "out\n");
    assert_eq!(stderr, "err\n");
}
