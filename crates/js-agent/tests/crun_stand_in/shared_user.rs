//! The container user of a run's job on a runtime opened as the agent opens it by default:
//! every slot's job runs as container id 1000, the host ids `sub_uid + 1000` and
//! `sub_gid + 1000`, which are the `fs.owner` of `tierstore fs`, so a job of any slot can
//! search and write into a put directory. A start is not refused for another run's user: every
//! slot shares the one id.

use std::sync::{Arc, Mutex};

use js_agent::lifecycle::{FsPrepared, JobFs, Runtime as _};
use js_agent_wire::{JobMount, MountMode, MountSource, Propagation};
use serde_json::json;

use crate::layered::{self, Calls, Noted, Paths};
use crate::node::{Node, SUB_GID, SUB_UID, given};
use crate::users::{bundle_of, ended_and_removed, in_slot, job_in_slot};

/// Slot 0's host ids: the ids of every job of a runtime opened by default.
const SHARED: (u32, u32) = (SUB_UID + 1000, SUB_GID + 1000);

/// The layers of [`layered::job_fs`] and a read-write mount of the directory `data/put` at
/// `/out`, as a kbf job binds its put directory of `tierstore fs`.
fn put_fs(node: &Node) -> JobFs {
    let put = node.dir.join("data/put");
    std::fs::create_dir_all(&put).expect("the put directory");
    JobFs {
        layers: layered::job_fs(node).layers,
        mounts: vec![JobMount {
            source: MountSource::HostPath {
                path: put.display().to_string(),
            },
            target: "/out".to_owned(),
            mode: MountMode::ReadWrite,
            sub_path: None,
            no_exec: false,
            propagation: Propagation::Private,
        }],
    }
}

/// The reads of host paths whose searches pass for slot 0's host ids alone, as a put
/// directory (`0700`, owned by `fs.owner`) answers them, and the record of the ids each
/// search and handover named.
fn searchable_by_slot_0() -> (Paths, Arc<Mutex<Vec<Noted>>>) {
    let mut paths = Paths::default();
    paths.searchable_only_by = Some(SHARED);
    let ids = Arc::clone(&paths.ids);
    (paths, ids)
}

/// The ids the calls `call` (`search` or `give`) of `ids` named, in order.
fn named(ids: &Mutex<Vec<Noted>>, call: &str) -> Vec<(u32, u32)> {
    let ids = ids.lock().expect("ids");
    let made = ids.iter().filter(|(made, _)| *made == call);
    made.map(|(_, as_ids)| *as_ids).collect()
}

/// Proves that on a runtime opened by default the job of slot 3 runs as container id 1000
/// (the bundle's `process.user`) and is given its overlay directories, its home, its `/tmp`
/// and its scratch directory as host ids `sub_uid + 1000` and `sub_gid + 1000`, nothing as
/// slot 3's own; and that a start in slot 0 is made while that run stands, as id 1000 too.
/// Catches a slot's job run as `1000 + slot` by default (it cannot write into a put directory
/// of `tierstore fs`, whose owner is slot 0's ids), and the hold of a slot's user left on when
/// every slot shares one id (every start beside a running job would be refused, and a node
/// would run one job at a time).
#[test]
fn by_default_the_job_of_slot_3_runs_as_id_1000_beside_a_job_of_slot_0() {
    let node = Node::new("shared-slots");
    let mut runtime = node.open_by_default();
    let before = given(&node.dir).len();
    let spec = in_slot(&node, "s1-exit", 3);
    let three = runtime.create_and_start(&spec).expect("started");
    let user = bundle_of(&node, &three.0)["process"]["user"].clone();
    assert_eq!(user, json!({"uid": 1000, "gid": 1000}));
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
    let user = bundle_of(&node, &zero.0)["process"]["user"].clone();
    assert_eq!(user, json!({"uid": 1000, "gid": 1000}));
    ended_and_removed(&mut runtime, &three);
    ended_and_removed(&mut runtime, &zero);
}

/// Proves that on a runtime opened by default a run of slot 3 whose mount at `/out` is a put
/// directory only `sub_uid + 1000` can search (as `tierstore fs` presents it to every caller
/// but its `fs.owner`) is assembled: its source is searched as `sub_uid + 1000` and
/// `sub_gid + 1000` and as no other ids, the root's writable layer is given to them, and the
/// run is made, its job as id 1000, with `/out` bound. Catches the start refused
/// `input-unavailable` ("the job cannot reach the source of /out: Permission denied"), as
/// every kbf job outside slot 0 was while each slot's job ran as an id of its own.
#[test]
fn by_default_a_put_directory_only_slot_0s_ids_can_search_is_mounted_for_slot_3() {
    let node = Node::new("shared-put");
    let calls = Arc::new(Calls::default());
    let (paths, ids) = searchable_by_slot_0();
    let base = node.settings_by_default("/root");
    let mut runtime = layered::open(layered::settings_over(base, &node, &calls, paths));
    let spec = in_slot(&node, "s1-exit", 3);
    let prepared = layered::prepare(&mut runtime, &spec, &put_fs(&node));
    assert_eq!(prepared, FsPrepared::Ready);
    assert_eq!(named(&ids, "search"), [SHARED]);
    let given = named(&ids, "give");
    assert!(
        given.contains(&SHARED),
        "the root's writable layer: {given:?}"
    );
    let id = runtime.create_and_start(&spec).expect("started");
    let config = layered::bundle(&node, &id);
    assert_eq!(config["process"]["user"], json!({"uid": 1000, "gid": 1000}));
    let bound = config["mounts"].as_array().expect("mounts");
    assert!(
        bound.iter().any(|mount| mount["destination"] == "/out"),
        "{config}"
    );
    ended_and_removed(&mut runtime, &id);
}

/// Proves that an agent opened by default over the runs of one that gave each slot's job an
/// id of its own (a release before the default: slot 3's job as 1003, slot 5's as 1005)
/// adopts both, leaves their bundles as they were, makes starts in slot 0 and in slot 7
/// beside them (each as id 1000, which neither adopted run runs as), and removes the adopted
/// runs, their leases and their sidecars. Catches an upgraded agent that refuses a start
/// beside a run it adopted, runs a new job as an adopted run's id, or cannot take an adopted
/// run apart.
#[test]
fn by_default_the_runs_of_an_agent_that_gave_each_slot_its_own_id_are_adopted_and_removed() {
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

    let mut runtime = node.open_by_default();
    let adopted = runtime.list_labelled().expect("lists");
    assert_eq!(adopted.len(), 2, "both runs are adopted: {adopted:?}");
    for (id, uid) in [(&three, 1003), (&five, 1005)] {
        let user = bundle_of(&node, &id.0)["process"]["user"].clone();
        assert_eq!(user, json!({"uid": uid, "gid": uid}), "{}", id.0);
    }
    let zero = runtime
        .create_and_start(&in_slot(&node, "s3-exit", 0))
        .expect("slot 0 starts beside the adopted runs");
    let seven = runtime
        .create_and_start(&in_slot(&node, "s4-exit", 7))
        .expect("slot 7 starts beside the adopted runs");
    for id in [&zero, &seven] {
        let user = bundle_of(&node, &id.0)["process"]["user"].clone();
        assert_eq!(user, json!({"uid": 1000, "gid": 1000}), "{}", id.0);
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
