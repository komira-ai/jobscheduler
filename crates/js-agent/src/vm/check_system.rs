//! [`SystemFacts`]: the host the start check ([`super::check`]) reads on a real machine. Every
//! method is a straight line over one read or one system call, so a test that points it at a
//! scratch directory runs them all; what the cgroup file names is decided by [`place_of`]. The
//! KVM call on a real KVM device is made by `tests/kvm_device.rs`, which ci.yml runs.

use std::fs::{self, OpenOptions};
use std::io;
use std::os::fd::AsRawFd;
use std::path::{Path, PathBuf};

use js_contain::delegate::{ACTIONS, SUPERVISOR};

use super::check::{CgroupPlace, VmHostFacts};
use crate::crun::CgroupSource;

/// The device the VMM runs on.
pub const KVM_DEVICE: &str = "/dev/kvm";

/// The request number of `KVM_GET_API_VERSION`: `_IO(KVMIO, 0x00)` with `KVMIO` 0xAE.
const KVM_GET_API_VERSION: libc::c_ulong = 0xAE00;

/// This machine: `kvm` is the device node and `cgroups` where the agent's cgroups come from
/// (the same source the crun runtime sets them up from, so the check and the runtime name one
/// cgroup).
#[derive(Debug, Clone)]
pub struct SystemFacts {
    kvm: PathBuf,
    cgroups: CgroupSource,
}

impl SystemFacts {
    /// A host whose KVM device is at `kvm` and whose cgroups come from `cgroups`.
    pub fn new(kvm: impl Into<PathBuf>, cgroups: CgroupSource) -> Self {
        Self {
            kvm: kvm.into(),
            cgroups,
        }
    }

    /// This machine's own: `/dev/kvm` and the cgroups of the agent's unit.
    pub fn system() -> Self {
        Self::new(KVM_DEVICE, CgroupSource::system())
    }
}

/// The cgroups of the process whose `/proc/self/cgroup` text is `own`, below `mount`: the
/// unit's cgroup, which is the parent of the agent's `supervisor` leaf when it runs in one, and
/// the `actions` cgroup the leases are made in (what `js_contain::delegate::delegate` sets up).
///
/// # Errors
///
/// `own` names no cgroup version 2 cgroup, or the agent is in the root cgroup.
pub fn place_of(mount: &Path, own: &str) -> Result<CgroupPlace, String> {
    let cgroup = own
        .lines()
        .find_map(|line| line.strip_prefix("0::"))
        .map(str::trim)
        .ok_or_else(|| "the agent's cgroup is not in cgroup version 2".to_owned())?;
    let root = match cgroup.rsplit_once('/') {
        Some(("", SUPERVISOR)) => "/",
        Some((parent, SUPERVISOR)) => parent,
        _ => cgroup,
    };
    if root == "/" || root.is_empty() {
        return Err("the agent runs in the root cgroup: its unit needs Delegate=yes".to_owned());
    }
    Ok(CgroupPlace {
        mount: mount.to_owned(),
        root: root.to_owned(),
        actions: format!("{}/{ACTIONS}", root.trim_end_matches('/')),
    })
}

/// What `KVM_GET_API_VERSION` answered on the device at `path`: the version it returned, or, when
/// it returned -1, the error text naming the device and `err`, the `errno` the call left.
///
/// # Errors
///
/// `answer` is -1.
pub fn api_answer(path: &Path, answer: libc::c_int, err: io::Error) -> Result<i32, String> {
    match answer {
        -1 => Err(format!(
            "{}: KVM_GET_API_VERSION failed: {err}",
            path.display()
        )),
        version => Ok(version),
    }
}

impl VmHostFacts for SystemFacts {
    fn kvm_api_version(&self) -> Result<i32, String> {
        let device = OpenOptions::new()
            .read(true)
            .write(true)
            .open(&self.kvm)
            .map_err(|why| format!("{} cannot be opened: {why}", self.kvm.display()))?;
        // The request's argument must be 0. `ioctl` is variadic: left out, the kernel reads
        // whatever the argument's register holds, and it answers EINVAL when that is not 0.
        let argument: libc::c_ulong = 0;
        // SAFETY: `KVM_GET_API_VERSION` reads no memory of ours (its argument is the integer 0,
        // not a pointer); the descriptor is open for the whole call, owned by `device`.
        let answer = unsafe { libc::ioctl(device.as_raw_fd(), KVM_GET_API_VERSION as _, argument) };
        api_answer(&self.kvm, answer, io::Error::last_os_error())
    }

    fn cgroups(&self) -> Result<CgroupPlace, String> {
        match &self.cgroups {
            CgroupSource::Fixed(settings) => Ok(CgroupPlace {
                mount: settings.mount.clone(),
                root: settings.root.clone(),
                actions: settings.actions.clone(),
            }),
            CgroupSource::Delegate { mount, own } => {
                let text = fs::read_to_string(own)
                    .map_err(|why| format!("{} cannot be read: {why}", own.display()))?;
                place_of(mount, &text)
            }
        }
    }

    fn read(&self, path: &Path) -> io::Result<Vec<u8>> {
        fs::read(path)
    }

    fn exists(&self, path: &Path) -> bool {
        fs::symlink_metadata(path).is_ok()
    }
}

#[cfg(test)]
#[path = "check_system_tests.rs"]
mod tests;
