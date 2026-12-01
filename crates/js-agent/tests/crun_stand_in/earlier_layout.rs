//! A restart onto a unit whose cgroup moved (a changed `Slice=`): the runs the earlier agent
//! left (`KillMode=process`) are in the cgroups it made under its own unit's cgroup, which the
//! sidecars record, while the new agent names the leases' cgroups under its own. A recorded
//! cgroup of an earlier layout (a directory below the mount, named for the lease, in a
//! cgroup named `actions`) is adopted in place; any other cgroup that is not the one the
//! agent names is refused.

use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use js_agent::crun::{CrunRuntime, Reason};
use js_agent::lifecycle::{Runtime, Status, label};
use serde_json::{Value, json};

use crate::adopt::held;
use crate::node::{LONG, NoImages, Node};

/// The cgroup the leases' cgroups of the restarted agent are made in.
const NEW_ACTIONS: &str = "/new.slice/unit/actions";

/// What a refused cgroup is told as.
const NOT_THE_ONE: &str = "the cgroup is not the one this agent makes";

/// A runtime on `node` whose leases' cgroups are made in `NEW_ACTIONS`.
fn moved(node: &Node) -> CrunRuntime {
    std::fs::create_dir_all(node.cgroups.join(NEW_ACTIONS.trim_start_matches('/')))
        .expect("the new unit's cgroup");
    let mut settings = node.settings("/root");
    settings.cgroups.actions = NEW_ACTIONS.to_owned();
    CrunRuntime::open_with(settings, Arc::new(NoImages), Node::hooks(LONG, LONG)).expect("opens")
}

/// Makes the sidecar of the lease `name` record the cgroup `path`.
fn record_cgroup(node: &Node, name: &str, path: &Path) {
    let file = node.sidecar(name);
    let text = std::fs::read_to_string(&file).expect("the sidecar");
    let mut json: Value = serde_json::from_str(&text).expect("json");
    json["cgroup"] = json!(path);
    std::fs::write(&file, json.to_string()).expect("write the sidecar");
}

/// Moves the cgroup of the lease `name` to `<mount>/<parent>/<name>`, as the earlier unit's
/// tree holds it, makes the sidecar record it there, and returns it.
fn move_to_earlier(node: &Node, name: &str, parent: &str) -> PathBuf {
    let to = node.cgroups.join(parent).join(name);
    std::fs::create_dir_all(to.parent().expect("a parent")).expect("the earlier tree");
    std::fs::rename(node.cgroup_of(name), &to).expect("move the cgroup");
    record_cgroup(node, name, &to);
    to
}

/// Leaves the cgroup `dir` as a real cgroup is when it is removed: the files of a cgroup go
/// with its directory, which only has cgroups below it. The stand-in `crun` clears the files of
/// the lease cgroup it names, and a cgroup of an earlier layout is not that one. `cgroup.kill`
/// is made a directory, so that the write of a kill (which would make a file) fails and leaves
/// nothing behind.
fn as_removed_cgroup_is(dir: &Path) {
    for entry in std::fs::read_dir(dir).expect("list the cgroup") {
        let path = entry.expect("an entry").path();
        if path.is_dir() {
            as_removed_cgroup_is(&path);
        } else {
            std::fs::remove_file(&path).expect("remove a cgroup file");
        }
    }
    std::fs::create_dir_all(dir.join("cgroup.kill")).expect("a kill file that cannot be written");
}

/// Proves a run whose sidecar records its cgroup under the unit's earlier cgroup is adopted
/// by a runtime whose leases' cgroups are made elsewhere, and is held in the cgroup it is in:
/// it is listed running, nothing is made at the path the new runtime would name, and once it
/// is stopped and removed the earlier cgroup is gone. Catches a restart onto a moved unit
/// that tears down every run the earlier agent left, and an adopted run that is removed from
/// a cgroup it is not in.
#[test]
fn a_run_in_the_cgroup_of_an_earlier_layout_is_adopted_there() {
    let node = Node::new("earlier-layout-adopt");
    let mut first = node.open();
    let id = held(&node, &mut first, "r1-hold");
    let old = move_to_earlier(&node, &id.0, "old.slice/unit/actions");
    drop(first);

    let mut second = moved(&node);
    let report = second.swept().clone();
    assert_eq!(report.adopted, ["r1-hold"], "{report:?}");
    assert!(
        report.removed.is_empty() && report.failed.is_empty(),
        "{report:?}"
    );
    let derived = node.cgroups.join(NEW_ACTIONS.trim_start_matches('/'));
    assert!(!derived.join(&id.0).exists());
    assert!(old.is_dir());
    assert_eq!(second.poll(&id), Ok(Status::Running));
    as_removed_cgroup_is(&old);
    second.stop(&id, LONG).expect("stopped");
    second.remove(&id).expect("removed");
    assert!(!old.exists(), "the earlier cgroup is removed");
    assert!(!node.lease_of(&id.0).exists());
}

/// Proves a recorded cgroup that is not a lease cgroup of an earlier layout is still refused
/// with the text a path the agent does not make has: a cgroup of the right name in a cgroup
/// not named `actions`, one outside the mount, one named for another lease, a link, one that
/// is gone, one reached through `..`, and the mount itself. Catches an acceptance of an
/// earlier layout that takes any path, and so adopts a run into a cgroup that is not its own.
#[test]
fn a_recorded_cgroup_that_is_not_a_lease_cgroup_of_an_earlier_layout_is_refused() {
    type Record = fn(&Node, &str) -> PathBuf;
    let node = Node::new("earlier-layout-other-paths");
    let cases: [(&str, Record); 7] = [
        ("a-parent-hold", |node, name| {
            let dir = node.cgroups.join("old.slice/other").join(name);
            std::fs::create_dir_all(&dir).expect("a cgroup");
            dir
        }),
        ("b-outside-hold", |node, name| {
            let dir = node.dir.join("outside/actions").join(name);
            std::fs::create_dir_all(&dir).expect("a cgroup");
            dir
        }),
        ("c-leaf-hold", |node, _| {
            let dir = node.cgroups.join("old.slice/actions/js-x-another");
            std::fs::create_dir_all(&dir).expect("a cgroup");
            dir
        }),
        ("d-link-hold", |node, name| {
            let real = node.cgroups.join("old.slice/real");
            let link = node.cgroups.join("old.slice/actions").join(name);
            std::fs::create_dir_all(&real).expect("a cgroup");
            std::fs::create_dir_all(link.parent().expect("a parent")).expect("a parent");
            symlink(&real, &link).expect("a link");
            link
        }),
        ("e-gone-hold", |node, name| {
            node.cgroups.join("old.slice/actions").join(name)
        }),
        ("f-dots-hold", |node, name| {
            let dir = node.cgroups.join("old.slice/actions").join(name);
            std::fs::create_dir_all(&dir).expect("a cgroup");
            node.cgroups.join("old.slice/actions/../actions").join(name)
        }),
        ("g-mount-hold", |node, _| node.cgroups.clone()),
    ];
    let mut first = node.open();
    let mut names = Vec::new();
    for (run, record) in &cases {
        let id = held(&node, &mut first, run);
        let path = record(&node, &id.0);
        record_cgroup(&node, &id.0, &path);
        names.push(id.0);
    }
    drop(first);

    let second = moved(&node);
    let report = second.swept().clone();
    assert!(
        report.adopted.is_empty() && report.failed.is_empty(),
        "{report:?}"
    );
    assert_eq!(report.removed.len(), cases.len(), "{report:?}");
    for (run, _) in &cases {
        let lease = report.removed.iter().find(|lease| lease.run_id == *run);
        let lease = lease.unwrap_or_else(|| panic!("{run} was not removed: {report:?}"));
        assert_eq!(lease.reason, Reason::Inconsistent(NOT_THE_ONE.to_owned()));
    }
    for name in &names {
        assert!(!node.lease_of(name).exists(), "{name}");
        assert!(!node.sidecar(name).exists(), "{name}");
    }
}

/// Proves a lease of an earlier layout that is refused for another reason (a label that
/// disagrees with its record) is torn down in the cgroup it is in: the earlier cgroup is ended
/// and removed with the lease. Catches a teardown that acts only on the path the new runtime
/// names, which leaves the earlier cgroup, and the processes in it, behind.
#[test]
fn a_refused_lease_of_an_earlier_layout_has_its_own_cgroup_removed() {
    let node = Node::new("earlier-layout-teardown");
    let mut first = node.open();
    let id = held(&node, &mut first, "r1-hold");
    let old = move_to_earlier(&node, &id.0, "old.slice/unit/actions");
    let file = node.sidecar(&id.0);
    let text = std::fs::read_to_string(&file).expect("the sidecar");
    let mut json: Value = serde_json::from_str(&text).expect("json");
    json["labels"][label::SLOT] = json!("9");
    std::fs::write(&file, json.to_string()).expect("write the sidecar");
    drop(first);
    assert!(old.is_dir());
    as_removed_cgroup_is(&old);

    let second = moved(&node);
    let report = second.swept().clone();
    assert!(report.adopted.is_empty(), "{report:?}");
    assert_eq!(report.removed.len(), 1, "{report:?}");
    assert!(
        matches!(&report.removed[0].reason, Reason::Inconsistent(why) if why.contains("disagrees")),
        "{report:?}"
    );
    assert!(!old.exists(), "the earlier cgroup is removed");
    assert!(!node.lease_of(&id.0).exists());
}
