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

use std::collections::BTreeMap;
use std::collections::btree_map::Entry;
use std::ffi::OsStr;
use std::fs::{DirBuilder, File, Metadata};
use std::io;
use std::os::fd::{AsFd, BorrowedFd, OwnedFd};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt};
use std::path::{Component, Path, PathBuf};

use rustix::fs::{
    AtFlags, CWD, Dir, Gid, Mode, OFlags, Timespec, Timestamps, Uid, chownat, futimens, linkat,
    mkdirat, openat, readlinkat, symlinkat, utimensat,
};
use rustix::io::Errno;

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

/// The holder of the copy of the `READ_ONLY` mount `index`, in the run's directory, beside
/// its image.
pub(crate) fn holder_name(index: u32) -> String {
    format!("inputs-{index}.copy")
}

/// Copies the directory `source` into `<holder>/tree` and returns that path. `holder` is
/// made with mode 0700 and must not be there. A copy that fails leaves what it made, which
/// the caller removes with the holder.
///
/// # Errors
///
/// The text names the source, the holder, or the entry below the source that could not be
/// copied: a source that is not a plain absolute path, is missing, or has a link in its path;
/// a holder that is there or cannot be made; an entry that is neither a file, a directory nor
/// a link, or that could not be read or copied.
pub(crate) fn snapshot(source: &Path, holder: &Path) -> Result<PathBuf, String> {
    let from = open_source(source).map_err(|e| format!("{}: {e}", source.display()))?;
    let tree = holder.join(TREE);
    let to = make_holder(holder, &tree).map_err(|e| format!("make {}: {e}", holder.display()))?;
    let mut copier = Copier {
        root: to.as_fd(),
        first: BTreeMap::new(),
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
            Err(Errno::LOOP) => return copy_link(from, to, name).map_err(at),
            opened => File::from(opened.map_err(io::Error::from).map_err(at)?),
        };
        let meta = opened.metadata().map_err(at)?;
        let kind = meta.file_type();
        if kind.is_dir() {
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
    /// is linked to its copy.
    fn file(
        &mut self,
        mut from: File,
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
        let mut copy = File::from(openat(to, name, MADE, FILE_MODE)?);
        io::copy(&mut from, &mut copy)?;
        keep(&copy, meta)
    }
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

/// Makes the link `name` of `from` again in `to`, with its text, owner and times.
fn copy_link(from: &File, to: &File, name: &OsStr) -> io::Result<()> {
    let target = readlinkat(from, name, Vec::new())?;
    let meta = File::from(openat(from, name, LINK, Mode::empty())?).metadata()?;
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
