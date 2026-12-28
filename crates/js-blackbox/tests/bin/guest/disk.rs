//! The guest's scratch disk: the package's scratch mount point given an XFS file system with
//! project quota, as a farm host's disk is (a crun agent starts no job without one). The disk is
//! an image on a tmpfs of its own, so the guest's root keeps its space.

use std::fs::{self, File};
use std::path::Path;

use nix::mount::{MsFlags, mount};

use crate::system;

/// The tmpfs that holds the disk's image.
const DISK_DIR: &str = "/run/js-blackbox-disk";

/// The disk's image, sparse.
const DISK: &str = "/run/js-blackbox-disk/scratch.xfs";

/// The disk's size.
const DISK_BYTES: u64 = 1 << 30;

/// The package's scratch mount point (`ConditionPathIsMountPoint=` of its unit).
const SCRATCH: &str = "/var/lib/js-agent/scratch";

/// Mounts a tmpfs with the options `options` at `at`, made when missing.
///
/// # Errors
///
/// A line naming the mount point.
pub fn tmpfs(at: &Path, options: &str) -> Result<(), String> {
    fs::create_dir_all(at).map_err(|e| format!("make {}: {e}", at.display()))?;
    mount(
        Some("tmpfs"),
        at,
        Some("tmpfs"),
        MsFlags::MS_NOSUID | MsFlags::MS_NODEV,
        Some(options),
    )
    .map_err(|e| format!("mount a tmpfs at {}: {e}", at.display()))
}

/// Gives the package's scratch mount point an XFS file system mounted with project quota, on a
/// sparse image in a tmpfs of its own, and makes the package's directories on it again.
///
/// # Errors
///
/// A line naming the step that failed.
pub fn scratch_disk() -> Result<(), String> {
    tmpfs(Path::new(DISK_DIR), "size=1200m,mode=0700")?;
    File::create(DISK)
        .and_then(|disk| disk.set_len(DISK_BYTES))
        .map_err(|e| format!("make {DISK}: {e}"))?;
    system::run("/usr/sbin/mkfs.xfs", &["-q", DISK])?;
    // Attached first and mounted by its own name, not with `mount -o loop`: that holds the loop
    // device open for writing while it mounts it, and the guest's kernel, built without
    // CONFIG_BLK_DEV_WRITE_MOUNTED, mounts no device that is open so ("already mounted or mount point busy").
    let attached = system::run("/usr/sbin/losetup", &["--find", "--show", DISK])?;
    system::run(
        "/usr/bin/mount",
        &["-t", "xfs", "-o", "prjquota", attached.trim(), SCRATCH],
    )?;
    system::run(
        "systemd-tmpfiles",
        &["--create", "/usr/lib/tmpfiles.d/js-agent-crun.conf"],
    )
    .map(|_| ())
}
