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

use std::io;
use std::path::{Component, Path, PathBuf};

use super::tree::Os;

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

/// The mount points of `listed` at or below `home`, relative to it (the home itself is the
/// empty path), the deepest first. Compared by component, as the table spells the paths: a
/// home's sibling whose name starts with the home's is not below it, and a path that steps
/// up (`..`) is not taken as below anything. A point listed twice (a filesystem mounted over
/// another) is kept twice: each unmount takes one.
fn below(home: &Path, listed: &[PathBuf]) -> Vec<PathBuf> {
    let mut found: Vec<PathBuf> = listed
        .iter()
        .filter_map(|point| point.strip_prefix(home).ok())
        .filter(|inner| {
            inner
                .components()
                .all(|part| matches!(part, Component::Normal(_)))
        })
        .map(Path::to_path_buf)
        .collect();
    found.sort_by(|a, b| {
        let depth = |path: &Path| path.components().count();
        depth(b).cmp(&depth(a)).then_with(|| a.cmp(b))
    });
    found
}

/// Checks that `at` is a directory and not a link.
fn directory(at: &Path) -> io::Result<()> {
    match std::fs::symlink_metadata(at)?.is_dir() {
        true => Ok(()),
        false => Err(io::Error::other(format!(
            "{} is not a directory (a link is never followed)",
            at.display()
        ))),
    }
}

/// Checks that `home` and every directory below it down to `home/inner` is a directory and
/// not a link ([`directory`]).
///
/// # Errors
/// One of them is not, or could not be examined.
fn through_directories(home: &Path, inner: &Path) -> io::Result<()> {
    let mut at = home.to_path_buf();
    directory(&at)?;
    for name in inner {
        at.push(name);
        directory(&at)?;
    }
    Ok(())
}

/// Unmounts every filesystem mounted at or below `home`, the deepest first, through `os`. A
/// refusal does not stop the others. `home` is first resolved to the path the mount table
/// spells (a directory above it may be a link, as `/var` is on macOS), and refused if it is
/// a link itself; a home that cannot be resolved (gone already, or a path through a file) has nothing this step can unmount,
/// and the removal that follows says what is wrong with it.
///
/// # Errors
/// The home is a link, the mount table could not be read, or a mount point was not
/// unmounted (each is named).
pub(super) fn unmount_in(os: &dyn Os, home: &Path) -> Result<(), String> {
    let Ok(resolved) = std::fs::canonicalize(home) else {
        return Ok(());
    };
    // Resolving follows a link at the home itself too: such a home is refused, never read
    // as the directory it points to.
    if std::fs::symlink_metadata(home).is_ok_and(|meta| meta.file_type().is_symlink()) {
        return Err(format!(
            "{} is a link: nothing is unmounted through it",
            home.display()
        ));
    }
    let home = resolved.as_path();
    let table = os
        .mounts()
        .map_err(|why| format!("reading the mount table: {why}"))?;
    let mut failed = Vec::new();
    for inner in below(home, &table) {
        // `home` itself for the empty path, with no separator put after it.
        let point: PathBuf = home.join(&inner).components().collect();
        if let Err(why) = through_directories(home, &inner).and_then(|()| os.unmount(&point)) {
            failed.push(format!("unmounting {}: {why}", point.display()));
        }
    }
    match failed.is_empty() {
        true => Ok(()),
        false => Err(failed.join("; ")),
    }
}

#[cfg(test)]
mod tests;
