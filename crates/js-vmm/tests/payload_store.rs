//! The Linux driver and js-agent's amd64 package agree on the store: every file the driver reads
//! from it (the guest image's kernel and root disk, which it links into each jail, and the jailer
//! and Firecracker, which it runs) is a file the package installs, at the path the driver
//! computes for the package's store; and the package's store is short enough that a VM name of
//! 58 bytes still fits the vsock socket's path.
#![cfg(target_os = "linux")]

use std::path::Path;

use js_vm_image::payload::{self, STORE};
use js_vm_lease::VmName;
use js_vmm::lease_linux_disks::{KERNEL, Layout, ROOTFS, check_name, jailer_argv};
use js_vmm::lease_linux_host::VmUser;

/// Asserts that the kernel and root disk the driver links into a jail, and the jailer and the
/// Firecracker its command line names, are each a file of js-agent's amd64 package at that path, the two
/// binaries executable. Catches a package that installs a file where the driver does not look,
/// which no start check would see before the first VM's boot.
#[test]
fn the_driver_reads_its_store_files_where_js_agents_amd64_package_installs_them() {
    let vm = VmName::new("run-1").unwrap();
    let layout = Layout::new(Path::new(STORE), &vm);
    let argv = jailer_argv(&layout, &vm, VmUser { uid: 990, gid: 989 }).unwrap();
    let exec = argv.iter().position(|arg| arg == "--exec-file").unwrap() + 1;
    let packaged: Vec<(String, u32)> = payload::files()
        .into_iter()
        .map(|file| (file.path, file.mode))
        .collect();
    let read = [
        (layout.base_file(KERNEL).display().to_string(), 0o644),
        (layout.base_file(ROOTFS).display().to_string(), 0o644),
        (argv[0].clone(), 0o755),
        (argv[exec].clone(), 0o755),
    ];
    for file in read {
        assert!(packaged.contains(&file), "{file:?}: {packaged:?}");
    }
}

/// Asserts that in the package's store a VM name of 58 bytes fits the vsock socket's path and one
/// of 59 does not. Catches a store moved to a longer path, which would refuse the run ids that
/// fit today.
#[test]
fn the_package_store_leaves_58_bytes_for_a_vm_name() {
    let store = Path::new(STORE);
    assert!(check_name(store, &VmName::new(&"a".repeat(58)).unwrap()).is_ok());
    assert!(check_name(store, &VmName::new(&"a".repeat(59)).unwrap()).is_err());
}
