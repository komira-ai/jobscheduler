//! The mount table of a Linux VM run (`docs/design/vm-leases-linux.md`, section 9.4): the file
//! `mounts.json` that the host's helper writes into the root of the inputs disk, and that the
//! guest agent reads at start and makes its mounts from when it gets `Run`.
//!
//! Each `READ_ONLY` mount of the job is a read-only disk of its own, whose drive id is
//! `inputs-<index>` ([`drive_id`]). The job's one `READ_WRITE` mount is the directory
//! `m/<index>` of the outputs disk ([`outputs_dir`]), bound at its target.
//!
//! # How the guest finds a disk
//!
//! By its place among the drives, never by its id. Firecracker does not give a drive's id to
//! the guest: the serial of each of its virtio block devices is made of the device and inode
//! numbers of the file behind it on the host, so `/dev/disk/by-id/virtio-<serial>` names no
//! drive id. It attaches the drives in the order `vm.json` lists them, the root first, and with
//! `pci=off` the guest kernel names the devices in that order: `/dev/vda`, `/dev/vdb`, and on
//! ([`device`]). The host lists the [`DRIVES`] first, in their order, then one drive for each
//! `READ_ONLY` mount, in the order of the table it writes from the same mounts
//! ([`MountTable::position`]).
//!
//! A table is checked when it is read ([`MountTable::check`]): the guest never mounts at a
//! target that is not a plain absolute path, at or below its own mount points (`/inputs`,
//! `/outputs`), twice at one target, or for more mounts than the VM has disks.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

/// The table's file name in the root of the inputs disk.
pub const MOUNTS_FILE: &str = "mounts.json";

/// The most `READ_ONLY` mounts a run has: each is a disk, and the VM has a fixed number.
pub const MAX_READ_ONLY: usize = 8;

/// The guest's own mount points, at and below which no job mount may be.
pub const RESERVED_TARGETS: [&str; 2] = ["/inputs", "/outputs"];

/// The drives every Linux VM has, by drive id, in the order the host lists them in
/// `vm.json`: the read-only root, its writable layer, the seed disk holding the token, the
/// inputs disk and the outputs disk. The job's `READ_ONLY` mounts follow them.
pub const DRIVES: [&str; 5] = ["rootfs", "overlay", "seed", "inputs", "outputs"];

/// The guest's device of the drive at `position` (from 0) of `vm.json`, named as the kernel
/// names virtio block devices: `/dev/vda` to `/dev/vdz`, then `/dev/vdaa`, `/dev/vdab`, and on.
#[must_use]
pub fn device(position: usize) -> PathBuf {
    const LETTERS: &[u8; 26] = b"abcdefghijklmnopqrstuvwxyz";
    let mut name = Vec::new();
    let mut n = position;
    loop {
        name.push(LETTERS[n % 26]);
        if n < 26 {
            break;
        }
        n = n / 26 - 1;
    }
    name.reverse();
    PathBuf::from(format!("/dev/vd{}", String::from_utf8_lossy(&name)))
}

/// The drive id of the disk of the `READ_ONLY` mount with index `index`.
#[must_use]
pub fn drive_id(index: u32) -> String {
    format!("inputs-{index}")
}

/// The directory of the outputs disk bound at the target of the `READ_WRITE` mount with index
/// `index`, relative to the disk's root.
#[must_use]
pub fn outputs_dir(index: u32) -> String {
    format!("m/{index}")
}

/// How the guest makes one mount.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum GuestMountMode {
    /// The disk [`drive_id`], at [`MountTable::position`], mounted read-only.
    ReadOnly,
    /// The directory [`outputs_dir`] of the outputs disk, bound read-write.
    ReadWrite,
}

/// One mount of the table.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GuestMount {
    /// The mount's place in the job's mounts.
    pub index: u32,
    /// Where the guest makes it: a plain absolute path.
    pub target: String,
    /// What is mounted there.
    pub mode: GuestMountMode,
    /// Whether it is mounted `noexec`.
    #[serde(default)]
    pub no_exec: bool,
}

/// The mounts of one run, in the job's order.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct MountTable {
    /// The mounts.
    #[serde(default)]
    pub mounts: Vec<GuestMount>,
}

/// Why a table is not one the guest mounts.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum TableError {
    /// The file could not be read.
    #[error("reading {path}: {why}")]
    Read {
        /// The file.
        path: String,
        /// The system's words.
        why: String,
    },
    /// The file is not a table.
    #[error("{path} is not a mount table: {why}")]
    Parse {
        /// The file.
        path: String,
        /// The decoder's words.
        why: String,
    },
    /// A target is not a plain absolute path (empty, relative, an empty, `.` or `..`
    /// component, a NUL byte, or `/` itself).
    #[error("mount {index}: target {target:?} is not a plain absolute path")]
    Target {
        /// The mount's index.
        index: u32,
        /// Its target.
        target: String,
    },
    /// A target is at or below one of the guest's own mount points.
    #[error("mount {index}: target {target:?} is at or below the guest's {reserved}")]
    Reserved {
        /// The mount's index.
        index: u32,
        /// Its target.
        target: String,
        /// The mount point.
        reserved: &'static str,
    },
    /// Two mounts have one index or one target.
    #[error("mount {index}: its index or its target {target:?} is another mount's too")]
    Twice {
        /// The second mount's index.
        index: u32,
        /// Its target.
        target: String,
    },
    /// More `READ_ONLY` mounts than the VM has disks for, or more than one `READ_WRITE` one.
    #[error(
        "{read_only} read-only and {read_write} read-write mounts: at most {MAX_READ_ONLY} and 1"
    )]
    TooMany {
        /// The `READ_ONLY` mounts.
        read_only: usize,
        /// The `READ_WRITE` mounts.
        read_write: usize,
    },
}

/// Whether `target` is `/` followed by one or more plain names.
fn plain_absolute(target: &str) -> bool {
    let Some(rest) = target.strip_prefix('/') else {
        return false;
    };
    !target.contains('\0')
        && rest
            .split('/')
            .all(|c| !c.is_empty() && c != "." && c != "..")
}

impl MountTable {
    /// Reads the table in the directory `inputs` (the mount point of the inputs disk). A
    /// directory with no table is a run with no mounts: an inputs disk an earlier helper made
    /// has none.
    ///
    /// # Errors
    /// The file is there and cannot be read, is not a table, or breaks a rule of
    /// [`MountTable::check`].
    pub fn read(inputs: &Path) -> Result<Self, TableError> {
        let path = inputs.join(MOUNTS_FILE);
        let shown = path.display().to_string();
        let text = match std::fs::read(&path) {
            Ok(text) => text,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Self::default()),
            Err(e) => {
                return Err(TableError::Read {
                    path: shown,
                    why: e.to_string(),
                });
            }
        };
        let table: Self = serde_json::from_slice(&text).map_err(|e| TableError::Parse {
            path: shown,
            why: e.to_string(),
        })?;
        table.check()?;
        Ok(table)
    }

    /// Checks the rules of the [module](self).
    ///
    /// # Errors
    /// The first rule a mount breaks.
    pub fn check(&self) -> Result<(), TableError> {
        let mut seen: Vec<(u32, &str)> = Vec::new();
        for mount in &self.mounts {
            let (index, target) = (mount.index, mount.target.as_str());
            if !plain_absolute(target) {
                return Err(TableError::Target {
                    index,
                    target: target.to_owned(),
                });
            }
            let at = Path::new(target);
            if let Some(reserved) = RESERVED_TARGETS.iter().find(|r| at.starts_with(r)) {
                return Err(TableError::Reserved {
                    index,
                    target: target.to_owned(),
                    reserved,
                });
            }
            if seen.iter().any(|(i, t)| *i == index || *t == target) {
                return Err(TableError::Twice {
                    index,
                    target: target.to_owned(),
                });
            }
            seen.push((index, target));
        }
        let count = |mode| self.mounts.iter().filter(|m| m.mode == mode).count();
        let (read_only, read_write) = (
            count(GuestMountMode::ReadOnly),
            count(GuestMountMode::ReadWrite),
        );
        if read_only > MAX_READ_ONLY || read_write > 1 {
            return Err(TableError::TooMany {
                read_only,
                read_write,
            });
        }
        Ok(())
    }

    /// The mounts in the order they are made: by target, so that a parent is made before a
    /// mount below it.
    #[must_use]
    pub fn in_order(&self) -> Vec<&GuestMount> {
        let mut mounts: Vec<&GuestMount> = self.mounts.iter().collect();
        mounts.sort_by(|a, b| Path::new(&a.target).cmp(Path::new(&b.target)));
        mounts
    }

    /// The place in `vm.json` of the disk of the `READ_ONLY` mount `index`: after the
    /// [`DRIVES`] and after the disks of the `READ_ONLY` mounts the table lists before it. For
    /// an index the table does not list, the place after every `READ_ONLY` mount's disk.
    #[must_use]
    pub fn position(&self, index: u32) -> usize {
        let before = self.mounts.iter().take_while(|m| m.index != index);
        DRIVES.len()
            + before
                .filter(|m| m.mode == GuestMountMode::ReadOnly)
                .count()
    }

    /// The `READ_WRITE` mount, if the run has one.
    #[must_use]
    pub fn put(&self) -> Option<&GuestMount> {
        let mut put = self.mounts.iter();
        put.find(|m| m.mode == GuestMountMode::ReadWrite)
    }
}

#[cfg(test)]
#[path = "mounts_tests.rs"]
mod tests;
