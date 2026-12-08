//! The real host of the start check, pointed at files of a scratch directory: it never reads
//! the machine's `/dev/kvm`, `/proc` or `/sys`.

use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use js_testkit::dir::TestDir;

use super::{SystemFacts, api_answer, place_of};
use crate::crun::{CgroupSettings, CgroupSource};
use crate::vm::check::{CgroupPlace, VmHostFacts};

const MOUNT: &str = "/sys/fs/cgroup";

fn place(root: &str, actions: &str) -> CgroupPlace {
    CgroupPlace {
        mount: PathBuf::from(MOUNT),
        root: root.to_owned(),
        actions: actions.to_owned(),
    }
}

/// Asserts the cgroups `/proc/self/cgroup` names: an agent in its unit's own cgroup has the
/// unit as its root, one in the unit's `supervisor` leaf has the leaf's parent, and the leases
/// go in `<root>/actions` either way; a unit directly below the mount's root has `/` as the
/// leaf's parent and is refused, as is a cgroup version 1 listing. Catches a check that reads
/// another cgroup than the one the crun runtime sets up, whose controllers it would then
/// report for the wrong directory.
#[test]
fn the_leases_cgroup_is_below_the_units_whichever_cgroup_the_agent_is_in() {
    let own = "1:name=systemd:/x\n0::/system.slice/agent.service\n";
    assert_eq!(
        place_of(Path::new(MOUNT), own),
        Ok(place(
            "/system.slice/agent.service",
            "/system.slice/agent.service/actions"
        ))
    );
    let leaf = "0::/system.slice/agent.service/supervisor\n";
    assert_eq!(
        place_of(Path::new(MOUNT), leaf),
        Ok(place(
            "/system.slice/agent.service",
            "/system.slice/agent.service/actions"
        ))
    );
    let root_error = "the agent runs in the root cgroup: its unit needs Delegate=yes";
    assert_eq!(
        place_of(Path::new(MOUNT), "0::/supervisor\n"),
        Err(root_error.to_owned())
    );
    assert_eq!(
        place_of(Path::new(MOUNT), "0::/\n"),
        Err(root_error.to_owned())
    );
    assert_eq!(
        place_of(Path::new(MOUNT), "1:cpu:/x\n"),
        Err("the agent's cgroup is not in cgroup version 2".to_owned())
    );
    assert_eq!(
        place_of(Path::new(MOUNT), "0::\n"),
        Err(root_error.to_owned())
    );
}

/// Asserts that the host reads the cgroups from the source the crun runtime is given: fixed
/// settings are returned as they are, and a delegated unit's `/proc/self/cgroup` file is read
/// from where the source names it, with a file that is missing refused naming it. Catches the
/// check and the runtime naming different cgroups.
#[test]
fn the_host_places_the_cgroups_as_the_runtime_is_given_them() {
    let fixed = CgroupSource::Fixed(CgroupSettings {
        mount: PathBuf::from("/m"),
        root: "/r".to_owned(),
        actions: "/r/actions".to_owned(),
    });
    let host = SystemFacts::new("/unused", fixed);
    assert_eq!(
        host.cgroups(),
        Ok(CgroupPlace {
            mount: PathBuf::from("/m"),
            root: "/r".to_owned(),
            actions: "/r/actions".to_owned(),
        })
    );

    let dir = TestDir::under(std::env::temp_dir(), "vm-check-cgroups");
    let own = dir.path().join("self-cgroup");
    let source = CgroupSource::Delegate {
        mount: PathBuf::from("/m"),
        own: own.clone(),
    };
    let host = SystemFacts::new("/unused", source);
    assert_eq!(
        host.cgroups(),
        Err(format!(
            "{} cannot be read: No such file or directory (os error 2)",
            own.display()
        ))
    );
    fs::write(&own, "0::/u.slice/a.service/supervisor\n").unwrap();
    assert_eq!(
        host.cgroups(),
        Ok(CgroupPlace {
            mount: PathBuf::from("/m"),
            root: "/u.slice/a.service".to_owned(),
            actions: "/u.slice/a.service/actions".to_owned(),
        })
    );
}

/// Asserts that the host reads a file's bytes and tells whether a path is there, a dangling
/// link included. Catches an `exists` that follows links, which would miss the `firecracker`
/// cgroup name that is a link.
#[test]
fn the_host_reads_files_and_sees_a_dangling_link() {
    let dir = TestDir::under(std::env::temp_dir(), "vm-check-files");
    let file = dir.path().join("file");
    fs::write(&file, b"bytes").unwrap();
    let link = dir.path().join("link");
    std::os::unix::fs::symlink(dir.path().join("nowhere"), &link).unwrap();
    let host = SystemFacts::new("/unused", CgroupSource::system());
    assert_eq!(host.read(&file).unwrap(), b"bytes");
    assert!(host.read(&dir.path().join("nothing")).is_err());
    assert!(host.exists(&file));
    assert!(host.exists(&link));
    assert!(!host.exists(&dir.path().join("nothing")));
}

/// Asserts that a KVM device that is not there is refused naming the path and the reason, and
/// one that opens but is no KVM device (a regular file) is refused by the call, naming the path
/// and the error. Catches an answer made up when the call failed.
#[test]
fn a_kvm_device_that_is_missing_or_is_no_device_is_refused() {
    let dir = TestDir::under(std::env::temp_dir(), "vm-check-kvm");
    let missing = dir.path().join("kvm");
    let host = SystemFacts::new(&missing, CgroupSource::system());
    assert_eq!(
        host.kvm_api_version(),
        Err(format!(
            "{} cannot be opened: No such file or directory (os error 2)",
            missing.display()
        ))
    );
    fs::write(&missing, b"").unwrap();
    assert_eq!(
        host.kvm_api_version(),
        Err(format!(
            "{}: KVM_GET_API_VERSION failed: Inappropriate ioctl for device (os error 25)",
            missing.display()
        ))
    );
}

/// Asserts that this machine's host reads `/dev/kvm` and the system cgroup source. Catches a
/// default host that was pointed at another device.
#[test]
fn the_system_host_is_the_kvm_device_and_the_system_cgroups() {
    let host = SystemFacts::system();
    assert_eq!(host.kvm, PathBuf::from("/dev/kvm"));
    assert!(matches!(host.cgroups, CgroupSource::Delegate { .. }));
}

/// Asserts the mapping of the ioctl's answer: a version the call returned is the version, and -1
/// is an error naming the device and the `errno` the call left (`ENOTTY` here). Catches an
/// answer of -1 taken for a version, or a failure reported without its reason, on a host whose
/// `/dev/kvm` makes the real call succeed or fail the other way.
#[test]
fn the_ioctl_answer_is_a_version_or_an_error_with_its_reason() {
    let path = Path::new("/d/kvm");
    assert_eq!(
        api_answer(path, 12, io::Error::from_raw_os_error(0)),
        Ok(12)
    );
    assert_eq!(
        api_answer(path, -1, io::Error::from_raw_os_error(libc::ENOTTY)),
        Err(
            "/d/kvm: KVM_GET_API_VERSION failed: Inappropriate ioctl for device (os error 25)"
                .to_owned()
        )
    );
}
