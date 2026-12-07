//! `kbf-guest serve` in a Linux guest: the run's disks, the dial to the host, and the reboot
//! that ends the run (docs/design/vm-leases-linux.md, sections 2.4 and 2.5).
//!
//! The order of one boot is: mount the inputs disk read-only, format the outputs disk and
//! mount it read-write, then serve the host (by dialing it over virtio sockets, or on a
//! Unix socket), and, for the dial only, sync, unmount the outputs and reboot once the
//! command's run is over. A Unix socket is served as on a Mac and the guest is not rebooted:
//! only the dial is the Linux guest's own boot.

use std::io;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::Path;
use std::time::Duration;

use js_guest::vsock;
use js_guest::wire::TOKEN_LEN;

use crate::guest_system::GuestSystem;
use crate::serve::{self, ServeArgs, Transport};

/// How many times the host is dialed for one connection before the agent gives up.
pub(crate) const DIAL_ATTEMPTS: u32 = 60;

/// How long the agent waits before it dials again, which gives a host that listens a
/// little later time to start.
pub(crate) const DIAL_PAUSE: Duration = Duration::from_millis(500);

/// How the agent reaches the host and waits between tries.
pub(crate) struct Links<B, D, P> {
    /// Binds the Unix socket of the `--unix-socket` transport.
    pub(crate) bind: B,
    /// Dials the port of the host.
    pub(crate) dial: D,
    /// Waits [`DIAL_PAUSE`] between two tries.
    pub(crate) pause: P,
}

/// The links of a real guest, as function pointers.
pub(crate) type RealLinks = Links<
    fn(&Path) -> Result<UnixListener, String>,
    fn(u32) -> io::Result<UnixStream>,
    Box<dyn FnMut()>,
>;

impl RealLinks {
    /// The links of a real guest.
    pub(crate) fn real() -> Self {
        Self::real_pausing(DIAL_PAUSE)
    }

    /// The links of a real guest that waits `pause` between two dials.
    pub(crate) fn real_pausing(pause: Duration) -> Self {
        Links {
            bind: serve::bind,
            dial: vsock::connect_host,
            pause: Box::new(move || std::thread::sleep(pause)),
        }
    }
}

/// Prepares the disks, serves the host over `args.transport` until the command has run, and,
/// for the dial, ends the boot with a reboot.
///
/// # Errors
/// A disk could not be mounted or formatted, the host could not be reached or the socket
/// not bound, or the reboot could not be started.
pub(crate) fn serve<S, B, D, P>(
    system: &S,
    args: ServeArgs,
    token: [u8; TOKEN_LEN],
    links: &mut Links<B, D, P>,
) -> Result<(), String>
where
    S: GuestSystem,
    B: Fn(&Path) -> Result<UnixListener, String>,
    D: FnMut(u32) -> io::Result<UnixStream>,
    P: FnMut(),
{
    prepare_disks(system, &args)?;
    match args.transport {
        Transport::Unix(socket) => {
            serve::serve_on(&(links.bind)(&socket)?, token, args.inputs, args.outputs)
        }
        Transport::Vsock(port) => {
            let mut agent =
                serve::agent(token, args.inputs, args.outputs.clone()).ending_with_the_run();
            let mut dialed = false;
            agent
                .serve_accepted(|| {
                    if dialed {
                        (links.pause)();
                    }
                    dialed = true;
                    dial_retrying(&mut || (links.dial)(port), &mut links.pause, DIAL_ATTEMPTS)
                })
                .map_err(|e| format!("dialing the host on vsock port {port}: {e}"))?;
            end_boot(system, &args.outputs)
        }
    }
}

/// Mounts the inputs disk read-only, then formats the outputs disk and mounts it
/// read-write, each when its device was given. Nothing dials before both are done.
fn prepare_disks<S: GuestSystem>(system: &S, args: &ServeArgs) -> Result<(), String> {
    if let Some(disk) = &args.inputs_disk {
        system
            .mount(disk, &args.inputs, true)
            .map_err(|e| format!("mounting the inputs disk: {e}"))?;
    }
    if let Some(disk) = &args.outputs_disk {
        system
            .mkfs_ext4(disk)
            .map_err(|e| format!("formatting the outputs disk: {e}"))?;
        system
            .mount(disk, &args.outputs, false)
            .map_err(|e| format!("mounting the outputs disk: {e}"))?;
    }
    Ok(())
}

/// Dials with `dial` up to `attempts` times, calling `pause` between two tries, and returns
/// the first connection or the last error.
fn dial_retrying<T>(
    dial: &mut dyn FnMut() -> io::Result<T>,
    pause: &mut dyn FnMut(),
    attempts: u32,
) -> io::Result<T> {
    let mut tried = 1;
    loop {
        match dial() {
            Ok(connection) => return Ok(connection),
            Err(e) if tried >= attempts => return Err(e),
            Err(e) => {
                eprintln!("kbf-guest: dialing the host: {e} (try {tried} of {attempts})");
                tried += 1;
                pause();
            }
        }
    }
}

/// Ends the boot once the command's run has been reported: syncs, unmounts the outputs and
/// reboots. A sync or an unmount that fails is reported and the reboot still runs, since
/// the reboot unmounts what is left and a guest that stays up would hold the host's wait
/// for the VM to end until its limit.
fn end_boot<S: GuestSystem>(system: &S, outputs: &Path) -> Result<(), String> {
    if let Err(e) = system.sync() {
        eprintln!("kbf-guest: sync: {e}");
    }
    if let Err(e) = system.umount(outputs) {
        eprintln!("kbf-guest: unmounting {}: {e}", outputs.display());
    }
    system
        .reboot()
        .map_err(|e| format!("rebooting the guest: {e}"))
}

#[cfg(test)]
#[path = "serve_linux_tests.rs"]
mod tests;
