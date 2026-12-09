//! The open-file budget of the runs, from the host's limits as the agent reads them once at
//! start: `kern.maxfiles` and `kern.maxfilesperproc` (`sysctl`), and the agent's own hard
//! `RLIMIT_NOFILE`, which the supervisor inherits and cannot raise once it dropped root. The
//! arithmetic is [`js_mac_pool::open_files::budget`]'s, tested on every platform.

use std::io;
use std::num::NonZeroU32;

use js_mac_pool::open_files::{HostFiles, OpenFiles, budget};
use rustix::process::{Resource, getrlimit};

use crate::mac_accounts::Slots;

/// The budget of each run's processes on this Mac, shared over `slots`.
///
/// # Errors
///
/// The text names the flag at fault: `--native-accounts` when the kernel does not answer a
/// limit, `--native-account-range` when its slots leave each process of a run fewer open files
/// than the floor.
pub(crate) fn of_host(slots: Slots) -> Result<OpenFiles, String> {
    let read = |name| sysctl(name).map_err(|why| format!("--native-accounts: {name:?}: {why}"));
    let host = HostFiles {
        max_files: read(c"kern.maxfiles")?,
        max_files_per_proc: read(c"kern.maxfilesperproc")?,
    };
    let own = getrlimit(Resource::Nofile).maximum;
    let slots = NonZeroU32::new(slots.count())
        .ok_or_else(|| "--native-account-range: no slot".to_owned())?;
    budget(host, own, slots).map_err(|why| format!("--native-account-range: {why}"))
}

/// The integer sysctl `name`; a negative answer (which the kernel never gives) is 0.
fn sysctl(name: &std::ffi::CStr) -> io::Result<u64> {
    let mut value: libc::c_int = 0;
    let mut len: libc::size_t = size_of::<libc::c_int>();
    // SAFETY: the name is NUL-terminated; `value` is a `c_int` and `len` its size, both live
    // locals the call writes and keeps neither of; nothing is set (null new value of length 0).
    let done = unsafe {
        libc::sysctlbyname(
            name.as_ptr(),
            (&raw mut value).cast(),
            &raw mut len,
            std::ptr::null_mut(),
            0,
        )
    };
    if done != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(u64::try_from(value).unwrap_or(0))
}
