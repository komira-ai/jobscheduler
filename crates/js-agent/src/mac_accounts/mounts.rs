//! The filesystems mounted in an account's home, unmounted before the home is removed.
//!
//! The removal of a home never enters another filesystem (`tree`), so a filesystem mounted
//! at or below the home fails it, and the account stays held at [`super::Step::Home`] with
//! the filesystem still mounted, at every later try. A disk image can be attached there by a
//! system service on a job's behalf: komira-ai/kbf#178 saw `xcodebuild` mount the Metal
//! toolchain below `CFFIXED_USER_HOME`, which a native job's is (`<home>/exec/.home`). (With
//! the toolchain installed for the whole system, as on the hosted macOS 26 runner with Xcode
//! 26.6, a Metal compile with that variable set mounts nothing in the home: the system
//! mounts the toolchain in `/private/var/run`.) Measured on the hosted macOS 15 and 26
//! runners: a read-only image attached below a home makes root's own `rm -rf` of the home
//! fail too ("Resource busy").
//!
//! So the retirement unmounts each of them first, deepest first, once the account's
//! processes are ended: nothing of the account can change the home any more, and no other
//! account can enter it (it is the account's, mode 0700). A mount point is unmounted only
//! when the home and every directory from it down to the mount point is a directory, not a
//! link, so that no unmount reaches a filesystem outside the home; the last one is not
//! followed by the unmount either.

#[cfg(not(target_os = "macos"))]
use std::io;
#[cfg(not(target_os = "macos"))]
use std::path::{Path, PathBuf};

// The mount table and the unmount of the system ([`super::tree::System`]): macOS's
// (`getfsstat`, and `unmount` forced and never through a link at the end of the path).
#[cfg(target_os = "macos")]
pub(super) use super::macos::{mounted as table, unmount};

/// The mount table of the system ([`super::tree::System`]) off macOS, where the pool does
/// not run: empty, never an error (the result has the macOS table's type).
#[cfg(not(target_os = "macos"))]
pub(super) fn table() -> io::Result<Vec<PathBuf>> {
    Ok(Vec::new())
}

/// The unmount of the system ([`super::tree::System`]) off macOS, where nothing is mounted
/// for the pool: refused, naming `path`.
///
/// # Errors
/// Always.
#[cfg(not(target_os = "macos"))]
pub(super) fn unmount(path: &Path) -> io::Result<()> {
    Err(io::Error::new(
        io::ErrorKind::Unsupported,
        format!("{}: no unmount off macOS", path.display()),
    ))
}

#[cfg(test)]
mod tests;
