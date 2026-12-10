//! The tests of [`LinuxDriver`] for the ways the host and the store fail: each step of a
//! boot and of a stop that can fail names its cause, and a boot that failed leaves no jail.

use std::ffi::OsStr;
use std::os::unix::ffi::OsStrExt;

use super::*;
use crate::lease_linux_fake::USER;

/// Boots with the lease's cgroup and returns the failure of the boot.
fn failed_boot(r: &Rig) -> String {
    r.cloned();
    err_of(r.driver.boot(&r.vm, Rig::size(), Some(&Rig::cgroup()), &[]))
}

/// Asserts a pid file that cannot be read, here a directory in its place, is a failed stop
/// that names the file and keeps the jail. Catches a stop that takes an unreadable pid file
/// for a Firecracker that is gone and deletes the jail of a VM that may run.
#[test]
fn a_pid_file_that_cannot_be_read_is_a_failed_stop() {
    let r = Rig::new();
    r.booted();
    let pid_file = r.layout().root_file(PID_FILE);
    std::fs::remove_file(&pid_file).expect("remove");
    std::fs::create_dir(&pid_file).expect("directory");
    let err = err_of(r.driver.stop(&r.vm));
    assert!(
        err.contains(&format!("read {}: Is a directory", pid_file.display())),
        "{err}"
    );
    assert!(r.layout().jail().exists());
}

/// Asserts a SIGKILL that the host cannot send is a failed stop that names the pid and the
/// cause and keeps the jail. Catches a stop that deletes the jail of a Firecracker it could
/// not signal.
#[test]
fn a_sigkill_that_cannot_be_sent_is_a_failed_stop() {
    let r = Rig::new();
    r.booted();
    lock(&r.host().script).kill_fails = true;
    let err = err_of(r.driver.stop(&r.vm));
    assert_eq!(err, "VM run-1: stop failed: SIGKILL to 4242: denied");
    assert!(r.layout().jail().exists());
}

/// Asserts a token the host cannot make fails the boot with the cause and leaves no jail.
/// Catches a boot that goes on with a token it does not have.
#[test]
fn a_token_that_cannot_be_made_fails_the_boot() {
    let r = Rig::new();
    r.cloned();
    lock(&r.host().script).token_fails = true;
    let err = err_of(r.driver.boot(&r.vm, Rig::size(), None, &[]));
    assert_eq!(err, "VM run-1: boot failed: a token: no entropy");
    assert!(!r.layout().jail().exists());
}

/// Asserts an owner change that fails fails the boot, names the file and the cause, and
/// leaves no jail and no seed. Catches a boot that starts a VM over a disk the VM user
/// cannot write.
#[test]
fn a_chown_that_fails_fails_the_boot_and_names_the_file() {
    let r = Rig::new();
    r.cloned();
    lock(&r.host().script).chown_fails = Some(SEED);
    let err = err_of(r.driver.boot(&r.vm, Rig::size(), None, &[]));
    assert_eq!(
        err,
        format!(
            "VM run-1: boot failed: chown {}: denied",
            r.layout().root_file(SEED).display()
        )
    );
    assert!(!r.layout().jail().exists());
    assert!(!r.layout().run_file(SEED).exists());
}

/// Asserts an inputs image that cannot be made fails the boot with the tool's words and
/// leaves no jail, while the clone, whose overlay was made, succeeded. Catches a boot that
/// attaches an inputs disk with no file system.
#[test]
fn an_inputs_image_that_cannot_be_made_fails_the_boot() {
    let r = Rig::new();
    lock(&r.host().script).mkfs_fails = Some(INPUTS_IMAGE);
    r.cloned();
    let err = err_of(r.driver.boot(&r.vm, Rig::size(), None, &[]));
    assert_eq!(
        err,
        "VM run-1: boot failed: make the inputs image: mkfs refused"
    );
    assert!(!r.layout().jail().exists());
}

/// Asserts a cgroup file of Firecracker or of the helper that cannot be read fails the
/// boot, names whose it was, and leaves no jail. Catches a boot that takes a cgroup it could
/// not read for the right one.
#[test]
fn an_unreadable_cgroup_fails_the_boot_and_says_whose() {
    let r = Rig::new();
    lock(&r.host().script).theirs_unreadable = true;
    assert_eq!(
        failed_boot(&r),
        "VM run-1: boot failed: read the cgroup of Firecracker (4242): entity not found"
    );
    assert!(!r.layout().jail().exists());

    let r = Rig::new();
    lock(&r.host().script).ours_unreadable = true;
    assert_eq!(
        failed_boot(&r),
        "VM run-1: boot failed: read the cgroup of the helper: entity not found"
    );
    assert!(!r.layout().jail().exists());
}

/// Asserts a cgroup the helper cannot enter fails the boot with the directory and the
/// cause, before any file or jail is made. Catches a boot that starts the VM outside the
/// lease's cgroup.
#[test]
fn a_cgroup_that_cannot_be_entered_fails_the_boot() {
    let r = Rig::new();
    lock(&r.host().script).enter_fails = true;
    assert_eq!(
        failed_boot(&r),
        format!(
            "VM run-1: boot failed: enter the cgroup {}: denied",
            Rig::cgroup().display()
        )
    );
    assert!(!r.layout().jail().exists());
}

/// Asserts a boot whose jailer left no pid file names the jailer's log only when the log
/// says something: no log and a log of blanks add nothing to the error. Catches an error
/// that ends in a dangling `jailer log:`.
#[test]
fn a_missing_or_blank_jailer_log_adds_nothing_to_the_error() {
    let r = Rig::new();
    r.cloned();
    lock(&r.host().script).pid_file = false;
    let want = "VM run-1: boot failed: the jailer left no pid file";
    assert_eq!(err_of(r.driver.boot(&r.vm, Rig::size(), None, &[])), want);
    std::fs::write(r.layout().run_file(JAILER_LOG), " \n\t\n").expect("log");
    assert_eq!(err_of(r.driver.boot(&r.vm, Rig::size(), None, &[])), want);
}

/// Asserts a store whose path is not UTF-8 makes the jailer's command line fail with the
/// path named, since the jailer takes text. Catches a path turned into text with its
/// unreadable bytes replaced, which names a file that is not there.
#[test]
fn a_store_that_is_not_utf8_has_no_jailer_command_line() {
    let r = Rig::new();
    let store = PathBuf::from(OsStr::from_bytes(b"/s\xff"));
    let layout = Layout::new(&store, &r.vm);
    assert_eq!(
        jailer_argv(&layout, &r.vm, USER),
        Err("\"/s\\xFF/bin/jailer\" is not UTF-8".to_owned())
    );
}
