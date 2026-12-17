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
//! in its directory, closed, and renamed to its name, which replaces what was there without
//! following it. Whatever a job left at the temporary name (a link, a pipe, a second name
//! of another file) is removed first and the file is made new (`O_EXCL`), so it is never
//! opened. A write that fails removes the temporary file; the files already renamed stay.
//!
//! The put mount of a farm job is a put directory of tierstore's file system, which is not
//! a plain directory: it makes a file only under a name that ends in `.part`, and says that
//! a `.part` name it holds nothing under is not there, where any other such name is a
//! directory (so a file of that name cannot be removed: `EISDIR`); and the rename of a
//! `.part` file to a name without it is the commit that stores the file under its key, which
//! it refuses (`EBUSY`) while the file is still open. So the temporary name ends in `.part`
//! ([`TEMP_NAME`]), and the file is closed before it is renamed. On a plain directory both
//! are a write as before.
//!
//! The calls beneath a descriptor (`openat`, `mkdirat`, `renameat`, `unlinkat`) are
//! `rustix`'s, which take the descriptors by borrow and the names as paths. They are made
//! through [`PutDir`], which the tests also implement as tierstore's put directory does.

use std::fs::{File, OpenOptions};
use std::io;
use std::os::fd::{AsFd as _, BorrowedFd, OwnedFd};
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;

use rustix::fs::{AtFlags, Mode, OFlags, mkdirat, openat, renameat, unlinkat};

use crate::ext4::split_path;

/// The name a file is written under before it is renamed to its own, in its directory. It
/// ends in `.part`, the one ending under which tierstore's put directory makes a file and
/// never commits it (see the module's text).
pub const TEMP_NAME: &str = ".js-vm-copy.part";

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

/// A directory of the put mount, as a write beneath it uses it: the kernel's
/// ([`KernelDir`]), or in the tests one that answers as tierstore's put directory does.
trait PutDir {
    /// The directory `name` of this one, made when it is not there; a link is not followed.
    fn enter(&self, name: &str) -> io::Result<Box<dyn PutDir>>;
    /// Removes the entry `name`, which is not a directory.
    fn unlink(&self, name: &str) -> io::Result<()>;
    /// Makes the file `name`, new and never through a link, and opens it to write.
    fn create(&self, name: &str) -> io::Result<File>;
    /// Renames the entry `from` to `to`, in this directory.
    fn rename(&self, from: &str, to: &str) -> io::Result<()>;
}

/// A directory of the put mount on the kernel's file system: the one the caller opened, or
/// one entered beneath it.
enum KernelDir<'a> {
    /// The caller's.
    Root(BorrowedFd<'a>),
    /// One entered beneath it.
    Entered(OwnedFd),
}

impl KernelDir<'_> {
    /// The directory's descriptor.
    fn fd(&self) -> BorrowedFd<'_> {
        match self {
            Self::Root(fd) => *fd,
            Self::Entered(fd) => fd.as_fd(),
        }
    }
}

impl PutDir for KernelDir<'_> {
    fn enter(&self, name: &str) -> io::Result<Box<dyn PutDir>> {
        let parent = self.fd();
        let entered = match openat(parent, name, DIR_FLAGS, Mode::empty()) {
            Err(rustix::io::Errno::NOENT) => mkdirat(parent, name, DIR_MODE)
                .and_then(|()| openat(parent, name, DIR_FLAGS, Mode::empty())),
            opened => opened,
        }?;
        Ok(Box::new(KernelDir::Entered(entered)))
    }

    fn unlink(&self, name: &str) -> io::Result<()> {
        Ok(unlinkat(self.fd(), name, AtFlags::empty())?)
    }

    fn create(&self, name: &str) -> io::Result<File> {
        Ok(File::from(openat(self.fd(), name, TEMP_FLAGS, FILE_MODE)?))
    }

    fn rename(&self, from: &str, to: &str) -> io::Result<()> {
        Ok(renameat(self.fd(), from, self.fd(), to)?)
    }
}

/// Writes the file `path` (names separated by `/`, none empty, `.` or `..`) beneath `root`:
/// `fill` writes the file's content into a new file made with the caller's file-system ids,
/// which is closed and renamed to its name once `fill` has returned.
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
    write_boxed(&KernelDir::Root(root), path, Box::new(fill))
}

/// What a fill is to [`write_boxed`]: one function body for every caller's fill, so each
/// of its paths counts as run whichever caller ran it.
type Fill<'a> = Box<dyn FnOnce(&mut File) -> Result<(), String> + 'a>;

/// [`write_in`] beneath any [`PutDir`], with the fill boxed.
fn write_boxed(root: &dyn PutDir, path: &str, fill: Fill<'_>) -> Result<(), String> {
    let (dirs, name) = split_path(path).map_err(|e| e.to_string())?;
    // The directory entered last, none while the file is in the root.
    let mut entered: Option<Box<dyn PutDir>> = None;
    for dir_name in dirs {
        let from = entered.as_deref().unwrap_or(root);
        entered = Some(
            from.enter(dir_name)
                .map_err(|e| format!("{dir_name}: {e}"))?,
        );
    }
    let at = entered.as_deref().unwrap_or(root);
    match at.unlink(TEMP_NAME) {
        Err(e) if e.kind() != io::ErrorKind::NotFound => {
            return Err(format!("clear {TEMP_NAME}: {e}"));
        }
        _ => {}
    }
    let mut file = at
        .create(TEMP_NAME)
        .map_err(|e| format!("create {TEMP_NAME}: {e}"))?;
    let filled = fill(&mut file);
    // Closed before the rename: tierstore's put directory refuses to commit a file that is
    // still open.
    drop(file);
    let done = filled.and_then(|()| {
        at.rename(TEMP_NAME, name)
            .map_err(|e| format!("rename {TEMP_NAME} to {name}: {e}"))
    });
    if done.is_err() {
        // The file is the caller's own and nobody else names it; a failure to remove it is
        // the same failure that is reported.
        let _ = at.unlink(TEMP_NAME);
    }
    done
}

#[cfg(test)]
#[path = "lease_linux_put_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "lease_linux_put_tierstore_tests.rs"]
mod tierstore_tests;
