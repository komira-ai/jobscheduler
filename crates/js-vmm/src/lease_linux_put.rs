//! The writes of the outputs into the put mount (`docs/design/vm-leases-linux.md`, section
//! 9.4): each file is written beneath the mount's directory, at its path, without following
//! a link, and a reader of the directory never sees part of a file.
//!
//! The directory of the mount is opened once, before the ids are switched ([`open_dir`]).
//! Each file is then written by [`write_in`] from that descriptor: every directory of its
//! path is opened from the one before it with `O_NOFOLLOW | O_DIRECTORY` (and made, with
//! the caller's file-system ids as its owner, when it is not there), so a link that a job
//! left in the mount is never followed out of it; the file is written under a temporary name
//! in its directory and renamed to its name, which replaces what was there without
//! following it. Whatever a job left at the temporary name (a link, a pipe, a second name
//! of another file) is removed first and the file is made new (`O_EXCL`), so it is never
//! opened. A write that fails removes the temporary file; the files already renamed stay.
//!
//! The calls beneath a descriptor (`openat`, `mkdirat`, `renameat`, `unlinkat`) are made
//! through `libc` here, each in a function of its own: the build's `rustix` is not built with
//! its `fs` feature for this crate.

use std::ffi::{CStr, CString};
use std::fs::{File, OpenOptions};
use std::io;
use std::os::fd::{AsRawFd, BorrowedFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;

use crate::ext4::split_path;

/// The name a file is written under before it is renamed to its own, in its directory.
pub const TEMP_NAME: &str = ".js-vm-copy.tmp";

/// The mode directories are made with, before the umask.
const DIR_MODE: libc::mode_t = 0o755;

/// The mode files are made with, before the umask.
const FILE_MODE: libc::mode_t = 0o644;

/// A libc return value as a result: `-1` is the failure `errno` names.
fn cvt(rc: libc::c_int) -> io::Result<libc::c_int> {
    if rc < 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(rc)
    }
}

/// `name` as a C string. A name with a NUL cannot reach here (a path is checked first);
/// it would be the empty name, which no call accepts.
fn cstr(name: &str) -> CString {
    CString::new(name).unwrap_or_default()
}

/// `openat(2)` of `name` below `dir`, close-on-exec.
fn openat(dir: RawFd, name: &CStr, flags: libc::c_int, mode: libc::c_uint) -> io::Result<OwnedFd> {
    // SAFETY: `name` is a NUL-terminated string that lives through the call and `dir` is an
    // open descriptor of the caller's; `openat` reads no other memory.
    let fd = cvt(unsafe { libc::openat(dir, name.as_ptr(), flags | libc::O_CLOEXEC, mode) })?;
    // SAFETY: `fd` is a descriptor that `openat` has just made and nothing else owns.
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

/// `mkdirat(2)` of `name` below `dir`.
fn mkdirat(dir: RawFd, name: &CStr, mode: libc::mode_t) -> io::Result<()> {
    // SAFETY: as for `openat`: a NUL-terminated name and an open descriptor.
    cvt(unsafe { libc::mkdirat(dir, name.as_ptr(), mode) }).map(drop)
}

/// `renameat(2)` of `from` to `to`, both below `dir`.
fn renameat(dir: RawFd, from: &CStr, to: &CStr) -> io::Result<()> {
    // SAFETY: as for `openat`: two NUL-terminated names and an open descriptor.
    cvt(unsafe { libc::renameat(dir, from.as_ptr(), dir, to.as_ptr()) }).map(drop)
}

/// `unlinkat(2)` of the file `name` below `dir`.
fn unlinkat(dir: RawFd, name: &CStr) -> io::Result<()> {
    // SAFETY: as for `openat`: a NUL-terminated name and an open descriptor.
    cvt(unsafe { libc::unlinkat(dir, name.as_ptr(), 0) }).map(drop)
}

/// The directory `dir` of the put mount, to write beneath.
///
/// # Errors
///
/// The text names the directory: it is not there or is not a directory.
pub fn open_dir(dir: &Path) -> Result<OwnedFd, String> {
    OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_CLOEXEC)
        .open(dir)
        .map(OwnedFd::from)
        .map_err(|e| format!("open {}: {e}", dir.display()))
}

/// The directory `name` of `parent`, made when it is not there; a link is not followed.
fn enter(parent: RawFd, name: &str) -> io::Result<OwnedFd> {
    let name = cstr(name);
    let flags = libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW;
    match openat(parent, &name, flags, 0) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => {
            mkdirat(parent, &name, DIR_MODE)?;
            openat(parent, &name, flags, 0)
        }
        opened => opened,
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
    let (dirs, name) = split_path(path).map_err(|e| e.to_string())?;
    // The directory entered last, none while the file is in the root.
    let mut entered: Option<OwnedFd> = None;
    for dir_name in dirs {
        let from = entered
            .as_ref()
            .map_or(root.as_raw_fd(), AsRawFd::as_raw_fd);
        entered = Some(enter(from, dir_name).map_err(|e| format!("{dir_name}: {e}"))?);
    }
    let at = entered
        .as_ref()
        .map_or(root.as_raw_fd(), AsRawFd::as_raw_fd);
    let temp = cstr(TEMP_NAME);
    match unlinkat(at, &temp) {
        Err(e) if e.kind() != io::ErrorKind::NotFound => {
            return Err(format!("clear {TEMP_NAME}: {e}"));
        }
        _ => {}
    }
    let flags = libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL | libc::O_NOFOLLOW;
    let created =
        openat(at, &temp, flags, FILE_MODE).map_err(|e| format!("create {TEMP_NAME}: {e}"))?;
    let mut file = File::from(created);
    let done = fill(&mut file).and_then(|()| {
        renameat(at, &temp, &cstr(name)).map_err(|e| format!("rename {TEMP_NAME} to {name}: {e}"))
    });
    if done.is_err() {
        // The file is the caller's own and nobody else names it; a failure to remove it is
        // the same failure that is reported.
        let _ = unlinkat(at, &temp);
    }
    done
}

#[cfg(test)]
#[path = "lease_linux_put_tests.rs"]
mod tests;
