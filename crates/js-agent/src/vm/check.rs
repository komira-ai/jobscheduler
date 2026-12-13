//! The start check of the Linux VM backend (`docs/design/vm-leases-linux.md`, 1.4). It runs
//! once, when the agent starts with `--vm-driver` and `--vm-store`, and only reads. The
//! backend is offered when every check passes; when one fails the agent logs which, and what
//! it found missing, reports no `vm.*` key and runs its containers as before. A host whose VM
//! files (js-agent's amd64 package installs the driver at `/usr/bin/js-vmm` and the store, with
//! Firecracker and the guest image, at `/var/lib/js-vm`) are not installed therefore runs, and
//! names the first file it lacks, rather than exiting. The arm64 package carries no VM file, so
//! an arm64 agent given the flags fails the `driver` item and serves containers.
//!
//! The checks, in this order:
//!
//! - `kvm`: `/dev/kvm` opens and answers `KVM_GET_API_VERSION` with [`KVM_API_VERSION`];
//! - `cgroup`: the cgroup version 2 file system is mounted and the cgroup the agent runs its
//!   leases in is offered `memory`, `cpu` and `pids` by the unit's cgroup (the agent enables
//!   them in the leases' cgroup itself when it opens its runtime, which a unit without
//!   `Delegate=yes` cannot);
//! - `driver`: the driver `--vm-driver` names is there;
//! - `image`: `<store>/base/manifest.json` is an image manifest (its name and digest make the
//!   reference the hello reports) and `<store>/base` holds the image's [`IMAGE_FILES`];
//! - `manifest`, `firecracker` and `jailer`: `<store>/bin/manifest.json` names the SHA-256
//!   of `<store>/bin/firecracker` and `<store>/bin/jailer`, and both files match;
//! - `user`: the VM user [`VM_USER`] exists, below no id 0;
//! - `firecracker-cgroup`: the cgroup mount holds no cgroup named `firecracker`, the one the
//!   jailer would move Firecracker into.
//!
//! The host is read through [`VmHostFacts`], so a test gives the check a host of its own;
//! [`super::SystemFacts`] is this machine.

use std::fmt;
use std::io;
use std::path::{Path, PathBuf};

use sha2::{Digest as _, Sha256};

use super::Provision;
use super::image::{image_of, manifest_of};

/// The answer of `KVM_GET_API_VERSION` the backend runs on: the one stable value the kernel
/// has given since 2.6.22.
pub const KVM_API_VERSION: i32 = 12;

/// The unprivileged user every VM's Firecracker runs as.
pub const VM_USER: &str = "jsvm";

/// The file in `<store>/bin` that names the SHA-256 of the Firecracker and jailer binaries.
pub const MANIFEST: &str = "manifest.json";

/// The user database the VM user is looked up in.
pub const PASSWD_FILE: &str = crate::cli_runtime::PASSWD_FILE;

/// The files of the guest image the driver boots, in `<store>/base` beside its manifest.
pub const IMAGE_FILES: [&str; 2] = ["vmlinux", "rootfs.ext4"];

/// The package that installs the driver and the store's files.
pub const PACKAGE: &str = "js-agent's amd64 package";

/// The cgroup the jailer moves Firecracker into when it is given no parent, below the cgroup
/// mount's root.
pub const FIRECRACKER_CGROUP: &str = "firecracker";

/// The controllers the leases' cgroup needs, as the cgroup files name them.
pub const CONTROLLERS: [&str; 3] = ["memory", "cpu", "pids"];

/// Where the agent keeps its leases' cgroups.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CgroupPlace {
    /// The cgroup version 2 mount.
    pub mount: PathBuf,
    /// The unit's cgroup, relative to the mount, starting with `/`: what the agent runs in.
    pub root: String,
    /// The cgroup the leases' cgroups are made in, in the same form.
    pub actions: String,
}

/// What the start check reads of the host.
pub trait VmHostFacts: Send + Sync {
    /// The answer of `KVM_GET_API_VERSION` on `/dev/kvm`.
    ///
    /// # Errors
    ///
    /// The device cannot be opened, or the call fails; the text says why.
    fn kvm_api_version(&self) -> Result<i32, String>;

    /// Where the agent's cgroups are.
    ///
    /// # Errors
    ///
    /// The agent's own cgroup cannot be read or is the root's; the text says why.
    fn cgroups(&self) -> Result<CgroupPlace, String>;

    /// The bytes of the file at `path`.
    ///
    /// # Errors
    ///
    /// The file cannot be read.
    fn read(&self, path: &Path) -> io::Result<Vec<u8>>;

    /// Whether anything is at `path` (a link is not followed).
    fn exists(&self, path: &Path) -> bool;
}

/// The start check that failed, and why.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Unavailable {
    /// The check's name: `kvm`, `cgroup`, `driver`, `image`, `manifest`, `firecracker`,
    /// `jailer`, `user` or `firecracker-cgroup`.
    pub check: &'static str,
    /// What was found.
    pub why: String,
}

impl Unavailable {
    fn new(check: &'static str, why: impl Into<String>) -> Self {
        Self {
            check,
            why: why.into(),
        }
    }
}

impl fmt::Display for Unavailable {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}: {}", self.check, self.why)
    }
}

impl std::error::Error for Unavailable {}

/// What the check found that the backend is made with.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Passed {
    /// The cgroup version 2 mount.
    pub cgroup_mount: PathBuf,
    /// The agent's lease parent cgroup, relative to the mount, starting with `/`.
    pub cgroup_parent: String,
}

impl Passed {
    /// What the VM runtime is given: the cgroups, and no CPUs yet ([`super::VmSettings::sized_for`]).
    pub fn provision(self) -> Provision {
        Provision {
            cgroup_mount: self.cgroup_mount,
            cgroup_parent: self.cgroup_parent,
            cpu_millis: 0,
        }
    }
}

/// The two hashes of `<store>/bin/manifest.json`.
#[derive(serde::Deserialize)]
struct Manifest {
    firecracker: String,
    jailer: String,
}

/// Runs every check of the module on `facts`, for the driver `driver` and the VM store `store`.
///
/// # Errors
///
/// The first check that fails ([`Unavailable`]).
pub fn start_check(
    facts: &dyn VmHostFacts,
    driver: &Path,
    store: &Path,
) -> Result<Passed, Unavailable> {
    kvm(facts)?;
    let place = cgroups(facts)?;
    if !facts.exists(driver) {
        return Err(Unavailable::new(
            "driver",
            format!(
                "{} is missing: --vm-driver names the js-vmm binary, which {PACKAGE} installs",
                driver.display()
            ),
        ));
    }
    image(facts, store)?;
    binaries(facts, &store.join("bin"))?;
    user(facts)?;
    let taken = place.mount.join(FIRECRACKER_CGROUP);
    if facts.exists(&taken) {
        return Err(Unavailable::new(
            "firecracker-cgroup",
            format!(
                "{} exists: the jailer would move Firecracker into it; remove it",
                taken.display()
            ),
        ));
    }
    Ok(Passed {
        cgroup_mount: place.mount,
        cgroup_parent: place.actions,
    })
}

/// The store's guest image: its manifest makes a reference, and its files are there.
fn image(facts: &dyn VmHostFacts, store: &Path) -> Result<(), Unavailable> {
    let fail = |why: String| Unavailable::new("image", why);
    let path = manifest_of(store);
    let bytes = facts.read(&path).map_err(|why| {
        fail(format!(
            "{} cannot be read: {why}; {PACKAGE} installs the guest image there",
            path.display()
        ))
    })?;
    image_of(&path, &bytes).map_err(fail)?;
    let base = store.join("base");
    let missing = IMAGE_FILES
        .iter()
        .map(|name| base.join(name))
        .find(|file| !facts.exists(file));
    match missing {
        None => Ok(()),
        Some(file) => Err(fail(format!(
            "{} is missing: {PACKAGE} installs the guest image there",
            file.display()
        ))),
    }
}

/// `/dev/kvm` opens and speaks the API version the backend runs on.
fn kvm(facts: &dyn VmHostFacts) -> Result<(), Unavailable> {
    match facts.kvm_api_version() {
        Err(why) => Err(Unavailable::new("kvm", why)),
        Ok(KVM_API_VERSION) => Ok(()),
        Ok(other) => Err(Unavailable::new(
            "kvm",
            format!("KVM_GET_API_VERSION answered {other}, not {KVM_API_VERSION}"),
        )),
    }
}

/// Where a cgroup of `place` is on the file system: `relative` starts with `/`.
fn dir_of(place: &CgroupPlace, relative: &str) -> PathBuf {
    place.mount.join(relative.trim_start_matches('/'))
}

/// Cgroup version 2 is mounted and the unit's cgroup offers the controllers the leases need.
fn cgroups(facts: &dyn VmHostFacts) -> Result<CgroupPlace, Unavailable> {
    let fail = |why: String| Unavailable::new("cgroup", why);
    let place = facts.cgroups().map_err(fail)?;
    let top = place.mount.join("cgroup.controllers");
    if let Err(why) = facts.read(&top) {
        return Err(fail(format!(
            "{} cannot be read, so cgroup version 2 is not mounted there: {why}",
            top.display()
        )));
    }
    let offered = dir_of(&place, &place.root).join("cgroup.controllers");
    let text = facts
        .read(&offered)
        .map_err(|why| fail(format!("{} cannot be read: {why}", offered.display())))?;
    let text = String::from_utf8_lossy(&text);
    let have: Vec<&str> = text.split_whitespace().collect();
    let missing: Vec<&str> = CONTROLLERS
        .into_iter()
        .filter(|controller| !have.contains(controller))
        .collect();
    match missing.is_empty() {
        true => Ok(place),
        false => Err(fail(format!(
            "{} does not offer {}: the agent's unit needs Delegate=yes",
            offered.display(),
            missing.join(", ")
        ))),
    }
}

/// The SHA-256 of `bytes`, as lowercase hex.
fn sha256_hex(bytes: &[u8]) -> String {
    hex::encode(Sha256::digest(bytes))
}

/// The manifest, and both binaries it names, match.
fn binaries(facts: &dyn VmHostFacts, bin: &Path) -> Result<(), Unavailable> {
    let path = bin.join(MANIFEST);
    let fail = |why: String| Unavailable::new("manifest", format!("{}: {why}", path.display()));
    let text = facts.read(&path).map_err(|why| fail(why.to_string()))?;
    let manifest: Manifest = serde_json::from_slice(&text).map_err(|why| fail(why.to_string()))?;
    let wanted = [
        ("firecracker", manifest.firecracker),
        ("jailer", manifest.jailer),
    ];
    for (name, hash) in wanted {
        let file = bin.join(name);
        let named = |why: String| Unavailable::new(name, format!("{}: {why}", file.display()));
        let bytes = facts.read(&file).map_err(|why| named(why.to_string()))?;
        let found = sha256_hex(&bytes);
        if !found.eq_ignore_ascii_case(hash.trim()) {
            return Err(named(format!(
                "its SHA-256 is {found}, and {MANIFEST} says {}",
                hash.trim()
            )));
        }
    }
    Ok(())
}

/// The VM user is in the user database, with an id above 0.
fn user(facts: &dyn VmHostFacts) -> Result<(), Unavailable> {
    let fail = |why: String| Unavailable::new("user", why);
    let text = facts
        .read(Path::new(PASSWD_FILE))
        .map_err(|why| fail(format!("{PASSWD_FILE} cannot be read: {why}")))?;
    let text = String::from_utf8_lossy(&text);
    let entry = text
        .lines()
        .map(|line| line.split(':').collect::<Vec<_>>())
        .find(|fields| fields.first() == Some(&VM_USER));
    let Some(fields) = entry else {
        return Err(fail(format!("{PASSWD_FILE} has no user {VM_USER}")));
    };
    let id = |at: usize| fields.get(at).and_then(|text| text.parse::<u32>().ok());
    match (id(2), id(3)) {
        (Some(uid), Some(gid)) if uid != 0 && gid != 0 => Ok(()),
        (Some(_), Some(_)) => Err(fail(format!("user {VM_USER} has id 0, which is root's"))),
        _ => Err(fail(format!(
            "{PASSWD_FILE}: the entry of {VM_USER} has no numeric uid and gid"
        ))),
    }
}

#[cfg(test)]
#[path = "check_tests.rs"]
pub(crate) mod tests;

#[cfg(test)]
#[path = "check_payload_tests.rs"]
mod payload_tests;
