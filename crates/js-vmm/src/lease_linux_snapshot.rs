//! The private copy of a `READ_ONLY` mount's directory that the mount's image is made from
//! (`docs/design/vm-leases-linux.md`, section 9.4).
//!
//! `mkfs.ext4 -d` runs as root and walks the directory it is given by its path, entering
//! each directory by name. A job that can write in its mount's directory could put a link in
//! the place of the directory, or of one below it, after the agent looked the directory up,
//! and the tool, as root, would copy what the link points at into the image the job's VM
//! reads. The driver therefore never gives the tool the mount's directory: [`snapshot`]
//! copies it first into a directory of the run that only the helper's user can enter, and
//! the tool is given the copy, in which nothing else writes.
//!
//! The copy never follows a link. The source is opened from `/`, one name at a time, each
//! with `O_NOFOLLOW`, so a link anywhere in its path refuses the copy (the agent gives a path
//! it resolved, which has none). Below it every entry is opened from its directory's
//! descriptor with `O_NOFOLLOW`, and what the open descriptor is decides what is copied: a
//! directory is entered through that descriptor, a file is read from it, and a link (the
//! open fails with `ELOOP`) is made again as a link with its text, which the guest resolves
//! within its own disks. A pipe is opened without waiting and refused; a socket, which
//! cannot be opened, is refused. Each entry keeps its owner, its mode, and its access and
//! modification times, and two names of one file stay two names of one copy, as the tool
//! itself keeps them. Extended attributes are not copied.
//!
//! A file is copied as far as the size it had when it was opened, and no further: the copy
//! has that size, and a file the job grows during the copy is cut there (a start never waits
//! on a file that grows without end, and what a job writes in its mount while it starts is
//! no part of any one moment of the tree). A file that shrinks is copied as far as it goes,
//! and its copy keeps the size it was opened with, the rest a hole. Only the data of a file
//! is copied, as `SEEK_DATA` and `SEEK_HOLE` find it: a hole stays a hole, so a sparse file
//! takes its written blocks and not its size.
//!
//! The copies of one boot are bounded by a [`Budget`], charged before anything is made: an
//! inode, and the bytes of each entry (its inode's room in the image, a directory's block, a
//! long link's block, and the whole blocks of a file's data); and, before each image's file
//! is made, what the image's file system writes for itself ([`Budget::image`]). The budget is the disk the job
//! books, but never more than half of what the VM store has free, since the image made of a
//! copy takes about as much again; when the job books none, it is that half. Inodes are
//! bounded by half the store's free inodes. A copy that would pass either stops at once, and
//! the error names the limit, the bytes (or inodes) and the entry (or the image).

use std::collections::BTreeMap;
use std::collections::btree_map::Entry;
use std::ffi::OsStr;
use std::fs::{DirBuilder, File, Metadata};
use std::io::{self, Read};
use std::os::fd::{AsFd, BorrowedFd, OwnedFd};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt};
use std::path::{Component, Path, PathBuf};

use rustix::fs::{
    AtFlags, CWD, Dir, Gid, Mode, OFlags, SeekFrom, Timespec, Timestamps, Uid, chownat, futimens,
    linkat, mkdirat, openat, readlinkat, seek, symlinkat, utimensat,
};
use rustix::io::Errno;

use crate::lease_linux_host::FreeSpace;
use crate::lease_linux_mounts::{BLOCK_BYTES, INODE_BYTES, LONG_LINK_BYTES};

/// The directory of the copy below its holder: the directory the image is made from.
const TREE: &str = "tree";

/// How a directory of the source's path is passed through: never through a link.
const STEP: OFlags = OFlags::PATH
    .union(OFlags::DIRECTORY)
    .union(OFlags::NOFOLLOW)
    .union(OFlags::CLOEXEC);

/// How a directory is opened to be listed or written in.
const LIST: OFlags = OFlags::RDONLY
    .union(OFlags::DIRECTORY)
    .union(OFlags::NOFOLLOW)
    .union(OFlags::CLOEXEC);

/// How an entry of the source is opened: never through a link, without waiting on a pipe,
/// and without making a terminal the helper's own.
const ENTRY: OFlags = OFlags::RDONLY
    .union(OFlags::NOFOLLOW)
    .union(OFlags::NONBLOCK)
    .union(OFlags::NOCTTY)
    .union(OFlags::CLOEXEC);

/// How a link of the source is opened to read its owner and times.
const LINK: OFlags = OFlags::PATH.union(OFlags::NOFOLLOW).union(OFlags::CLOEXEC);

/// How a file of the copy is made: new, never through a link.
const MADE: OFlags = OFlags::WRONLY
    .union(OFlags::CREATE)
    .union(OFlags::EXCL)
    .union(OFlags::NOFOLLOW)
    .union(OFlags::CLOEXEC);

/// The mode the holder and the directories of the copy are made with.
const DIR_MODE: u32 = 0o700;

/// The mode the files of the copy are made with, before they get their source's.
const FILE_MODE: Mode = Mode::from_raw_mode(0o600);

/// The bytes of a block group of an image: 32768 blocks of 4 KiB, one block bitmap's worth.
const GROUP_BYTES: u64 = 32768 * BLOCK_BYTES;

/// What a block group of an image takes for itself: a block bitmap, an inode bitmap and a
/// group descriptor of 64 bytes.
const GROUP_META_BYTES: u64 = 2 * BLOCK_BYTES + 64;

/// The name of the byte limit when it is the disk the job books.
const BOOKED: &str = "the job's booked disk";

/// The name of the byte limit when it is half the store's free space.
const HALF_FREE: &str = "half the free space of the VM store";

/// The name of the inode limit.
const HALF_FREE_INODES: &str = "half the free inodes of the VM store";

/// What the copies of the `READ_ONLY` mounts of one boot may take together, and what they
/// have taken so far.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Budget {
    bytes: Limit,
    inodes: Limit,
}

impl Budget {
    /// The budget of a boot whose job books `booked` bytes of disk (`None`: it books none)
    /// on a store that has `free`: the bytes booked, at most half the free bytes, and half
    /// the free inodes.
    pub(crate) fn new(booked: Option<u64>, free: FreeSpace) -> Self {
        let half = free.bytes / 2;
        let bytes = match booked {
            Some(booked) if booked <= half => Limit::new(BOOKED, booked, "bytes"),
            _ => Limit::new(HALF_FREE, half, "bytes"),
        };
        Self {
            bytes,
            inodes: Limit::new(HALF_FREE_INODES, free.inodes / 2, "inodes"),
        }
    }

    /// Takes what the file system of an image of `bytes` writes for itself beyond the inodes
    /// and blocks of its tree: for each group of 128 MiB, its block and inode bitmaps and its
    /// group descriptor. An image is sized from the lengths of its files, so the image of a
    /// sparse file has as many groups as its length asks, however few blocks it holds.
    pub(crate) fn image(&mut self, bytes: u64) -> io::Result<()> {
        self.bytes
            .take(bytes.div_ceil(GROUP_BYTES).saturating_mul(GROUP_META_BYTES))
    }

    /// Takes one entry: its inode, and `bytes` with the inode's room in the image.
    fn entry(&mut self, bytes: u64) -> io::Result<()> {
        self.inodes.take(1)?;
        self.bytes.take(INODE_BYTES.saturating_add(bytes))
    }
}

/// One limit of a [`Budget`].
#[derive(Debug, PartialEq, Eq)]
struct Limit {
    /// What it is, for an error.
    name: &'static str,
    /// The most the copies may take.
    most: u64,
    /// What they took.
    taken: u64,
    /// What it counts, for an error.
    unit: &'static str,
}

impl Limit {
    fn new(name: &'static str, most: u64, unit: &'static str) -> Self {
        Self {
            name,
            most,
            taken: 0,
            unit,
        }
    }

    /// Takes `more`, or nothing when that passes the limit.
    fn take(&mut self, more: u64) -> io::Result<()> {
        let (taken, unit) = (self.taken.saturating_add(more), self.unit);
        if taken > self.most {
            return Err(io::Error::other(format!(
                "the job's mounts would take {taken} {unit} of the VM store here, more than {} ({} {unit})",
                self.name, self.most
            )));
        }
        self.taken = taken;
        Ok(())
    }
}

/// The holder of the copy of the `READ_ONLY` mount `index`, in the run's directory, beside
/// its image.
pub(crate) fn holder_name(index: u32) -> String {
    format!("inputs-{index}.copy")
}

/// Copies the directory `source` into `<holder>/tree`, charging `budget`, and returns that
/// path. `holder` is made with mode 0700 and must not be there. A copy that fails leaves what
/// it made, which the caller removes with the holder.
///
/// # Errors
///
/// The text names the source, the holder, or the entry below the source that could not be
/// copied: a source that is not a plain absolute path, is missing, or has a link in its path;
/// a holder that is there or cannot be made; an entry that is neither a file, a directory nor
/// a link, that could not be read or copied, or whose copy would pass the budget.
pub(crate) fn snapshot(
    source: &Path,
    holder: &Path,
    budget: &mut Budget,
) -> Result<PathBuf, String> {
    let from = open_source(source).map_err(|e| format!("{}: {e}", source.display()))?;
    let tree = holder.join(TREE);
    let to = make_holder(holder, &tree).map_err(|e| format!("make {}: {e}", holder.display()))?;
    let mut copier = Copier {
        root: to.as_fd(),
        first: BTreeMap::new(),
        budget,
    };
    copier.dir(&from, &to, source, Path::new(""))?;
    Ok(tree)
}

/// The directory `source`, opened from `/` one name at a time, none through a link.
fn open_source(source: &Path) -> io::Result<File> {
    let not_plain = || io::Error::new(io::ErrorKind::InvalidInput, "not a plain absolute path");
    let mut at: Option<OwnedFd> = None;
    for part in source.components() {
        at = Some(match (part, &at) {
            (Component::RootDir, None) => openat(CWD, "/", STEP, Mode::empty())?,
            (Component::Normal(name), Some(dir)) => openat(dir, name, STEP, Mode::empty())?,
            _ => return Err(not_plain()),
        });
    }
    let dir = at.ok_or_else(not_plain)?;
    Ok(File::from(openat(&dir, ".", LIST, Mode::empty())?))
}

/// Makes `holder` (mode 0700) and `tree` in it, and opens `tree`.
fn make_holder(holder: &Path, tree: &Path) -> io::Result<File> {
    DirBuilder::new().mode(DIR_MODE).create(holder)?;
    DirBuilder::new().mode(DIR_MODE).create(tree)?;
    Ok(File::from(openat(CWD, tree, LIST, Mode::empty())?))
}

/// The walk of one copy.
struct Copier<'a> {
    /// The top directory of the copy, which [`Copier::first`] is below.
    root: BorrowedFd<'a>,
    /// For each file of more than one name (its device and inode), the path below the copy's
    /// top directory of its first name copied.
    first: BTreeMap<(u64, u64), PathBuf>,
    /// What the copies of the boot may still take.
    budget: &'a mut Budget,
}

impl Copier<'_> {
    /// Copies the entries of the directory `from` into the directory `to`, then gives `to`
    /// the owner, mode and times of `from`. `shown` is `from`'s path for an error, `rel` its
    /// path below the source.
    fn dir(&mut self, from: &File, to: &File, shown: &Path, rel: &Path) -> Result<(), String> {
        let at = at(shown);
        for name in names(from).map_err(at)? {
            let name = OsStr::from_bytes(&name);
            self.entry(from, to, name, &shown.join(name), &rel.join(name))?;
        }
        from.metadata().and_then(|meta| keep(to, &meta)).map_err(at)
    }

    /// Copies the entry `name` of `from` into `to`.
    fn entry(
        &mut self,
        from: &File,
        to: &File,
        name: &OsStr,
        shown: &Path,
        rel: &Path,
    ) -> Result<(), String> {
        let at = at(shown);
        let opened = match openat(from, name, ENTRY, Mode::empty()) {
            Err(Errno::LOOP) => return copy_link(from, to, name, self.budget).map_err(at),
            opened => File::from(opened.map_err(io::Error::from).map_err(at)?),
        };
        let meta = opened.metadata().map_err(at)?;
        let kind = meta.file_type();
        if kind.is_dir() {
            self.budget.entry(BLOCK_BYTES).map_err(at)?;
            let made = make_dir(to, name).map_err(at)?;
            self.dir(&opened, &made, shown, rel)
        } else if kind.is_file() {
            self.file(opened, &meta, to, name, rel).map_err(at)
        } else {
            Err(at(io::Error::other(
                "neither a file, a directory nor a link",
            )))
        }
    }

    /// Copies the file `from`, of `meta`, as `name` of `to`: a name of a file copied before
    /// is linked to its copy, and takes nothing of the budget.
    fn file(
        &mut self,
        from: File,
        meta: &Metadata,
        to: &File,
        name: &OsStr,
        rel: &Path,
    ) -> io::Result<()> {
        if meta.nlink() > 1 {
            match self.first.entry((meta.dev(), meta.ino())) {
                Entry::Occupied(first) => {
                    return Ok(linkat(self.root, first.get(), to, name, AtFlags::empty())?);
                }
                Entry::Vacant(slot) => {
                    slot.insert(rel.to_owned());
                }
            }
        }
        self.budget.entry(0)?;
        let copy = File::from(openat(to, name, MADE, FILE_MODE)?);
        copy_data(&from, &copy, meta.len(), self.budget)?;
        keep(&copy, meta)
    }
}

/// Copies the data of `from` below `size` into `to`, a new file, at the same offsets, and
/// gives `to` the length `size`: each run of data, as `SEEK_DATA` and `SEEK_HOLE` find it, is
/// charged to `budget` in whole blocks before it is copied, and the holes between are left
/// holes. Data past `size` (a file that grew since `size` was read) is not copied, and a file
/// that shrank is copied as far as it goes.
fn copy_data(from: &File, to: &File, size: u64, budget: &mut Budget) -> io::Result<()> {
    let mut at = 0;
    while at < size {
        let start = match seek(from, SeekFrom::Data(at)) {
            // No data from `at` on: the rest is a hole.
            Err(Errno::NXIO) => break,
            found => found?,
        };
        let end = seek(from, SeekFrom::Hole(start))?.min(size);
        // The next data is past `size`: the file grew after a hole.
        if start >= end {
            break;
        }
        let first = start - start % BLOCK_BYTES;
        budget
            .bytes
            .take(end.next_multiple_of(BLOCK_BYTES) - first)?;
        seek(from, SeekFrom::Start(start))?;
        seek(to, SeekFrom::Start(start))?;
        let (mut data, mut out) = (Read::take(from, end - start), to);
        io::copy(&mut data, &mut out)?;
        at = end;
    }
    to.set_len(size)
}

/// An error of the entry at `shown` (its path below the source's), as its text.
fn at(shown: &Path) -> impl Fn(io::Error) -> String + Copy + '_ {
    move |e| format!("{}: {e}", shown.display())
}

/// The names of the directory `dir`, without `.` and `..`, sorted.
fn names(dir: &File) -> io::Result<Vec<Vec<u8>>> {
    let mut names = Vec::new();
    for entry in Dir::read_from(dir)? {
        let name = entry?.file_name().to_bytes().to_vec();
        if name != b"." && name != b".." {
            names.push(name);
        }
    }
    names.sort();
    Ok(names)
}

/// Makes the directory `name` of `to` and opens it.
fn make_dir(to: &File, name: &OsStr) -> io::Result<File> {
    mkdirat(to, name, Mode::from_raw_mode(DIR_MODE))?;
    Ok(File::from(openat(to, name, LIST, Mode::empty())?))
}

/// Makes the link `name` of `from` again in `to`, with its text, owner and times, charging
/// `budget` for it: a long link takes a block.
fn copy_link(from: &File, to: &File, name: &OsStr, budget: &mut Budget) -> io::Result<()> {
    let target = readlinkat(from, name, Vec::new())?;
    let meta = File::from(openat(from, name, LINK, Mode::empty())?).metadata()?;
    let long = target.as_bytes().len() as u64 >= LONG_LINK_BYTES;
    budget.entry(u64::from(long) * BLOCK_BYTES)?;
    symlinkat(target.as_c_str(), to, name)?;
    let (uid, gid) = (Uid::from_raw(meta.uid()), Gid::from_raw(meta.gid()));
    chownat(to, name, Some(uid), Some(gid), AtFlags::SYMLINK_NOFOLLOW)?;
    Ok(utimensat(
        to,
        name,
        &times(&meta),
        AtFlags::SYMLINK_NOFOLLOW,
    )?)
}

/// Gives the copy `to` the owner, mode and times of `meta`. The owner is set first, since a
/// change of owner clears the set-id bits of the mode.
fn keep(to: &File, meta: &Metadata) -> io::Result<()> {
    std::os::unix::fs::fchown(to, Some(meta.uid()), Some(meta.gid()))?;
    to.set_permissions(std::fs::Permissions::from_mode(meta.mode() & 0o7777))?;
    Ok(futimens(to, &times(meta))?)
}

/// The access and modification times of `meta`.
fn times(meta: &Metadata) -> Timestamps {
    Timestamps {
        last_access: Timespec {
            tv_sec: meta.atime(),
            tv_nsec: meta.atime_nsec(),
        },
        last_modification: Timespec {
            tv_sec: meta.mtime(),
            tv_nsec: meta.mtime_nsec(),
        },
    }
}

#[cfg(test)]
#[path = "lease_linux_snapshot_tests.rs"]
mod tests;
