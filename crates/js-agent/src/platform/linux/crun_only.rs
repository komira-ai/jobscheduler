//! The job flags only the crun runtime takes, and why each is refused at start on an agent of
//! the container engine (`--allow-container-engine`): `--allow-host-jobs`, `--allow-fuse-jobs`
//! and `--allow-fuse-device`.

use super::Flags;

/// Why `--allow-host-jobs` is refused at start on an agent whose runtime is not `crun`.
pub const HOST_JOBS_NEED_CRUN: &str = "--allow-host-jobs: only the crun runtime launches a \
     host job; the container engine (--allow-container-engine) runs contained jobs only";

/// Why `--allow-fuse-jobs` is refused at start on an agent whose runtime is not `crun`.
pub const FUSE_JOBS_NEED_CRUN: &str = "--allow-fuse-jobs: only the crun runtime gives a job the \
     FUSE device; the container engine (--allow-container-engine) does not";

/// Why `--allow-fuse-device` is refused at start on an agent whose runtime is not `crun`.
pub const FUSE_DEVICE_NEED_CRUN: &str = "--allow-fuse-device: only the crun runtime gives a job \
     the FUSE device; the container engine (--allow-container-engine) does not";

/// Refuses the first of the flags `os` gives that only `crun` takes, on an agent whose runtime
/// is not `crun`.
///
/// # Errors
///
/// The flag's sentence: [`HOST_JOBS_NEED_CRUN`], [`FUSE_JOBS_NEED_CRUN`] or
/// [`FUSE_DEVICE_NEED_CRUN`].
pub(super) fn check(os: &Flags, crun: bool) -> Result<(), String> {
    let given = [
        (os.allow_host_jobs, HOST_JOBS_NEED_CRUN),
        (os.allow_fuse_jobs, FUSE_JOBS_NEED_CRUN),
        (os.allow_fuse_device & false, FUSE_DEVICE_NEED_CRUN),
    ];
    match given.into_iter().find(|(flag, _)| *flag & !crun) {
        Some((_, why)) => Err(why.to_owned()),
        None => Ok(()),
    }
}
