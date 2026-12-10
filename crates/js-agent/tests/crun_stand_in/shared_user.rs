//! The container user of a run's job: the job of every slot runs as container id 1000, the
//! host ids `sub_uid + 1000` and `sub_gid + 1000`, which are the `fs.owner` of `tierstore fs`,
//! so a job of any slot can write where that one user may. A start is not refused for another
//! run's user: every slot shares the one id, and jobs are kept apart by their mounts. An agent
//! that follows a release which ran the job of slot `s` as `1000 + s` adopts and removes the
//! runs that release left. (That a put directory only id 1000 can search is mounted for a job
//! of slot 3 is the layered runtime's test.)

use js_agent::crun::CrunRuntime;
use js_agent::lifecycle::{RunHandle, RunSpec, Runtime as _, label};
use serde_json::{Value, json};

use crate::node::{Node, SUB_GID, SUB_UID, given};

/// The host ids of every job: container id 1000's in the job user's ranges.
const SHARED: (u32, u32) = (SUB_UID + 1000, SUB_GID + 1000);

/// The run `run_id` of `node` in the slot `slot`.
fn in_slot(node: &Node, run_id: &str, slot: u32) -> RunSpec {
    RunSpec {
        slot,
        ..node.spec(run_id)
    }
}

/// The job `run_id` of `node` in the slot `slot`, booked so that a restart adopts it.
fn job_in_slot(node: &Node, run_id: &str, slot: u32) -> RunSpec {
    let mut spec = node.job(run_id, 600_000);
    spec.slot = slot;
    spec.labels.insert(label::SLOT.to_owned(), slot.to_string());
    spec
}

/// The bundle of the lease `name`, as JSON.
fn bundle_of(node: &Node, name: &str) -> Value {
    let path = node.lease_of(name).join("bundle/config.json");
    let text = std::fs::read_to_string(&path).expect("the bundle");
    serde_json::from_str(&text).expect("json")
}

/// The container user of the bundle of the lease `name`.
fn user_of(node: &Node, name: &str) -> Value {
    bundle_of(node, name)["process"]["user"].clone()
}

/// Sets the container user of the bundle of the lease `name` to `id`, as a release that ran
/// the job of slot `s` as `1000 + s` wrote it.
fn as_a_release_of_slot_users_wrote_it(node: &Node, name: &str, id: u32) {
    let mut config = bundle_of(node, name);
    config["process"]["user"] = json!({"uid": id, "gid": id});
    let path = node.lease_of(name).join("bundle/config.json");
    let text = serde_json::to_string(&config).expect("json");
    std::fs::write(&path, text).expect("the bundle");
}

/// Waits for the run `id` to end and removes it.
fn ended_and_removed(runtime: &mut CrunRuntime, id: &RunHandle) {
    runtime.wait_ended(id);
    runtime.remove(id).expect("removed");
}

/// Proves that the runtime says the ids a container job's writes have on the host: the job
/// user's subordinate ids plus container id 1000, which a VM's outputs are written with.
/// Catches a VM run's outputs written as another user than a container job's, which could not
/// then be read or replaced by the next job.
#[test]
fn the_runtime_gives_the_host_ids_of_a_container_jobs_writes() {
    let node = Node::new("shared-ids");
    let runtime = node.open();
    assert_eq!(runtime.container_ids(), Some(SHARED));
}

/// Proves that the job of slot 3 runs as container id 1000 (the bundle's `process.user`) and
/// is given its overlay directories, its home, its `/tmp` and its scratch directory as host
/// ids `sub_uid + 1000` and `sub_gid + 1000`, nothing as `sub_uid + 1003`; and that a start in
/// slot 0 is made while that run stands, as id 1000 too. Catches a slot's job run as
/// `1000 + slot` (it cannot write into a put directory of `tierstore fs`, whose owner is
/// container id 1000's ids), and a start refused while another run holds the user it would
/// run as when every slot shares one id (a node would run one job at a time).
#[test]
fn the_job_of_slot_3_runs_as_id_1000_beside_a_job_of_slot_0() {
    let node = Node::new("shared-slots");
    let mut runtime = node.open();
    let before = given(&node.dir).len();
    let spec = in_slot(&node, "s1-exit", 3);
    let three = runtime.create_and_start(&spec).expect("started");
    assert_eq!(user_of(&node, &three.0), json!({"uid": 1000, "gid": 1000}));
    let lease = node.lease_of(&three.0);
    let tmp = lease.with_file_name(format!(".tmp-{}", three.0));
    let given_here = given(&node.dir)[before..].to_vec();
    for path in [
        lease.join("root"),
        lease.join("upper"),
        lease.join("work"),
        lease.join("rw/home"),
        tmp.join("tmp"),
        tmp.join("var-tmp"),
        spec.scratch.clone(),
    ] {
        let owned = (path.clone(), SHARED.0, SHARED.1);
        assert!(
            given_here.contains(&owned),
            "{}: {given_here:?}",
            path.display()
        );
    }
    let slot_3 = (SUB_UID + 1003, SUB_GID + 1003);
    assert!(
        !given_here
            .iter()
            .any(|(_, uid, gid)| (*uid, *gid) == slot_3),
        "nothing as slot 3's ids: {given_here:?}"
    );
    let zero = runtime
        .create_and_start(&in_slot(&node, "s2-exit", 0))
        .expect("slot 0 starts beside slot 3");
    assert_eq!(user_of(&node, &zero.0), json!({"uid": 1000, "gid": 1000}));
    ended_and_removed(&mut runtime, &three);
    ended_and_removed(&mut runtime, &zero);
}

/// Proves that an agent over the runs of a release that ran the job of slot `s` as
/// `1000 + s` (slot 3's job as 1003, slot 5's as 1005, as that release wrote their bundles)
/// adopts both, leaves their bundles as they were, makes starts in slot 0 and in slot 7
/// beside them (each as id 1000, which neither adopted run runs as), and removes the adopted
/// runs, their leases and their sidecars. Catches an upgraded agent that refuses a start
/// beside a run it adopted, runs a new job as an adopted run's id, or cannot take an adopted
/// run apart.
#[test]
fn the_runs_of_a_release_that_gave_each_slot_its_own_id_are_adopted_and_removed() {
    let node = Node::new("shared-upgrade");
    let mut earlier = node.open();
    let three = earlier
        .create_and_start(&job_in_slot(&node, "s1-exit", 3))
        .expect("started");
    let five = earlier
        .create_and_start(&job_in_slot(&node, "s2-exit", 5))
        .expect("started");
    earlier.wait_ended(&three);
    earlier.wait_ended(&five);
    drop(earlier);
    as_a_release_of_slot_users_wrote_it(&node, &three.0, 1003);
    as_a_release_of_slot_users_wrote_it(&node, &five.0, 1005);

    let mut runtime = node.open();
    let adopted = runtime.list_labelled().expect("lists");
    assert_eq!(adopted.len(), 2, "both runs are adopted: {adopted:?}");
    for (id, uid) in [(&three, 1003), (&five, 1005)] {
        let user = json!({"uid": uid, "gid": uid});
        assert_eq!(user_of(&node, &id.0), user, "{}", id.0);
    }
    let zero = runtime
        .create_and_start(&in_slot(&node, "s3-exit", 0))
        .expect("slot 0 starts beside the adopted runs");
    let seven = runtime
        .create_and_start(&in_slot(&node, "s4-exit", 7))
        .expect("slot 7 starts beside the adopted runs");
    for id in [&zero, &seven] {
        let user = json!({"uid": 1000, "gid": 1000});
        assert_eq!(user_of(&node, &id.0), user, "{}", id.0);
    }
    for id in [&three, &five] {
        runtime.remove(id).expect("an adopted run is removed");
        assert!(!node.lease_of(&id.0).exists(), "{}", id.0);
        assert!(!node.sidecar(&id.0).exists(), "{}", id.0);
    }
    ended_and_removed(&mut runtime, &zero);
    ended_and_removed(&mut runtime, &seven);
    assert!(runtime.list_labelled().expect("lists").is_empty());
}
