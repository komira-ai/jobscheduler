//! What the Linux driver makes of a job's mounts (`docs/design/vm-leases-linux.md`, section
//! 9.4): the mount table the guest reads, and the size of the image of each `READ_ONLY`
//! mount.
//!
//! An image is made by `mkfs.ext4 -d <directory>`, which does not grow the image and fails
//! when the files do not fit. [`measure`] walks the directory without following a link and
//! without reading a file, and [`image_bytes`] and [`inode_count`] size the image from what
//! it found, in 4 KiB blocks (the block size the image is made with):
//!
//! - a file takes its size rounded up to blocks, a long link (60 bytes or more, the size of
//!   a short link's room in its inode) one block, and a directory twice its entries (24
//!   bytes for `.` and `..`, and for each name 8 bytes and the name, to a multiple of 4)
//!   rounded up to blocks, and at least one: a directory that grows over a block is a hash
//!   tree whose leaves are about half full;
//! - the inode tables take 256 bytes for each inode, and the image has one inode for each
//!   entry and 32 more (the file system's reserved inodes and the root);
//! - a sixteenth of the data and 512 blocks are added for the file system's own tables and
//!   the maps of large files.
//!
//! The default count of inodes of `mkfs.ext4` comes from the image's size (one for each 4
//! KiB to 16 KiB of it, by the host's `mke2fs.conf`), which a tree of many small files
//! outruns, so the count is given.

use std::io;
use std::path::Path;

use js_guest::mounts::{GuestMount, GuestMountMode, MountTable};
use js_vm_lease::{VmMount, VmMountMode};

/// The block size of an image of a mount.
pub const BLOCK_BYTES: u64 = 4096;

/// The bytes of an inode.
pub(crate) const INODE_BYTES: u64 = 256;

/// The length from which a link's target takes a block of its own.
pub(crate) const LONG_LINK_BYTES: u64 = 60;

/// The bytes of a directory's `.` and `..`.
const DOT_ENTRIES_BYTES: u64 = 24;

/// The inodes added to one for each entry: the reserved inodes and the root.
const SPARE_INODES: u64 = 32;

/// The blocks added to every image.
const SPARE_BLOCKS: u64 = 512;

/// What a directory tree takes, as [`measure`] counts it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct TreeSize {
    /// The 4 KiB blocks of the files, the long links and the directories.
    pub blocks: u64,
    /// The files, links and directories below the root, which is not counted.
    pub entries: u64,
}

/// The mount table of `mounts`: what the guest reads in `mounts.json`.
#[must_use]
pub fn table_of(mounts: &[VmMount]) -> MountTable {
    let mode = |mount: &VmMount| match mount.mode {
        VmMountMode::ReadOnly { .. } => GuestMountMode::ReadOnly,
        VmMountMode::ReadWrite => GuestMountMode::ReadWrite,
    };
    MountTable {
        mounts: mounts
            .iter()
            .map(|mount| GuestMount {
                index: mount.index,
                target: mount.target.clone(),
                mode: mode(mount),
                no_exec: mount.no_exec,
            })
            .collect(),
    }
}

/// What the tree below `root` takes. No link is followed and no file is read.
///
/// # Errors
///
/// A directory cannot be listed or an entry cannot be examined; the text names the path.
pub fn measure(root: &Path) -> io::Result<TreeSize> {
    let at = |path: &Path| {
        let shown = path.display().to_string();
        move |e: io::Error| io::Error::new(e.kind(), format!("{shown}: {e}"))
    };
    let mut size = TreeSize::default();
    let mut dirs = vec![root.to_owned()];
    while let Some(dir) = dirs.pop() {
        let mut bytes = DOT_ENTRIES_BYTES;
        for entry in std::fs::read_dir(&dir).map_err(at(&dir))? {
            let entry = entry.map_err(at(&dir))?;
            // Does not follow a link.
            let meta = entry.metadata().map_err(at(&entry.path()))?;
            let kind = meta.file_type();
            bytes += (8 + entry.file_name().len() as u64).next_multiple_of(4);
            size.entries += 1;
            if kind.is_dir() {
                dirs.push(entry.path());
            } else if kind.is_file() {
                size.blocks += meta.len().div_ceil(BLOCK_BYTES);
            } else if kind.is_symlink() && meta.len() >= LONG_LINK_BYTES {
                size.blocks += 1;
            }
        }
        size.blocks += (2 * bytes).div_ceil(BLOCK_BYTES).max(1);
    }
    Ok(size)
}

/// The inodes the image of a tree of `size` is made with.
#[must_use]
pub fn inode_count(size: &TreeSize) -> u64 {
    size.entries + SPARE_INODES
}

/// The bytes of the sparse file the image of a tree of `size` is made in.
#[must_use]
pub fn image_bytes(size: &TreeSize) -> u64 {
    let tables = (inode_count(size) * INODE_BYTES).div_ceil(BLOCK_BYTES);
    (size.blocks + tables + size.blocks / 16 + SPARE_BLOCKS) * BLOCK_BYTES
}

#[cfg(test)]
#[path = "lease_linux_mounts_tests.rs"]
mod tests;
