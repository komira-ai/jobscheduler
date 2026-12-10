//! The open-file budget of the runs, from the host's limits as the agent reads them once at
//! start: `kern.maxfiles` and `kern.maxfilesperproc` (`/usr/sbin/sysctl`, run through the
//! agent's command runner, [`read_host`]), and the agent's own hard `RLIMIT_NOFILE`, which the
//! supervisor inherits and cannot raise once it dropped root ([`of_host`]). The arithmetic is
//! [`js_mac_pool::open_files::budget`]'s, tested on every platform.

use std::num::NonZeroU32;

use js_mac_pool::open_files::{HostFiles, OpenFiles, budget};
use rustix::process::{Resource, getrlimit};

use crate::facts::CommandRunner;
use crate::mac_accounts::Slots;

/// The program the limits are read with, by its absolute path.
pub(crate) const SYSCTL: &str = "/usr/sbin/sysctl";

/// Its arguments: both limits, each printed as a number on a line of its own.
pub(crate) const SYSCTL_ARGS: [&str; 3] = ["-n", "kern.maxfiles", "kern.maxfilesperproc"];

/// The host's open-file limits, as `runner` runs [`SYSCTL`] with [`SYSCTL_ARGS`].
///
/// # Errors
///
/// The text names `--native-accounts`, the command and why: it did not run, or it printed
/// something other than the two limits.
pub(crate) fn read_host(runner: &dyn CommandRunner) -> Result<HostFiles, String> {
    let said = runner
        .run(SYSCTL, &SYSCTL_ARGS)
        .and_then(|text| HostFiles::parse(&text).map_err(|why| why.to_string()));
    said.map_err(|why| {
        format!(
            "--native-accounts: {SYSCTL} {}: {why}",
            SYSCTL_ARGS.join(" ")
        )
    })
}

/// The budget of each run's processes on a host with the limits `host`, shared over `slots`,
/// held to this process's own hard limit.
///
/// # Errors
///
/// The text names `--native-account-range`: its slots leave each process of a run fewer open
/// files than the floor.
pub(crate) fn of_host(host: HostFiles, slots: Slots) -> Result<OpenFiles, String> {
    let own = getrlimit(Resource::Nofile).maximum;
    let slots = NonZeroU32::new(slots.count())
        .ok_or_else(|| "--native-account-range: no slot".to_owned())?;
    budget(host, own, slots).map_err(|why| format!("--native-account-range: {why}"))
}
