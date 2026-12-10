//! [`VmRuntime`]'s mounts alone: a start's host paths opened beneath the agent's roots, the
//! disks the VM is booted with, what a refused or lost lookup says, and what a host that gives
//! no mounts answers. The driver is the recording fake and the host directories are scripted.

use std::path::PathBuf;
use std::sync::Arc;

use js_agent::lifecycle::{FsPrepared, Runtime};
use js_agent::vm::{DirFault, LOOKUP_MS, VmRuntime};
use js_agent_wire::{JobMount, MountMode, refusal};
use js_vm_lease::fake::{Call, FakeDriver};
use js_vm_lease::{Step, VmMount, VmMountMode};

use super::mount_rig::{FakeDirs, fs_of, mount, platform, provided, roots_in, settled};
use super::{ended, spec, vm};
use crate::support::Scratch;

/// A runtime over `driver` on a host whose VMs take mounts beneath the roots of `dir`, whose
/// host paths `dirs` opens.
fn runtime(dir: &Scratch, driver: &Arc<FakeDriver>, dirs: &Arc<FakeDirs>) -> VmRuntime {
    let platform = platform(&roots_in(dir));
    VmRuntime::with_host_dirs(driver.clone(), platform, dirs.clone())
}

/// The path `rest` below the root `name` of `dir`, as a start names it.
fn at(dir: &Scratch, name: &str, rest: &str) -> String {
    format!("{}/{rest}", dir.path(name).display())
}

/// The mounts the run `run_id`'s VM was booted with.
fn booted_with(driver: &FakeDriver, run_id: &str) -> Vec<VmMount> {
    driver.wait_for(&vm(run_id), Step::Boot);
    let booted = driver.calls().into_iter().find_map(|call| match call {
        Call::Boot(_, _, _, mounts) => Some(mounts),
        _ => None,
    });
    booted.unwrap()
}

/// Asserts that a start's mounts, looked up beneath their roots, boot the VM as its mount list
/// in the start's order: each mount's index is its place, a read-only one carries its resolved
/// directory (the `sub_path` beneath it) and `no_exec`, the read-write one carries none; and
/// that each host path is opened once by its root as the agent was given it. Catches a mount
/// list in another order (the guest binds by index), a read-write mount that carries a host
/// directory into the guest, and a `sub_path` lost.
#[test]
fn a_starts_mounts_are_opened_beneath_their_roots_and_boot_the_vm_in_order() {
    let dir = Scratch::new("vm-mounts-boot");
    let (driver, dirs) = (Arc::new(FakeDriver::new()), FakeDirs::new());
    let mut rt = runtime(&dir, &driver, &dirs);
    let mut src = mount(&at(&dir, "data", "src"), "/work/src", MountMode::ReadOnly);
    src.no_exec = true;
    let put = mount(&at(&dir, "data", "put"), "/work/out", MountMode::ReadWrite);
    let mut tools = mount(&at(&dir, "ro", "tools"), "/opt/tools", MountMode::ReadOnly);
    tools.sub_path = Some("bin".to_owned());
    let fs = fs_of(vec![src, put, tools]);

    assert_eq!(settled(&mut rt, "run-1", &fs, 0), FsPrepared::Ready);
    assert_eq!(rt.assemble_fs("run-1", 0), FsPrepared::Ready);
    let id = rt.create_and_start(&spec("run-1", &["make"])).unwrap();

    let (data, ro) = (dir.path("data"), dir.path("ro"));
    assert_eq!(
        booted_with(&driver, "run-1"),
        [
            VmMount {
                index: 0,
                target: "/work/src".to_owned(),
                no_exec: true,
                mode: VmMountMode::ReadOnly {
                    source: data.join("src"),
                },
            },
            VmMount {
                index: 1,
                target: "/work/out".to_owned(),
                no_exec: false,
                mode: VmMountMode::ReadWrite,
            },
            VmMount {
                index: 2,
                target: "/opt/tools".to_owned(),
                no_exec: false,
                mode: VmMountMode::ReadOnly {
                    source: ro.join("tools").join("bin"),
                },
            },
        ]
    );
    let mut opened = dirs.opened();
    opened.sort();
    assert_eq!(
        opened,
        [
            (data.clone(), PathBuf::from("put"), None),
            (data, PathBuf::from("src"), None),
            (ro, PathBuf::from("tools"), Some(PathBuf::from("bin"))),
        ]
    );
    let _ = ended(&mut rt, &driver, &id);
    rt.remove(&id).unwrap();
}

/// Asserts that the lifecycle's second ask, with the paths the providers answered, keeps the
/// lookup of the host path it had begun and asks only the new one, and that the mounts of the
/// last ask are the VM's, a provider's mount at the index it has among them. Catches a
/// lookup made twice for one path and a mount index of the first ask, which lacked the
/// provider's mount.
#[test]
fn a_second_ask_with_the_providers_paths_looks_up_only_what_is_new() {
    let dir = Scratch::new("vm-mounts-reconcile");
    let (driver, dirs) = (Arc::new(FakeDriver::new()), FakeDirs::new());
    let mut rt = runtime(&dir, &driver, &dirs);
    let own = mount(&at(&dir, "data", "own"), "/work/own", MountMode::ReadOnly);
    let first = fs_of(vec![own.clone()]);
    assert_eq!(settled(&mut rt, "run-1", &first, 0), FsPrepared::Ready);
    assert_eq!(settled(&mut rt, "run-1", &first, 1), FsPrepared::Ready);

    let tree = mount(&at(&dir, "ro", "tree"), "/work/tree", MountMode::ReadOnly);
    let last = fs_of(vec![tree, own]);
    assert_eq!(settled(&mut rt, "run-1", &last, 2), FsPrepared::Ready);
    let id = rt.create_and_start(&spec("run-1", &["make"])).unwrap();

    let sources: Vec<(u32, PathBuf)> = booted_with(&driver, "run-1")
        .into_iter()
        .filter_map(|mount| match mount.mode {
            VmMountMode::ReadOnly { source } => Some((mount.index, source)),
            VmMountMode::ReadWrite => None,
        })
        .collect();
    assert_eq!(
        sources,
        [
            (0, dir.path("ro").join("tree")),
            (1, dir.path("data").join("own"))
        ]
    );
    assert_eq!(dirs.opened().len(), 2);
    let _ = ended(&mut rt, &driver, &id);
    rt.remove(&id).unwrap();
}

/// Asserts each host path the VM runtime refuses, with the wire's code and the path named: a
/// path beneath no root and a read-write mount beneath a read-only root (`input-not-allowed`,
/// neither opened), a path whose resolution leads out of its root (`input-not-allowed`), and a
/// path that is missing or no directory (`input-unavailable`). Catches a host path outside the
/// agent's roots read into a guest, and a missing path booted as an empty disk.
#[test]
fn a_host_path_that_cannot_be_opened_beneath_its_root_is_refused_with_its_code() {
    let dir = Scratch::new("vm-mounts-refused");
    let (tree, link, gone) = (
        at(&dir, "ro", "tree"),
        at(&dir, "data", "link"),
        at(&dir, "data", "gone"),
    );
    let cases = [
        (
            mount("/elsewhere/tree", "/work/t", MountMode::ReadOnly),
            refusal::INPUT_NOT_ALLOWED,
            "/elsewhere/tree lies beneath no --mount-root or --mount-root-ro".to_owned(),
        ),
        (
            mount(&tree, "/work/t", MountMode::ReadWrite),
            refusal::INPUT_NOT_ALLOWED,
            format!("{tree} lies beneath the root ro, which is read-only"),
        ),
        (
            mount(&link, "/work/t", MountMode::ReadOnly),
            refusal::INPUT_NOT_ALLOWED,
            format!("the host path {link} (root data): link leaves the root"),
        ),
        (
            mount(&gone, "/work/t", MountMode::ReadOnly),
            refusal::INPUT_UNAVAILABLE,
            format!("the host path {gone} (root data): gone is missing"),
        ),
    ];
    for (n, (one, code, why)) in cases.into_iter().enumerate() {
        let (driver, dirs) = (Arc::new(FakeDriver::new()), FakeDirs::new());
        dirs.refuse("link", DirFault::Escapes("link leaves the root".to_owned()));
        dirs.refuse("gone", DirFault::Unavailable("gone is missing".to_owned()));
        let mut rt = runtime(&dir, &driver, &dirs);
        let refused = settled(&mut rt, "run-1", &fs_of(vec![one]), 0);
        let FsPrepared::Refused(refused) = refused else {
            panic!("{n}: {refused:?}");
        };
        assert_eq!((refused.code, refused.why), (code, why), "{n}");
        let none_opened = n < 2;
        assert_eq!(dirs.opened().is_empty(), none_opened, "{n}");
        assert!(driver.calls().is_empty());
    }
}

/// Asserts that a read-write mount of a path beneath a read-only root is refused even when an
/// earlier ask held a read-only lookup of the same path, which is not reused for it (and a
/// create that comes anyway finds that mount without a host directory), that a read-only
/// mount of a path asked read-write is looked up again, and that another sub-path of one
/// path is a lookup of its own. Catches the read-only root's check skipped for a mount whose
/// path was already looked up in the other mode, and one sub-path's directory given for
/// another.
#[test]
fn a_lookup_is_reused_only_for_a_mount_of_the_same_mode() {
    let dir = Scratch::new("vm-mounts-mode");
    let (driver, dirs) = (Arc::new(FakeDriver::new()), FakeDirs::new());
    let mut rt = runtime(&dir, &driver, &dirs);
    let tree = at(&dir, "ro", "tree");
    let read = mount(&tree, "/work/t", MountMode::ReadOnly);
    assert_eq!(
        settled(&mut rt, "run-1", &fs_of(vec![read.clone()]), 0),
        FsPrepared::Ready
    );
    let write = mount(&tree, "/work/w", MountMode::ReadWrite);
    let FsPrepared::Refused(refused) = settled(&mut rt, "run-1", &fs_of(vec![read, write]), 1)
    else {
        panic!("a read-write mount beneath a read-only root was not refused");
    };
    assert_eq!(
        (refused.code, refused.why),
        (
            refusal::INPUT_NOT_ALLOWED,
            format!("{tree} lies beneath the root ro, which is read-only")
        )
    );
    assert_eq!(dirs.opened().len(), 1);
    // A create that comes anyway finds the refused mount with no host directory.
    let created = rt.create_and_start(&spec("run-1", &["make"])).unwrap_err();
    assert_eq!(
        created.to_string(),
        "mount 1 (/work/w) has no host directory"
    );

    let own = at(&dir, "data", "own");
    let written = mount(&own, "/work/o", MountMode::ReadWrite);
    assert_eq!(
        settled(&mut rt, "run-2", &fs_of(vec![written]), 2),
        FsPrepared::Ready
    );
    let read = mount(&own, "/work/r", MountMode::ReadOnly);
    assert_eq!(
        settled(&mut rt, "run-2", &fs_of(vec![read]), 3),
        FsPrepared::Ready
    );
    assert_eq!(dirs.opened().len(), 3);

    let below = |sub: &str, target: &str| JobMount {
        sub_path: Some(sub.to_owned()),
        ..mount(&own, target, MountMode::ReadOnly)
    };
    let first = fs_of(vec![below("a", "/work/a")]);
    assert_eq!(settled(&mut rt, "run-3", &first, 4), FsPrepared::Ready);
    let both = fs_of(vec![below("b", "/work/b"), below("a", "/work/a")]);
    assert_eq!(settled(&mut rt, "run-3", &both, 5), FsPrepared::Ready);
    assert_eq!(dirs.opened().len(), 5);
    assert!(driver.calls().is_empty());
}

/// Asserts that a lookup that does not answer within [`LOOKUP_MS`] of the lifecycle's clock is
/// refused `input-unavailable` naming the path and the bound, one millisecond sooner it is
/// still pending, and a refusal stays the answer when asked again. Catches a start that waits
/// for ever on a provider's file system that hangs, and one given up on too soon.
#[test]
fn a_lookup_that_does_not_answer_in_time_is_refused_unavailable() {
    let dir = Scratch::new("vm-mounts-late");
    let (driver, dirs) = (Arc::new(FakeDriver::new()), FakeDirs::new());
    let release = dirs.hold("tree");
    let mut rt = runtime(&dir, &driver, &dirs);
    let path = at(&dir, "data", "tree");
    let fs = fs_of(vec![mount(&path, "/work/t", MountMode::ReadOnly)]);
    let ask = |rt: &mut VmRuntime, now| rt.resolve_fs("run-1", "", &fs, now);
    assert_eq!(ask(&mut rt, 10), FsPrepared::Pending);
    assert_eq!(ask(&mut rt, 10 + LOOKUP_MS - 1), FsPrepared::Pending);
    let late = FsPrepared::Refused(js_agent::lifecycle::NativeRefusal {
        code: refusal::INPUT_UNAVAILABLE,
        why: format!("the lookup of {path} did not answer (bound {LOOKUP_MS} ms)"),
    });
    assert_eq!(ask(&mut rt, 10 + LOOKUP_MS), late);
    assert_eq!(ask(&mut rt, 10 + LOOKUP_MS), late);
    drop(release);
}

/// Asserts that a lookup whose thread dies without an answer is refused `input-unavailable`
/// saying so, rather than waited for. Catches a start held for ever by a lookup that panicked.
#[test]
fn a_lookup_that_ends_without_an_answer_is_refused_unavailable() {
    let dir = Scratch::new("vm-mounts-died");
    let (driver, dirs) = (Arc::new(FakeDriver::new()), FakeDirs::new());
    dirs.panic_on("tree");
    let mut rt = runtime(&dir, &driver, &dirs);
    let path = at(&dir, "data", "tree");
    let fs = fs_of(vec![mount(&path, "/work/t", MountMode::ReadOnly)]);
    let FsPrepared::Refused(refused) = settled(&mut rt, "run-1", &fs, 0) else {
        panic!("not refused");
    };
    assert_eq!(refused.code, refusal::INPUT_UNAVAILABLE);
    assert_eq!(
        refused.why,
        format!("the lookup of {path} ended without an answer")
    );
}

/// Asserts that one lookup refused is the answer though another still waits, and that once
/// the held one is let go the refusal is still the answer. Catches a refusal held back until
/// every lookup has answered.
#[test]
fn a_refusal_is_the_answer_while_another_lookup_waits() {
    let dir = Scratch::new("vm-mounts-first-refusal");
    let (driver, dirs) = (Arc::new(FakeDriver::new()), FakeDirs::new());
    let release = dirs.hold("slow");
    dirs.refuse("bad", DirFault::Unavailable("bad".to_owned()));
    let mut rt = runtime(&dir, &driver, &dirs);
    let fs = fs_of(vec![
        mount(&at(&dir, "data", "slow"), "/work/a", MountMode::ReadOnly),
        mount(&at(&dir, "data", "bad"), "/work/b", MountMode::ReadOnly),
    ]);
    let FsPrepared::Refused(refused) = settled(&mut rt, "run-1", &fs, 0) else {
        panic!("not refused");
    };
    assert_eq!(refused.code, refusal::INPUT_UNAVAILABLE);
    drop(release);
}

/// Asserts that a start whose mounts a VM does not take fails the create with the reason, makes
/// nothing (no VM call, the slot free), and that a mount with no host directory (a provider's
/// tree not answered) does the same: a copy-on-write mount, a second read-write mount, and a
/// provider's mount. Catches a VM booted without the mount it was asked to have.
#[test]
fn a_start_with_a_mount_a_vm_cannot_take_makes_nothing() {
    let dir = Scratch::new("vm-mounts-untaken");
    let cases = [
        (
            vec![mount(
                &at(&dir, "data", "a"),
                "/work/a",
                MountMode::CopyOnWrite,
            )],
            "a VM takes no copy-on-write mount",
        ),
        (
            vec![
                mount(&at(&dir, "data", "a"), "/work/a", MountMode::ReadWrite),
                mount(&at(&dir, "data", "b"), "/work/b", MountMode::ReadWrite),
            ],
            "a VM takes one read-write mount",
        ),
        (
            vec![provided("k1", "/work/a")],
            "mount 0 (/work/a) has no host directory",
        ),
    ];
    for (mounts, why) in cases {
        let (driver, dirs) = (Arc::new(FakeDriver::new()), FakeDirs::new());
        let mut rt = runtime(&dir, &driver, &dirs);
        assert_eq!(
            settled(&mut rt, "run-1", &fs_of(mounts), 0),
            FsPrepared::Ready
        );
        let refused = rt.create_and_start(&spec("run-1", &["make"])).unwrap_err();
        assert_eq!(refused.to_string(), why);
        assert_eq!(rt.slots().free(), rt.slots().count());
        assert!(driver.calls().is_empty());
    }
}

/// Asserts that what was looked up for a run that is never made is forgotten by the discard
/// (a later start of the same id boots with no mounts) and that discarding a run nothing was
/// prepared for is no error. Catches mounts of a discarded start given to the next start of the
/// run's id.
#[test]
fn a_discarded_runs_mounts_are_forgotten() {
    let dir = Scratch::new("vm-mounts-discard");
    let (driver, dirs) = (Arc::new(FakeDriver::new()), FakeDirs::new());
    let mut rt = runtime(&dir, &driver, &dirs);
    let fs = fs_of(vec![mount(
        &at(&dir, "data", "a"),
        "/work/a",
        MountMode::ReadOnly,
    )]);
    assert_eq!(settled(&mut rt, "run-1", &fs, 0), FsPrepared::Ready);
    assert_eq!(rt.discard_fs("run-1"), Ok(()));
    assert_eq!(rt.discard_fs("run-2"), Ok(()));
    let id = rt.create_and_start(&spec("run-1", &["make"])).unwrap();
    assert_eq!(booted_with(&driver, "run-1"), Vec::new());
    let _ = ended(&mut rt, &driver, &id);
    rt.remove(&id).unwrap();
}

/// Asserts that a host whose platform has no mounts (a Mac's) says its VMs take none and fails
/// the lookup of one (admission refused it before), while one that has them says so, and that a
/// start with no file system boots with no mount on either. Catches a Mac that claims mounts
/// and a lookup that answers ready for a host that cannot give them.
#[test]
fn a_platform_without_mounts_takes_none_and_one_with_them_says_so() {
    let dir = Scratch::new("vm-mounts-platform");
    let driver = Arc::new(FakeDriver::new());
    let mut mac = VmRuntime::new(driver.clone());
    assert!(!mac.vm_mounts());
    let fs = fs_of(vec![mount(
        &at(&dir, "data", "a"),
        "/work/a",
        MountMode::ReadOnly,
    )]);
    let FsPrepared::Failed(failed) = mac.resolve_fs("run-1", "", &fs, 0) else {
        panic!("not failed");
    };
    assert_eq!(failed.to_string(), "this host gives a VM no mounts");
    assert_eq!(mac.discard_fs("run-1"), Ok(()));

    let mut linux = runtime(&dir, &driver, &FakeDirs::new());
    assert!(linux.vm_mounts());
    for rt in [&mut mac, &mut linux] {
        let run = format!("plain-{}", rt.vm_mounts());
        let id = rt.create_and_start(&spec(&run, &["make"])).unwrap();
        assert_eq!(booted_with(&driver, &run), Vec::new());
        let _ = ended(rt, &driver, &id);
        rt.remove(&id).unwrap();
    }
}
