//! The start check of the Linux VM backend, over a host made of maps: nothing here reads the
//! machine's `/dev/kvm`, `/etc/passwd` or `/sys`.

use std::collections::{BTreeMap, BTreeSet};
use std::io;
use std::path::{Path, PathBuf};

use super::{
    CONTROLLERS, CgroupPlace, IMAGE_FILES, KVM_API_VERSION, MANIFEST, Passed, Unavailable,
    VmHostFacts, start_check,
};

/// The SHA-256 of the bytes `abc`.
const ABC: &str = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";

/// The SHA-256 of no bytes.
const EMPTY: &str = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";

/// The store of the host under test.
pub(crate) const STORE: &str = "/store";

/// The driver of the host under test.
pub(crate) const DRIVER: &str = "/usr/bin/js-vmm";

/// The manifest of the guest image of the host under test.
pub(crate) const IMAGE_MANIFEST: &str = "{\"files\": {}, \"name\": \"guest\"}\n";

/// A host made of maps.
#[derive(Clone)]
pub(crate) struct Host {
    pub(crate) kvm: Result<i32, String>,
    pub(crate) cgroups: Result<CgroupPlace, String>,
    pub(crate) files: BTreeMap<PathBuf, Vec<u8>>,
    pub(crate) present: BTreeSet<PathBuf>,
}

impl VmHostFacts for Host {
    fn kvm_api_version(&self) -> Result<i32, String> {
        self.kvm.clone()
    }

    fn cgroups(&self) -> Result<CgroupPlace, String> {
        self.cgroups.clone()
    }

    fn read(&self, path: &Path) -> io::Result<Vec<u8>> {
        let missing = || io::Error::new(io::ErrorKind::NotFound, "not found");
        self.files.get(path).cloned().ok_or_else(missing)
    }

    fn exists(&self, path: &Path) -> bool {
        self.present.contains(path) || self.files.contains_key(path)
    }
}

impl Host {
    pub(crate) fn put(&mut self, path: &str, text: &str) {
        self.files
            .insert(PathBuf::from(path), text.as_bytes().to_vec());
    }

    pub(crate) fn remove(&mut self, path: &str) {
        self.files.remove(Path::new(path));
    }
}

/// A host that passes: KVM answers 12, the unit's cgroup offers all three controllers, the
/// driver and the guest image are there, the manifest names the two binaries' hashes and they
/// match, and `jsvm` is user 990.
pub(crate) fn good() -> Host {
    let mut host = Host {
        kvm: Ok(KVM_API_VERSION),
        cgroups: Ok(CgroupPlace {
            mount: PathBuf::from("/cg"),
            root: "/unit.slice/agent.service".to_owned(),
            actions: "/unit.slice/agent.service/actions".to_owned(),
        }),
        files: BTreeMap::new(),
        present: BTreeSet::new(),
    };
    host.put(
        "/cg/cgroup.controllers",
        "cpuset cpu io memory hugetlb pids",
    );
    host.put(
        "/cg/unit.slice/agent.service/cgroup.controllers",
        "cpu io memory pids",
    );
    host.put(DRIVER, "js-vmm");
    host.put(&format!("{STORE}/base/manifest.json"), IMAGE_MANIFEST);
    for name in IMAGE_FILES {
        host.put(&format!("{STORE}/base/{name}"), name);
    }
    let manifest = format!("{{\"firecracker\": \"{ABC}\", \"jailer\": \"{EMPTY}\"}}");
    host.put(&format!("{STORE}/bin/{MANIFEST}"), &manifest);
    host.put(&format!("{STORE}/bin/firecracker"), "abc");
    host.put(&format!("{STORE}/bin/jailer"), "");
    host.put(
        "/etc/passwd",
        "root:x:0:0:root:/root:/bin/bash\njsvm:x:990:989::/nonexistent:/usr/sbin/nologin\n",
    );
    host
}

/// The failure of the check on `host`, as the agent's log line prints it.
fn fails(host: &Host) -> String {
    start_check(host, Path::new(DRIVER), Path::new(STORE))
        .unwrap_err()
        .to_string()
}

/// Asserts that a host that meets every point of the check passes, and that the result names
/// the cgroup mount and the `actions` cgroup the VM runtime puts its leases in, and becomes the
/// runtime's provision with no CPUs yet. Catches a check that fails a good host, and one that
/// hands the runtime another cgroup than the one the crun runtime makes its leases in.
#[test]
fn a_host_that_meets_every_point_passes_and_names_the_leases_cgroup() {
    let passed = start_check(&good(), Path::new(DRIVER), Path::new(STORE)).unwrap();
    assert_eq!(
        passed,
        Passed {
            cgroup_mount: PathBuf::from("/cg"),
            cgroup_parent: "/unit.slice/agent.service/actions".to_owned(),
        }
    );
    let provision = passed.provision();
    assert_eq!(provision.cgroup_mount, PathBuf::from("/cg"));
    assert_eq!(provision.cgroup_parent, "/unit.slice/agent.service/actions");
    assert_eq!(provision.cpu_millis, 0);
}

/// Asserts that a host whose KVM device cannot be opened fails the `kvm` check with the
/// reason the host gave, and one that answers another API version fails it naming both
/// versions. Catches a backend offered on a host where Firecracker cannot start.
#[test]
fn kvm_that_is_missing_or_speaks_another_version_fails_the_kvm_check() {
    let mut host = good();
    host.kvm = Err("/dev/kvm cannot be opened: No such file or directory".to_owned());
    assert_eq!(
        fails(&host),
        "kvm: /dev/kvm cannot be opened: No such file or directory"
    );
    host.kvm = Ok(11);
    assert_eq!(fails(&host), "kvm: KVM_GET_API_VERSION answered 11, not 12");
}

/// Asserts that an agent whose cgroup cannot be placed, a host without cgroup version 2 at the
/// mount, and a unit whose cgroup does not offer one of `memory`, `cpu` or `pids` (each of
/// them alone, and two together) fail the `cgroup` check, each naming what is missing and
/// where. Catches leases that cannot be bounded or counted being offered VMs.
#[test]
fn a_cgroup_that_cannot_hold_the_leases_fails_the_cgroup_check() {
    let mut host = good();
    host.cgroups = Err("the agent runs in the root cgroup: its unit needs Delegate=yes".to_owned());
    assert_eq!(
        fails(&host),
        "cgroup: the agent runs in the root cgroup: its unit needs Delegate=yes"
    );

    let mut host = good();
    host.remove("/cg/cgroup.controllers");
    assert_eq!(
        fails(&host),
        "cgroup: /cg/cgroup.controllers cannot be read, so cgroup version 2 is not mounted \
         there: not found"
    );

    let mut host = good();
    host.remove("/cg/unit.slice/agent.service/cgroup.controllers");
    assert_eq!(
        fails(&host),
        "cgroup: /cg/unit.slice/agent.service/cgroup.controllers cannot be read: not found"
    );

    for controller in CONTROLLERS {
        let mut host = good();
        let offered: Vec<&str> = CONTROLLERS
            .into_iter()
            .filter(|other| *other != controller)
            .collect();
        host.put(
            "/cg/unit.slice/agent.service/cgroup.controllers",
            &offered.join(" "),
        );
        assert_eq!(
            fails(&host),
            format!(
                "cgroup: /cg/unit.slice/agent.service/cgroup.controllers does not offer \
                 {controller}: the agent's unit needs Delegate=yes"
            )
        );
    }
    host.put("/cg/unit.slice/agent.service/cgroup.controllers", "cpu io");
    assert_eq!(
        fails(&host),
        "cgroup: /cg/unit.slice/agent.service/cgroup.controllers does not offer memory, pids: \
         the agent's unit needs Delegate=yes"
    );
}

/// Asserts that a manifest that is missing or is not the two hashes fails the `manifest`
/// check, a binary that is missing fails the check of its own name, and a binary whose
/// SHA-256 differs from the manifest's fails it naming both hashes; a manifest hash in
/// upper case still matches. Catches a Firecracker or jailer swapped on the host being run as
/// root.
#[test]
fn a_manifest_or_binary_that_does_not_match_fails_its_check() {
    let manifest = format!("{STORE}/bin/{MANIFEST}");
    let mut host = good();
    host.remove(&manifest);
    assert_eq!(fails(&host), format!("manifest: {manifest}: not found"));
    host.put(&manifest, "{\"firecracker\": \"aa\"}");
    assert_eq!(
        fails(&host),
        format!("manifest: {manifest}: missing field `jailer` at line 1 column 21")
    );

    let mut host = good();
    host.remove(&format!("{STORE}/bin/firecracker"));
    assert_eq!(
        fails(&host),
        format!("firecracker: {STORE}/bin/firecracker: not found")
    );

    let mut host = good();
    host.remove(&format!("{STORE}/bin/jailer"));
    assert_eq!(
        fails(&host),
        format!("jailer: {STORE}/bin/jailer: not found")
    );

    let mut host = good();
    host.put(&format!("{STORE}/bin/firecracker"), "abd");
    assert_eq!(
        fails(&host),
        format!(
            "firecracker: {STORE}/bin/firecracker: its SHA-256 is \
             a52d159f262b2c6ddb724a61840befc36eb30c88877a4030b65cbe86298449c9, and manifest.json \
             says {ABC}"
        )
    );

    let mut host = good();
    host.put(&format!("{STORE}/bin/jailer"), "x");
    assert_eq!(
        fails(&host),
        format!(
            "jailer: {STORE}/bin/jailer: its SHA-256 is \
             2d711642b726b04401627ca9fbac32f5c8530fb1903cc4db02258717921a4881, and manifest.json \
             says {EMPTY}"
        )
    );

    let mut host = good();
    let upper = ABC.to_uppercase();
    host.put(
        &manifest,
        &format!("{{\"firecracker\": \"{upper}\", \"jailer\": \"{EMPTY}\", \"extra\": 1}}"),
    );
    assert!(start_check(&host, Path::new(DRIVER), Path::new(STORE)).is_ok());
}

/// Asserts that a host without the driver, without the guest image's manifest or with one that
/// does not name an image, or without the kernel or the root disk, fails the `driver` or
/// `image` check, each naming the missing file and the package that installs it. Catches an
/// agent that exits at every start of its unit when its flags are on before its payload is
/// installed, and one that offers VMs it cannot boot.
#[test]
fn a_missing_payload_file_fails_its_check_naming_the_file() {
    let mut host = good();
    host.remove(DRIVER);
    assert_eq!(
        fails(&host),
        "driver: /usr/bin/js-vmm is missing: --vm-driver names the js-vmm binary, which the \
         js-vm-payload package installs"
    );

    let manifest = format!("{STORE}/base/manifest.json");
    let mut host = good();
    host.remove(&manifest);
    assert_eq!(
        fails(&host),
        "image: /store/base/manifest.json cannot be read: not found; the js-vm-payload package \
         installs the guest image there"
    );
    host.put(&manifest, "{}");
    assert_eq!(
        fails(&host),
        "image: /store/base/manifest.json: not an image manifest: missing field `name` at line 1 \
         column 2"
    );
    host.put(&manifest, "{\"name\": \"Guest\"}");
    assert_eq!(
        fails(&host),
        "image: /store/base/manifest.json: the name of a guest image must be 1 to 56 bytes of \
         a-z, 0-9, dot, underscore and dash, starting with a letter or digit"
    );

    for name in IMAGE_FILES {
        let mut host = good();
        host.remove(&format!("{STORE}/base/{name}"));
        assert_eq!(
            fails(&host),
            format!(
                "image: /store/base/{name} is missing: the js-vm-payload package installs the \
                 guest image there"
            )
        );
    }
}

/// Asserts that a host whose user database cannot be read, has no `jsvm`, has one with a
/// uid or gid that is 0 or not a number, or has the name only as another user's prefix fails
/// the `user` check naming why. Catches a Firecracker started as root, or as a user the host
/// does not have.
#[test]
fn a_missing_or_root_vm_user_fails_the_user_check() {
    let mut host = good();
    host.remove("/etc/passwd");
    assert_eq!(fails(&host), "user: /etc/passwd cannot be read: not found");
    host.put(
        "/etc/passwd",
        "root:x:0:0::/root:/bin/sh\njsvmx:x:5:5::/:/bin/false\n",
    );
    assert_eq!(fails(&host), "user: /etc/passwd has no user jsvm");
    host.put("/etc/passwd", "jsvm:x:0:989::/:/bin/false\n");
    assert_eq!(fails(&host), "user: user jsvm has id 0, which is root's");
    host.put("/etc/passwd", "jsvm:x:990:0::/:/bin/false\n");
    assert_eq!(fails(&host), "user: user jsvm has id 0, which is root's");
    host.put("/etc/passwd", "jsvm:x:abc:989::/:/bin/false\n");
    assert_eq!(
        fails(&host),
        "user: /etc/passwd: the entry of jsvm has no numeric uid and gid"
    );
    host.put("/etc/passwd", "jsvm:x\n");
    assert_eq!(
        fails(&host),
        "user: /etc/passwd: the entry of jsvm has no numeric uid and gid"
    );
}

/// Asserts that a cgroup named `firecracker` at the mount's root fails the
/// `firecracker-cgroup` check, naming it. Catches the jailer moving Firecracker into a cgroup
/// another service owns and bounds.
#[test]
fn a_firecracker_cgroup_at_the_root_fails_its_check() {
    let mut host = good();
    host.present.insert(PathBuf::from("/cg/firecracker"));
    assert_eq!(
        fails(&host),
        "firecracker-cgroup: /cg/firecracker exists: the jailer would move Firecracker into it; \
         remove it"
    );
}

/// Asserts that the checks run in the order the design lists them: a host that fails several of
/// them reports the first, and once that is fixed the next (`kvm`, `driver`, `image`, `jailer`,
/// `user`). Catches a log line that names a later check while an earlier one
/// also fails, which a fix of the named one would not clear.
#[test]
fn the_first_failing_check_is_the_one_reported() {
    let mut host = good();
    host.kvm = Ok(1);
    host.remove(DRIVER);
    host.remove(&format!("{STORE}/base/vmlinux"));
    host.remove(&format!("{STORE}/bin/jailer"));
    host.remove("/etc/passwd");
    host.present.insert(PathBuf::from("/cg/firecracker"));
    let mut order = vec![fails(&host)];
    host.kvm = Ok(KVM_API_VERSION);
    order.push(fails(&host));
    host.put(DRIVER, "js-vmm");
    order.push(fails(&host));
    host.put(&format!("{STORE}/base/vmlinux"), "vmlinux");
    order.push(fails(&host));
    host.put(&format!("{STORE}/bin/jailer"), "");
    order.push(fails(&host));
    let checks: Vec<&str> = order
        .iter()
        .map(|line| line.split(':').next().unwrap_or_default())
        .collect();
    assert_eq!(checks, ["kvm", "driver", "image", "jailer", "user"]);
}

/// Asserts that a failure prints as its check, a colon and the reason, which the agent's log
/// line carries. Catches a changed format that would hide which check failed.
#[test]
fn an_unavailable_names_its_check_first() {
    let why = Unavailable {
        check: "kvm",
        why: "no device".to_owned(),
    };
    assert_eq!(why.to_string(), "kvm: no device");
}
