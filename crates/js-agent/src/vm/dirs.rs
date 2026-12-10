//! [`SystemDirs`]: the host directories of a VM run's mounts, opened as the container
//! runtime opens a job's: the root by its path, the host path beneath it and the `sub_path`
//! beneath that with `openat2` (`RESOLVE_BENEATH`), so a link that leads out of the root is
//! refused (`docs/design/job-rootfs.md`, 4.2).

use std::os::fd::{AsFd as _, AsRawFd as _};
use std::path::{Path, PathBuf};

use js_contain::job_fs::{ResolveError, open_beneath, open_root};

use super::fs::{DirFault, HostDirs};

/// The system's [`HostDirs`].
#[derive(Debug, Clone, Copy, Default)]
pub struct SystemDirs;

/// The fault `why` of opening `path`.
fn fault_of(why: ResolveError) -> DirFault {
    match why {
        ResolveError::Escapes { .. } => DirFault::Escapes(why.to_string()),
        ResolveError::Unavailable { .. } => DirFault::Unavailable(why.to_string()),
    }
}

impl HostDirs for SystemDirs {
    fn open(&self, root: &Path, rest: &Path, sub_path: Option<&Path>) -> Result<PathBuf, DirFault> {
        let root = open_root(root).map_err(fault_of)?;
        let mut opened = open_beneath(root.as_fd(), rest).map_err(fault_of)?;
        if let Some(sub_path) = sub_path {
            opened = open_beneath(opened.as_fd(), sub_path).map_err(fault_of)?;
        }
        // The directory the descriptor holds, as the kernel names it now: every link on the
        // way is read.
        let link = format!("/proc/self/fd/{}", opened.as_raw_fd());
        let unreadable = DirFault::Unavailable(format!("{link} cannot be read"));
        std::fs::read_link(&link).ok().ok_or(unreadable)
    }
}
