//! The writes of the outputs into the put mount (`docs/design/vm-leases-linux.md`, section
//! 9.4): each file is written beneath the mount's directory, at its path, without following
//! a link, and a reader of the directory never sees part of a file.
//!
//! The directory of the mount is opened once, before the ids are switched, and not through
//! a link ([`open_dir`]).
//! Each file is then written by [`write_in`] from that descriptor: every directory of its
//! path is opened from the one before it with `O_NOFOLLOW | O_DIRECTORY` (and made, with
//! the caller's file-system ids as its owner, when it is not there), so a link that a job
//! left in the mount is never followed out of it; the file is written under a temporary name
//! in its directory and renamed to its name, which replaces what was there without
//! following it. Whatever a job left at the temporary name (a link, a pipe, a second name
//! of another file) is removed first and the file is made new (`O_EXCL`), so it is never
//! opened. A write that fails removes the temporary file; the files already renamed stay.
//!
//! The calls beneath a descriptor (`openat`, `mkdirat`, `renameat`, `unlinkat`) are
//! `rustix`'s, which take the descriptors by borrow and the names as paths.

use std::fs::{File, OpenOptions};
use std::io;
use std::os::fd::{AsFd, BorrowedFd, OwnedFd};
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;

use rustix::fs::{AtFlags, Mode, OFlags, mkdirat, openat, renameat, unlinkat};

use crate::ext4::split_path;

/// The name a file is written under before it is renamed to its own, in its directory.
pub const TEMP_NAME: &str = ".js-vm-copy.tmp";

/// The mode directories are made with, before the umask.
const DIR_MODE: Mode = Mode::from_raw_mode(0o755);

/// The mode files are made with, before the umask.
const FILE_MODE: Mode = Mode::from_raw_mode(0o644);

/// How a directory of an output's path is opened: never through a link.
const DIR_FLAGS: OFlags = OFlags::RDONLY
    .union(OFlags::DIRECTORY)
    .union(OFlags::NOFOLLOW)
    .union(OFlags::CLOEXEC);

/// How the temporary file is made: new, never through a link.
const TEMP_FLAGS: OFlags = OFlags::WRONLY
    .union(OFlags::CREATE)
    .union(OFlags::EXCL)
    .union(OFlags::NOFOLLOW)
    .union(OFlags::CLOEXEC);

/// The directory `dir` of the put mount, to write beneath. It is opened with `O_NOFOLLOW`,
/// as every directory below it is: a link at `dir` itself is refused, not followed.
///
/// # Errors
///
/// The text names the directory: it is not there, is not a directory, or is a link.
pub fn open_dir(dir: &Path) -> Result<OwnedFd, String> {
    OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC)
        .open(dir)
        .map(OwnedFd::from)
        .map_err(|e| format!("open {}: {e}", dir.display()))
}

/// The directory `name` of `parent`, made when it is not there; a link is not followed.
fn enter(parent: BorrowedFd<'_>, name: &str) -> io::Result<OwnedFd> {
    match openat(parent, name, DIR_FLAGS, Mode::empty()) {
        Err(rustix::io::Errno::NOENT) => {
            mkdirat(parent, name, DIR_MODE)?;
            openat(parent, name, DIR_FLAGS, Mode::empty()).map_err(io::Error::from)
        }
        opened => opened.map_err(io::Error::from),
    }
}

/// Writes the file `path` (names separated by `/`, none empty, `.` or `..`) beneath `root`:
/// `fill` writes the file's content into a new file made with the caller's file-system ids,
/// and it is renamed to its name once `fill` has returned.
///
/// # Errors
///
/// The text says what failed: a name that is not plain, a directory of the path that is a
/// link or a file, something at the temporary name that cannot be removed (a directory), a
/// make or a rename that was refused, or `fill`'s own error. The temporary file is removed.
pub fn write_in(
    root: BorrowedFd<'_>,
    path: &str,
    fill: impl FnOnce(&mut File) -> Result<(), String>,
) -> Result<(), String> {
    write_boxed(root, path, Box::new(fill))
}

/// What a fill is to [`write_boxed`]: one function body for every caller's fill, so each
/// of its paths counts as run whichever caller ran it.
type Fill<'a> = Box<dyn FnOnce(&mut File) -> Result<(), String> + 'a>;

/// [`write_in`], with the fill boxed.
fn write_boxed(root: BorrowedFd<'_>, path: &str, fill: Fill<'_>) -> Result<(), String> {
    let (dirs, name) = split_path(path).map_err(|e| e.to_string())?;
    // The directory entered last, none while the file is in the root.
    let mut entered: Option<OwnedFd> = None;
    for dir_name in dirs {
        let from = entered.as_ref().map_or(root, AsFd::as_fd);
        entered = Some(enter(from, dir_name).map_err(|e| format!("{dir_name}: {e}"))?);
    }
    let at = entered.as_ref().map_or(root, AsFd::as_fd);
    match unlinkat(at, TEMP_NAME, AtFlags::empty()) {
        Err(rustix::io::Errno::NOENT) | Ok(()) => {}
        Err(e) => return Err(format!("clear {TEMP_NAME}: {}", io::Error::from(e))),
    }
    let created = openat(at, TEMP_NAME, TEMP_FLAGS, FILE_MODE)
        .map_err(|e| format!("create {TEMP_NAME}: {}", io::Error::from(e)))?;
    let mut file = File::from(created);
    let done = fill(&mut file).and_then(|()| {
        renameat(at, TEMP_NAME, at, name)
            .map_err(|e| format!("rename {TEMP_NAME} to {name}: {}", io::Error::from(e)))
    });
    if done.is_err() {
        // The file is the caller's own and nobody else names it; a failure to remove it is
        // the same failure that is reported.
        let _ = unlinkat(at, TEMP_NAME, AtFlags::empty());
    }
    done
}

#[cfg(test)]
#[path = "lease_linux_put_tests.rs"]
mod tests;
