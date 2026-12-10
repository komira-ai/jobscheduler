//! The host-side facts of a VM run, as the Linux driver promises them. The in-guest suite
//! does not check these; each is asserted here, through the driver's own seams (the fake host
//! and scratch stores), by the test named after it. A fact that another file of this driver's
//! tests already asserts is named, not repeated.
//!
//! 1. **The VMM starts in the lease's `vmm` cgroup, and a boot whose Firecracker is elsewhere
//!    fails and leaves nothing running.** The helper moves itself into the cgroup before it
//!    starts the jailer: `boot_enters_the_cgroup_before_anything_starts` (`lease_linux_tests`).
//!    A Firecracker found in another cgroup fails the boot with `vm-clone-failed`, is
//!    SIGKILLed and its jail deleted:
//!    `a_firecracker_outside_the_vmm_cgroup_fails_the_boot_and_leaves_no_jail`
//!    (`lease_linux_tests`), and that nothing keeps running and a boot again works:
//!    `a_firecracker_elsewhere_fails_the_boot_and_nothing_keeps_running` (here).
//! 2. **No process of the VM's PID namespace is left after SIGKILL.** The jailer is given
//!    `--new-pid-ns`: `the_jailer_is_started_with_the_fixed_command_line` (`lease_linux_tests`)
//!    and `the_jailer_makes_firecracker_the_first_process_of_a_pid_namespace` (here). `stop`
//!    sends SIGKILL to the namespace's first process, found by the pid file, and waits until
//!    it is gone: `stop_kills_the_pid_of_the_pid_file_and_waits_until_it_is_gone` (here). A
//!    Firecracker that survives is a failed stop that keeps the jail:
//!    `a_firecracker_that_survives_sigkill_is_a_failed_stop` (`lease_linux_tests`).
//! 3. **No jail directory and no device node is left after the run**, through `stop`, through
//!    `destroy` and through the rescue's fresh driver:
//!    `no_jail_and_no_device_node_is_left_after_stop_destroy_or_the_rescue` (here).
//! 4. **No cgroup is left, and the helper makes none, kills none and removes none**: the
//!    helper lives in the lease's cgroup, which the agent kills and removes. No operation of
//!    the host seam writes `cgroup.kill` or removes a cgroup directory; the one it has, the
//!    move into the `vmm` cgroup, writes that cgroup's `cgroup.procs` alone:
//!    `the_helper_touches_no_cgroup_file_but_the_move_into_the_vmm_cgroup` and
//!    `entering_a_cgroup_writes_its_procs_file_and_nothing_else` (here). The inputs disks and
//!    the copies leave nothing in the store after `destroy`:
//!    `a_run_with_mounts_and_copies_leaves_nothing_in_the_store_after_destroy` (here).
//! 5. **The outputs path convention of the host and the guest agrees**:
//!    `the_disk_names_and_the_outputs_path_agree_between_host_and_guest`
//!    (`lease_linux_mounts_tests`).

use super::mounts::{boot_with, copy_of, mounts, tree_image};
use super::*;
use crate::lease_linux_fake::OURS;
use crate::lease_linux_host::{RealVmHost, VmHost};

/// The files of the jail the jailer leaves, owned by the VM user (design 2.8).
const DEVICE_NODES: [&str; 4] = ["dev/kvm", "dev/net/tun", "dev/userfaultfd", "dev/urandom"];

/// Makes the device nodes (plain files here) in the jail of the rig's VM.
fn make_device_nodes(r: &Rig) {
    for node in DEVICE_NODES {
        let path = r.layout().root_file(node);
        std::fs::create_dir_all(path.parent().expect("a directory")).expect("dev");
        std::fs::write(path, "").expect("node");
    }
}

fn nodes_left(r: &Rig) -> Vec<&'static str> {
    DEVICE_NODES
        .into_iter()
        .filter(|node| r.layout().root_file(node).exists())
        .collect()
}

/// Asserts a Firecracker found outside the lease's `vmm` cgroup fails the boot, and that
/// afterwards the process is not alive, no jail is left, the VM is not booted (a wait for
/// its guest says so) and a boot again, with Firecracker in the right cgroup, succeeds.
/// Catches a boot that fails while its VMM goes on running outside the lease's memory
/// account.
#[test]
fn a_firecracker_elsewhere_fails_the_boot_and_nothing_keeps_running() {
    let r = Rig::new();
    r.cloned();
    lock(&r.host().script).theirs = "0::/firecracker/run-1\n".to_owned();
    let err = err_of(r.driver.boot(&r.vm, Rig::size(), Some(&Rig::cgroup()), &[]));
    assert!(
        err.contains("vm-clone-failed: Firecracker is not in the lease's vmm cgroup"),
        "{err}"
    );
    assert!(!r.host().alive(PID), "Firecracker was killed");
    assert!(!r.layout().jail().exists());
    assert!(err_of(r.driver.wait_ready(&r.vm)).contains("it was not booted"));
    lock(&r.host().script).theirs = OURS.to_owned();
    let again = r.driver.boot(&r.vm, Rig::size(), Some(&Rig::cgroup()), &[]);
    assert_eq!(again, Ok(()));
}

/// Asserts the jailer's command line puts Firecracker in a PID namespace of its own: the
/// jailer's own option `--new-pid-ns` comes before the `--` that starts Firecracker's
/// arguments. Catches the flag passed to Firecracker, which does not know it.
#[test]
fn the_jailer_makes_firecracker_the_first_process_of_a_pid_namespace() {
    let r = Rig::new();
    r.booted();
    let argv = r.jailer_argv();
    let at = |flag: &str| argv.iter().position(|a| a == flag).expect("flag");
    assert!(at("--new-pid-ns") < at("--"));
}

/// Asserts a stop sends SIGKILL to the pid the pid file holds (the first process of the
/// namespace) and to nothing else, and polls until that process is gone, and only then
/// deletes the jail: the calls of the stop are the check, the kill, the check that finds it
/// gone and the removal. Catches a stop that signals another pid, does not wait, or deletes
/// the jail of a VMM that runs.
#[test]
fn stop_kills_the_pid_of_the_pid_file_and_waits_until_it_is_gone() {
    let r = Rig::new();
    r.booted();
    std::fs::write(r.layout().root_file(PID_FILE), "777\n").expect("pid file");
    lock(&r.host().script).alive_polls = Some(2);
    assert_eq!(r.driver.stop(&r.vm), Ok(()));
    let calls: Vec<Ev> = r
        .host()
        .events()
        .into_iter()
        .filter(|e| matches!(e, Ev::Alive(_) | Ev::Kill(_) | Ev::Remove(_)))
        .collect();
    assert_eq!(
        calls,
        [
            Ev::Alive(777),
            Ev::Kill(777),
            Ev::Alive(777),
            Ev::Remove(r.layout().jail())
        ]
    );
}

/// Asserts that with the jail holding `dev/kvm`, `dev/net/tun`, `dev/userfaultfd` and
/// `dev/urandom`, a stop leaves neither the nodes nor the jail directory, a destroy then
/// leaves no run, and a fresh driver (the rescue's, which knows no VM) lists the VM, stops it
/// and destroys it with the same result. Catches a device node left for a later process of
/// the VM user to open `/dev/kvm` outside any jail.
#[test]
fn no_jail_and_no_device_node_is_left_after_stop_destroy_or_the_rescue() {
    let r = Rig::new();
    r.booted();
    make_device_nodes(&r);
    assert_eq!(nodes_left(&r), DEVICE_NODES);
    assert_eq!(r.driver.stop(&r.vm), Ok(()));
    assert_eq!(nodes_left(&r), Vec::<&str>::new());
    assert!(!r.layout().jail().exists());
    assert_eq!(r.driver.destroy(&r.vm), Ok(()));
    assert!(!r.layout().run().exists());
    assert_eq!(r.driver.leftovers(), Ok(vec![]));

    let r = Rig::new();
    r.booted();
    make_device_nodes(&r);
    let rescue = LinuxDriver::new(FakeHost::new(), r.dir.path().to_owned());
    assert_eq!(rescue.leftovers(), Ok(vec![r.vm.clone()]));
    assert_eq!(rescue.stop(&r.vm), Ok(()));
    assert_eq!(nodes_left(&r), Vec::<&str>::new());
    assert!(!r.layout().jail().exists());
    assert_eq!(rescue.destroy(&r.vm), Ok(()));
    assert_eq!(rescue.leftovers(), Ok(vec![]));
    assert!(!r.layout().run().exists());
}

/// Asserts the whole life of a run with mounts, a copy and a destroy makes exactly
/// one move into a cgroup (the `vmm` cgroup given) and no other call of the host names a
/// cgroup file or a path outside the store, and removes only paths of the store: the run's
/// directory and the jail. Catches a helper that writes `cgroup.kill`, which would end
/// itself, or removes the cgroup it lives in.
#[test]
fn the_helper_touches_no_cgroup_file_but_the_move_into_the_vmm_cgroup() {
    let r = Rig::new();
    boot_with(&r, &mounts(&r)).expect("boot");
    std::fs::write(r.layout().run_file(OUTPUTS), tree_image()).expect("image");
    lock(&r.host().script).alive_polls = Some(0);
    let copy = copy_of(&r, 0, &["pack"]);
    r.driver.collect(&r.vm, 10, Some(&copy)).expect("collect");
    assert_eq!(r.driver.destroy(&r.vm), Ok(()));

    let store = r.dir.path().to_owned();
    let mut moves = Vec::new();
    for event in r.host().events() {
        let paths: Vec<PathBuf> = match event {
            Ev::Enter(dir) => {
                moves.push(dir);
                continue;
            }
            Ev::Mkfs(image, from) => [Some(image), from].into_iter().flatten().collect(),
            Ev::MkfsInodes(image, _) | Ev::Chown(image) | Ev::Remove(image) => vec![image],
            _ => continue,
        };
        for path in paths {
            assert!(path.starts_with(&store), "{}", path.display());
            assert_ne!(path.file_name(), Some(std::ffi::OsStr::new("cgroup.kill")));
        }
    }
    assert_eq!(moves, [Rig::cgroup()]);
    let removed: Vec<PathBuf> = r
        .host()
        .events()
        .into_iter()
        .filter_map(|e| match e {
            Ev::Remove(path) => Some(path),
            _ => None,
        })
        .collect();
    assert_eq!(removed, [r.layout().jail(), r.layout().run()]);
}

/// Asserts the real host's move into a cgroup writes `0` to its `cgroup.procs` and leaves
/// the directory with the entries it had: it makes no file, writes no `cgroup.kill` and
/// removes nothing. Catches a move that kills the cgroup or removes it.
#[test]
fn entering_a_cgroup_writes_its_procs_file_and_nothing_else() {
    let dir = TestDir::under(std::env::temp_dir(), "contract-cgroup");
    std::fs::write(dir.join("cgroup.procs"), "").expect("procs");
    std::fs::write(dir.join("cgroup.kill"), "").expect("kill file");
    RealVmHost::new().enter_cgroup(dir.path()).expect("enter");
    let read = |name: &str| std::fs::read_to_string(dir.join(name)).expect("read");
    assert_eq!(
        (read("cgroup.procs"), read("cgroup.kill")),
        ("0".to_owned(), String::new())
    );
    let mut names: Vec<String> = std::fs::read_dir(dir.path())
        .expect("list")
        .map(|e| e.expect("entry").file_name().to_string_lossy().into_owned())
        .collect();
    names.sort();
    assert_eq!(names, ["cgroup.kill", "cgroup.procs"]);
}

/// Asserts that after a run with two inputs images, a table and a copied output, and a
/// destroy, the store holds no run directory and no jail, the driver lists no VM, and the
/// copy is in the put directory alone. Catches the images of the job's tree left in the
/// store after the job.
#[test]
fn a_run_with_mounts_and_copies_leaves_nothing_in_the_store_after_destroy() {
    let r = Rig::new();
    boot_with(&r, &mounts(&r)).expect("boot");
    assert!(r.layout().run_file("inputs-0.ext4").exists());
    std::fs::write(r.layout().run_file(OUTPUTS), tree_image()).expect("image");
    lock(&r.host().script).alive_polls = Some(0);
    let copy = copy_of(&r, 0, &["pack"]);
    let got = r.driver.collect(&r.vm, 10, Some(&copy)).expect("collect");
    assert_eq!(got.outputs.iter().filter(|o| o.error.is_none()).count(), 1);
    assert_eq!(r.driver.destroy(&r.vm), Ok(()));
    let count = |dir: PathBuf| std::fs::read_dir(dir).expect("list").count();
    assert_eq!(count(Layout::runs(r.dir.path())), 0);
    assert_eq!(count(Layout::jails(r.dir.path())), 0);
    assert_eq!(r.driver.leftovers(), Ok(vec![]));
    assert_eq!(
        std::fs::read(copy.put_dir.join("pack")).expect("copy"),
        b"pack contents\n"
    );
}
