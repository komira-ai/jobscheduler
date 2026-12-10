//! `kbf-guest serve` in a Linux guest: the run's disks, the dial to the host, and the reboot
//! that ends the run (docs/design/vm-leases-linux.md, sections 2.4 and 2.5).
//!
//! The order of one boot is: mount the inputs disk read-only, format the outputs disk and
//! mount it read-write, then serve the host (by dialing it over virtio sockets, or on a
//! Unix socket), and, for the dial only, sync, unmount the run's mounts and the outputs and
//! reboot once the command's run is over. A Unix socket is served as on a Mac and the guest is
//! not rebooted: only the dial is the Linux guest's own boot.
//!
//! For the dial the guest reads the run's mount table (`mounts.json`, [`js_guest::mounts`])
//! from the inputs disk at start, and makes the mounts of the run, then the working
//! directory, when it gets `Run`: after the request has passed its own checks and before its
//! working directory is resolved and its command started. A table that cannot be read or a
//! mount that fails refuses the run as a bad request, and the connection stays for the next.

use std::io;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::time::Duration;

use js_guest::mounts::{GuestMount, GuestMountMode, MountTable, drive_id, outputs_dir};
use js_guest::vsock;
use js_guest::wire::TOKEN_LEN;

use crate::guest_system::GuestSystem;
use crate::serve::{self, ServeArgs, Transport};

/// How many times the host is dialed for one connection before the agent gives up.
pub(crate) const DIAL_ATTEMPTS: u32 = 60;

/// How long the agent waits before it dials again, which gives a host that listens a
/// little later time to start.
pub(crate) const DIAL_PAUSE: Duration = Duration::from_millis(500);

/// Binds a Unix socket path, as [`serve::bind`] does.
pub(crate) type Bind = Box<dyn Fn(&Path) -> Result<UnixListener, String>>;

/// The directory of the guest's disks by drive id; the VMM gives a drive's id as its serial.
const DISKS_BY_ID: &str = "/dev/disk/by-id";

/// How the agent reaches the host and waits between tries.
///
/// The three are trait objects, so that `serve` is one function whatever a test or the real
/// guest puts in them.
pub(crate) struct Links {
    /// Binds the Unix socket of the `--unix-socket` transport.
    pub(crate) bind: Bind,
    /// Dials the port of the host.
    pub(crate) dial: Box<dyn FnMut(u32) -> io::Result<UnixStream>>,
    /// Waits [`DIAL_PAUSE`] between two tries.
    pub(crate) pause: Box<dyn FnMut()>,
}

impl Links {
    /// The links of a real guest.
    pub(crate) fn real() -> Self {
        Self::real_pausing(DIAL_PAUSE)
    }

    /// The links of a real guest that waits `pause` between two dials.
    pub(crate) fn real_pausing(pause: Duration) -> Self {
        Links {
            bind: Box::new(serve::bind),
            dial: Box::new(vsock::connect_host),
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
pub(crate) fn serve(
    system: &dyn GuestSystem,
    args: ServeArgs,
    token: [u8; TOKEN_LEN],
    links: &mut Links,
) -> Result<(), String> {
    prepare_disks(system, &args)?;
    match args.transport {
        Transport::Unix(socket) => {
            serve::serve_on(&(links.bind)(&socket)?, token, args.inputs, args.outputs)
        }
        Transport::Vsock(port) => {
            let table =
                MountTable::read(&args.inputs).map_err(|e| format!("reading the mount table: {e}"));
            let mut mounts = RunMounts::new(system, table, &args.outputs, args.workdir.as_deref());
            let mut agent = serve::agent(
                token,
                args.inputs.clone(),
                args.outputs.clone(),
                args.workdir.clone(),
            )
            .ending_with_the_run();
            let mut dialed = false;
            agent
                .serve_accepted_preparing(
                    || {
                        if dialed {
                            (links.pause)();
                        }
                        dialed = true;
                        dial_retrying(&mut || (links.dial)(port), &mut links.pause, DIAL_ATTEMPTS)
                    },
                    &mut || mounts.prepare(),
                )
                .map_err(|e| format!("dialing the host on vsock port {port}: {e}"))?;
            end_boot(system, &args.outputs, &mounts.mounted)
        }
    }
}

/// Mounts the inputs disk read-only, then formats the outputs disk and mounts it
/// read-write, each when its device was given. Nothing dials before both are done.
fn prepare_disks(system: &dyn GuestSystem, args: &ServeArgs) -> Result<(), String> {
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

/// The mounts and the working directory of one run, made when the guest gets `Run`.
struct RunMounts<'a> {
    system: &'a dyn GuestSystem,
    /// The run's table, or why it could not be read.
    table: Result<MountTable, String>,
    outputs: &'a Path,
    workdir: Option<&'a Path>,
    /// The targets mounted so far, in the order they were mounted.
    mounted: Vec<PathBuf>,
    /// What the first attempt came to: a later request is given the same answer, so that
    /// the mounts are made once however many requests are refused before the command.
    made: Option<Result<(), String>>,
}

impl<'a> RunMounts<'a> {
    fn new(
        system: &'a dyn GuestSystem,
        table: Result<MountTable, String>,
        outputs: &'a Path,
        workdir: Option<&'a Path>,
    ) -> Self {
        Self {
            system,
            table,
            outputs,
            workdir,
            mounted: Vec::new(),
            made: None,
        }
    }

    /// Makes the run's mounts, parents first, then the working directory (which a mount may
    /// have given already), the first time it is called; later calls repeat the answer.
    fn prepare(&mut self) -> Result<(), String> {
        if let Some(made) = &self.made {
            return made.clone();
        }
        let made = self.make();
        self.made = Some(made.clone());
        made
    }

    fn make(&mut self) -> Result<(), String> {
        let table = self.table.clone()?;
        for mount in table.in_order() {
            self.mount(mount)
                .map_err(|e| format!("mounting {} at {}: {e}", mount.index, mount.target))?;
            self.mounted.push(PathBuf::from(&mount.target));
        }
        if let Some(workdir) = self.workdir {
            self.system
                .make_dirs(workdir)
                .map_err(|e| format!("the working directory: {e}"))?;
        }
        Ok(())
    }

    /// One mount: a read-only disk found by its drive id, or a new directory of the outputs
    /// disk bound read-write.
    fn mount(&self, mount: &GuestMount) -> Result<(), String> {
        let target = Path::new(&mount.target);
        self.system.make_dirs(target)?;
        match mount.mode {
            GuestMountMode::ReadOnly => {
                let device =
                    Path::new(DISKS_BY_ID).join(format!("virtio-{}", drive_id(mount.index)));
                self.system.mount_read_only(&device, target, mount.no_exec)
            }
            GuestMountMode::ReadWrite => {
                let source = self.outputs.join(outputs_dir(mount.index));
                self.system.make_dirs(&source)?;
                self.system.bind(&source, target)
            }
        }
    }
}

/// Dials with `dial` up to `attempts` times, calling `pause` between two tries, and returns
/// the first connection or the last error.
fn dial_retrying(
    dial: &mut dyn FnMut() -> io::Result<UnixStream>,
    pause: &mut dyn FnMut(),
    attempts: u32,
) -> io::Result<UnixStream> {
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

/// Ends the boot once the command's run has been reported: syncs, unmounts the run's mounts
/// in the reverse of the order they were made, then the outputs, and reboots. The mounts go
/// first: a bind of a directory of the outputs disk held at its target keeps the disk busy,
/// and the host copies the outputs from a disk that was cleanly unmounted. A sync or an
/// unmount that fails is reported and the reboot still runs, since the reboot unmounts what
/// is left and a guest that stays up would hold the host's wait for the VM to end until its
/// limit.
fn end_boot(system: &dyn GuestSystem, outputs: &Path, mounted: &[PathBuf]) -> Result<(), String> {
    if let Err(e) = system.sync() {
        eprintln!("kbf-guest: sync: {e}");
    }
    for target in mounted.iter().rev().map(PathBuf::as_path).chain([outputs]) {
        if let Err(e) = system.umount(target) {
            eprintln!("kbf-guest: unmounting {}: {e}", target.display());
        }
    }
    system
        .reboot()
        .map_err(|e| format!("rebooting the guest: {e}"))
}

#[cfg(test)]
#[path = "serve_linux_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "serve_linux_mounts_tests.rs"]
mod mounts_tests;
