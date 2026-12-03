//! The container user of a run's slot: a run's job runs as its slot's id, and is given its
//! directories, its scratch and its files as that id's host ids; a start is refused while
//! another run holds the user it would run as (a run in the books, an adopted one among
//! them, a create under way, or a removal under way, whose processes may still run as it).

use std::os::unix::fs::PermissionsExt as _;
use std::path::Path;
use std::sync::Arc;

use js_agent::crun::CrunRuntime;
use js_agent::lifecycle::{
    Created, FsPrepared, Removal, RunHandle, RunSpec, Runtime as _, RuntimeError, label,
};
use js_agent_wire::RunFile;
use serde_json::{Value, json};

use crate::node::{LONG, NoImages, Node, SUB_GID, SUB_UID, given};

/// The run `run_id` of `node` in the slot `slot`.
pub(crate) fn in_slot(node: &Node, run_id: &str, slot: u32) -> RunSpec {
    RunSpec {
        slot,
        ..node.spec(run_id)
    }
}

/// The job `run_id` of `node` in the slot `slot`, booked so that a restart adopts it.
pub(crate) fn job_in_slot(node: &Node, run_id: &str, slot: u32) -> RunSpec {
    let mut spec = node.job(run_id, 600_000);
    spec.slot = slot;
    spec.labels.insert(label::SLOT.to_owned(), slot.to_string());
    spec
}

/// The bundle of the lease `name`, as JSON.
pub(crate) fn bundle_of(node: &Node, name: &str) -> Value {
    let path = node.lease_of(name).join("bundle/config.json");
    let text = std::fs::read_to_string(&path).expect("the bundle");
    serde_json::from_str(&text).expect("json")
}

/// The failure of a start, as text.
fn refused(runtime: &mut CrunRuntime, spec: &RunSpec) -> String {
    runtime
        .create_and_start(spec)
        .expect_err("refused")
        .to_string()
}

/// Waits for the run `id` to end and removes it.
pub(crate) fn ended_and_removed(runtime: &mut CrunRuntime, id: &RunHandle) {
    runtime.wait_ended(id);
    runtime.remove(id).expect("removed");
}

/// The mode bits of `path`.
fn mode(path: &Path) -> u32 {
    std::fs::metadata(path).expect("there").permissions().mode() & 0o777
}

/// Proves the job of slot 6 runs as id 1006 (the bundle's `process.user`) and that what it
/// is given, its overlay directories, its home, its `/tmp`, its scratch directory and its
/// files, is given to host ids `sub_uid + 1006` and `sub_gid + 1006`, the files `0400` in a
/// `0500` directory. Catches a run given its places as slot 0's ids (`sub_uid + 1000`), which
/// every job of the node shared: a job could then open what another job is given.
#[test]
fn a_job_runs_as_its_slots_id_and_is_given_its_places_and_files_as_that_host_user() {
    let node = Node::new("user-slot");
    let (files_dir, root) = node.files_root();
    let mut settings = node.settings("/root");
    settings.files = Some(root.clone());
    let hooks = Node::hooks(LONG, LONG);
    let mut runtime = CrunRuntime::open_with(settings, Arc::new(NoImages), hooks).expect("opens");
    let file = RunFile {
        name: "token".to_owned(),
        contents: "secret".to_owned(),
    };
    let dir = root.write("u1-exit", &[file]).expect("files");
    let spec = RunSpec {
        files: Some(dir.clone()),
        ..in_slot(&node, "u1-exit", 6)
    };
    let before = given(&node.dir).len();
    let id = runtime.create_and_start(&spec).expect("started");
    let bundle = bundle_of(&node, &id.0);
    assert_eq!(bundle["process"]["user"], json!({"uid": 1006, "gid": 1006}));

    let ids = (SUB_UID + 1006, SUB_GID + 1006);
    let lease = node.lease_of(&id.0);
    let tmp = lease.with_file_name(format!(".tmp-{}", id.0));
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
        let owned = (path.clone(), ids.0, ids.1);
        assert!(
            given_here.contains(&owned),
            "{}: {given_here:?}",
            path.display()
        );
    }
    let files = given(&files_dir);
    assert_eq!(files.len(), 2, "{files:?}");
    assert!(
        files.contains(&(dir.join("token"), ids.0, ids.1)),
        "{files:?}"
    );
    assert!(files.contains(&(dir.clone(), ids.0, ids.1)), "{files:?}");
    assert_eq!(mode(&dir.join("token")), 0o400);
    assert_eq!(mode(&dir), 0o500);
    ended_and_removed(&mut runtime, &id);
    // Closed to its owner like the job's, it would stop the test directory's removal.
    std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700)).expect("mode");
}

/// Proves a start is refused, with nothing made, while a run in the books holds its slot's
/// user, names the slot, the id and the lease that holds it, and is made once that run is
/// removed; a start in another slot is made meanwhile; and a slot that has no user (4096,
/// past the last) is refused by name, its start and the assembly of its file system. Catches two runs of one slot made at once (one user
/// to each other) and a slot's user read as free while its run is still held.
#[test]
fn a_start_is_refused_while_a_run_in_the_books_holds_its_slots_user() {
    let node = Node::new("user-held");
    let mut runtime = node.open();
    let first = runtime
        .create_and_start(&in_slot(&node, "u1-exit", 2))
        .expect("started");
    let second = in_slot(&node, "u2-exit", 2);
    assert_eq!(
        refused(&mut runtime, &second),
        format!(
            "the container user of slot 2 (id 1002) is not free: the run of lease {} runs as it",
            first.0
        )
    );
    let second_lease = first.0.replace("u1-exit", "u2-exit");
    assert!(!node.lease_of(&second_lease).exists(), "nothing made");
    assert!(!node.sidecar(&second_lease).exists(), "nothing recorded");
    let other = runtime
        .create_and_start(&in_slot(&node, "u3-exit", 3))
        .expect("slot 3's user is free");
    ended_and_removed(&mut runtime, &first);
    let again = runtime
        .create_and_start(&second)
        .expect("free once the run that held it is removed");
    assert_eq!(
        bundle_of(&node, &again.0)["process"]["user"]["uid"],
        json!(1002)
    );
    ended_and_removed(&mut runtime, &again);
    ended_and_removed(&mut runtime, &other);
    let past = "slot 4096 has no container user: a node runs its jobs in slots 0 to 4095";
    assert_eq!(
        refused(&mut runtime, &in_slot(&node, "u4-exit", 4096)),
        past
    );
    let assembled = runtime.assemble_fs("u4-exit", 4096, 5000);
    assert_eq!(assembled, FsPrepared::Failed(RuntimeError::new(past)));
}

/// Asks the create of `run_id` until it is done (no ring is waited for: the create pool
/// rings, but this test asks without a lifecycle).
fn settled(runtime: &mut CrunRuntime, run_id: &str) -> RunHandle {
    loop {
        match runtime.poll_create(run_id) {
            Created::Done(done) => return done.expect("made"),
            Created::Pending => std::thread::yield_now(),
        }
    }
}

/// Proves a create under way (begun, its answer not yet taken by the worker) holds its
/// slot's user: a start in the same slot is refused at once, naming the lease being made,
/// and a start in another slot is begun. Catches a user checked against the books alone,
/// which a run being made is not in until its answer is taken.
#[test]
fn a_start_is_refused_while_a_create_under_way_holds_its_slots_user() {
    let node = Node::new("user-under-way");
    let mut runtime = node.open();
    assert_eq!(
        runtime.begin_create(&in_slot(&node, "u1-exit", 4)),
        Created::Pending
    );
    let why = match runtime.begin_create(&in_slot(&node, "u2-exit", 4)) {
        Created::Done(Err(why)) => why.to_string(),
        other => panic!("not refused: {other:?}"),
    };
    assert!(
        why.starts_with("the container user of slot 4 (id 1004) is not free: the run of lease ")
            && why.ends_with("-u1-exit runs as it"),
        "{why}"
    );
    assert_eq!(
        runtime.begin_create(&in_slot(&node, "u3-exit", 5)),
        Created::Pending
    );
    let first = settled(&mut runtime, "u1-exit");
    let other = settled(&mut runtime, "u3-exit");
    ended_and_removed(&mut runtime, &first);
    ended_and_removed(&mut runtime, &other);
}

/// Proves a run a restart adopts holds the user of its slot, its bundle's user whatever:
/// one an earlier release started in slot 5 (its bundle names id 1000, as that release ran
/// every job as slot 0's id) holds slot 5's and leaves slot 0's free, so the lifecycle's
/// starts in slot 0 are not refused while it runs; and its slot is free again once it is
/// removed. Catches an adopted run whose slot a new start is given meanwhile, and a node
/// whose slot 0 refuses every start until the runs of the earlier release have ended.
#[test]
fn an_adopted_run_holds_the_user_of_its_slot() {
    let node = Node::new("user-adopted");
    let mut runtime = node.open();
    let earlier = runtime
        .create_and_start(&job_in_slot(&node, "u1-exit", 5))
        .expect("started");
    runtime.wait_ended(&earlier);
    drop(runtime);
    // As the earlier release wrote it: slot 0's id, whatever the slot.
    let path = node.lease_of(&earlier.0).join("bundle/config.json");
    let mut bundle = bundle_of(&node, &earlier.0);
    bundle["process"]["user"] = json!({"uid": 1000, "gid": 1000});
    std::fs::write(&path, bundle.to_string()).expect("rewritten");

    let mut runtime = node.open();
    let listed = runtime.list_labelled().expect("lists");
    assert_eq!(listed.len(), 1, "the run is adopted");
    let five = in_slot(&node, "u2-exit", 5);
    assert_eq!(
        refused(&mut runtime, &five),
        format!(
            "the container user of slot 5 (id 1005) is not free: the run of lease {} runs as it",
            earlier.0
        )
    );
    let zero = runtime
        .create_and_start(&in_slot(&node, "u3-exit", 0))
        .expect("slot 0's user is free");
    ended_and_removed(&mut runtime, &zero);
    runtime.remove(&earlier).expect("removed");
    let five = runtime
        .create_and_start(&five)
        .expect("slot 5's user is free once the adopted run is removed");
    ended_and_removed(&mut runtime, &five);
}

/// Proves a removal under way (its `crun delete` held by a named pipe) holds its run's
/// user: a start in the run's slot is refused, naming the lease being taken apart, and is
/// made once the removal answered. Catches a slot's user given to a new job while the
/// processes of the run before it may still run as it.
#[test]
fn a_start_is_refused_while_a_removal_under_way_holds_its_slots_user() {
    let node = Node::new("user-removing");
    let mut runtime = node.open();
    let id = runtime
        .create_and_start(&in_slot(&node, "u1-delhold", 9))
        .expect("started");
    let pipe = node.dir.join(format!("release-{}", id.0));
    let made = std::process::Command::new("mkfifo").arg(&pipe).status();
    assert!(made.expect("mkfifo").success());
    runtime.wait_ended(&id);
    assert_eq!(runtime.removing(&id), Removal::Pending);
    let next = in_slot(&node, "u2-exit", 9);
    assert_eq!(
        refused(&mut runtime, &next),
        format!(
            "the container user of slot 9 (id 1009) is not free: the run of lease {} runs as it",
            id.0
        )
    );
    std::fs::write(&pipe, "go\n").expect("released");
    let done = loop {
        match runtime.removing(&id) {
            Removal::Pending => std::thread::yield_now(),
            done => break done,
        }
    };
    assert_eq!(done, Removal::Done(Ok(())));
    let next = runtime
        .create_and_start(&next)
        .expect("free once the removal answered");
    ended_and_removed(&mut runtime, &next);
}
