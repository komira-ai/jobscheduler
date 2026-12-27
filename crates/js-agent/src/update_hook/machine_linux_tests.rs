//! The hook on Linux, with the host's flags file read from disk: whether the flags turn the VM
//! backend on. Nothing here starts an agent or asks the lease server.

use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;

use js_testkit::dir::TestDir;

use super::{Machine, read_flags, vms_of, vms_on};

/// The path of a flags file in `dir` holding `flags` after the server, pool and host id.
fn flags_file(dir: &TestDir, flags: &str) -> PathBuf {
    let file = dir.path().join("flags");
    fs::write(
        &file,
        format!("--server=http://127.0.0.1:1\n--pool=farm\n--host-id=linux-1\n{flags}"),
    )
    .unwrap();
    fs::set_permissions(&file, fs::Permissions::from_mode(0o600)).unwrap();
    file
}

/// Asserts what the hook reads from the host's flags file, as the hook reads it: with
/// `--vm-driver` and `--vm-store` the VM backend is on (so an update has the agent stop its VM
/// runs, which are never adopted); without `--vm-driver` it is off, `--vm-store` alone included
/// (the agent refuses that start itself). Catches a Linux hook that hands a VM run over to an
/// agent that destroys it, and one that looks for VM runs on every host.
#[test]
fn the_flags_file_turns_the_vm_backend_on_only_with_vm_driver() {
    let plain = TestDir::under(std::env::temp_dir(), "hook-linux-flags-plain");
    let file = flags_file(&plain, "--job-user=jsjob\n");
    let flags = read_flags(&file, &Machine::system()).unwrap();
    assert!(!vms_of(&flags), "no --vm-driver, no VM backend");

    let store = TestDir::under(std::env::temp_dir(), "hook-linux-flags-store-only");
    let file = flags_file(&store, "--vm-store=/var/lib/js-vm\n");
    let flags = read_flags(&file, &Machine::system()).unwrap();
    assert!(!vms_of(&flags), "the store alone does not turn it on");

    let on = TestDir::under(std::env::temp_dir(), "hook-linux-flags-on");
    let file = flags_file(
        &on,
        "--job-user=jsjob\n--vm-driver=/usr/bin/js-vmm\n--vm-store=/var/lib/js-vm\n",
    );
    let flags = read_flags(&file, &Machine::system()).unwrap();
    assert!(vms_of(&flags), "the flags file is read and turns VMs on");
}

/// Asserts that flags that cannot be read count as the VM backend on, and flags that can as they
/// say. Catches a host whose flags file is unreadable handing a VM run over to an agent that
/// destroys it.
#[test]
fn flags_that_cannot_be_read_count_as_the_vm_backend_on() {
    let dir = TestDir::under(std::env::temp_dir(), "hook-linux-flags-unreadable");
    let file = flags_file(&dir, "--no-such-flag=x\n");
    let unreadable = read_flags(&file, &Machine::system());
    assert!(unreadable.is_err());
    assert!(vms_on(unreadable.as_ref().ok()));

    let file = flags_file(&dir, "--job-user=jsjob\n");
    let plain = read_flags(&file, &Machine::system()).unwrap();
    assert!(!vms_on(Some(&plain)));

    let file = flags_file(
        &dir,
        "--vm-driver=/usr/bin/js-vmm\n--vm-store=/var/lib/js-vm\n",
    );
    let on = read_flags(&file, &Machine::system()).unwrap();
    assert!(vms_on(Some(&on)));
}

/// The hook reads a scratch volume the flags file sets as the agent does: an image with its size
/// is taken, and one without its size is refused, naming the params key and the missing flag.
/// Catches a hook that lets a host get a scratch setting the oneshot cannot act on.
#[test]
fn the_flags_file_sets_a_scratch_image_only_with_its_size() {
    let sized = TestDir::under(std::env::temp_dir(), "hook-linux-flags-scratch");
    let file = flags_file(
        &sized,
        "--scratch-image=/var/lib/js-agent-scratch.img\n--scratch-image-gib=100\n",
    );
    let flags = read_flags(&file, &Machine::system()).unwrap();
    assert_eq!(
        flags.os.scratch.volume(),
        Some(crate::crun_scratch::Volume::Image {
            path: "/var/lib/js-agent-scratch.img".into(),
            gib: 100
        })
    );

    let no_size = TestDir::under(std::env::temp_dir(), "hook-linux-flags-scratch-unsized");
    let file = flags_file(&no_size, "--scratch-image=/var/lib/js-agent-scratch.img\n");
    let why = read_flags(&file, &Machine::system()).unwrap_err();
    assert_eq!(
        why,
        "flags_file: error: the following required arguments were not provided:   \
         --scratch-image-gib <GIB>"
    );
}
