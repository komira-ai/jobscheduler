//! The mount table and `unmount(2)`: what the retirement of an account asks before it
//! removes the account's home, in which a filesystem may be mounted (a disk image a job, or
//! a system service on its behalf, attached below it).

use std::ffi::{CString, OsStr, c_int};
use std::io;
use std::os::unix::ffi::OsStrExt as _;
use std::path::{Path, PathBuf};

/// `MNT_NOFOLLOW` of `<sys/mount.h>`: the last component of the path is not followed if it
/// is a link. The libc crate does not name it. Measured on the hosted macOS 15 and 26
/// runners: `unmount` through a link with it answers `ELOOP`, on the mount point itself it
/// unmounts.
const MNT_NOFOLLOW: c_int = 0x0800_0000;

/// The mount points of every filesystem mounted now (`getfsstat`, `f_mntonname`), as the
/// table spells them (a mount below `/Users` is listed below `/Users`).
///
/// # Errors
/// The table could not be read.
pub(crate) fn mounted() -> io::Result<Vec<PathBuf>> {
    // SAFETY: a null buffer of size 0 asks only for the count of mounted filesystems.
    let count = unsafe { libc::getfsstat(std::ptr::null_mut(), 0, libc::MNT_NOWAIT) };
    let mut room = usize::try_from(count).map_err(|_| io::Error::last_os_error())? + 8;
    loop {
        // SAFETY: `statfs` is plain data, for which all zero bytes is a valid value.
        let mut table = vec![unsafe { std::mem::zeroed::<libc::statfs>() }; room];
        let bytes = c_int::try_from(room * size_of::<libc::statfs>())
            .map_err(|_| io::Error::other("the mount table is too large to read"))?;
        // SAFETY: `table` holds `room` entries, `bytes` long in all, and outlives the call,
        // which writes at most that many bytes into it.
        let filled = unsafe { libc::getfsstat(table.as_mut_ptr(), bytes, libc::MNT_NOWAIT) };
        let filled = usize::try_from(filled).map_err(|_| io::Error::last_os_error())?;
        if filled < room {
            table.truncate(filled);
            return Ok(table
                .iter()
                .map(|entry| mounted_on(&entry.f_mntonname))
                .collect());
        }
        // A filesystem mounted since the count: the table may not have fitted.
        room *= 2;
    }
}

/// The path in `name`, a NUL-terminated `f_mntonname`.
fn mounted_on(name: &[libc::c_char]) -> PathBuf {
    let bytes: Vec<u8> = name
        .iter()
        .map(|&c| c as u8)
        .take_while(|&byte| byte != 0)
        .collect();
    Path::new(OsStr::from_bytes(&bytes)).to_path_buf()
}

/// Unmounts the filesystem mounted at `path`, forced (`MNT_FORCE`: the account's processes
/// are ended, and what still holds a file open on it is a system service's), and refused if
/// `path` ends in a link ([`MNT_NOFOLLOW`]).
///
/// # Errors
/// The unmount was refused or failed.
pub(crate) fn unmount(path: &Path) -> io::Result<()> {
    let path = CString::new(path.as_os_str().as_bytes())?;
    // SAFETY: `path` is NUL-terminated and outlives the call, which keeps nothing of it.
    match unsafe { libc::unmount(path.as_ptr(), libc::MNT_FORCE | MNT_NOFOLLOW) } {
        0 => Ok(()),
        _ => Err(io::Error::last_os_error()),
    }
}
