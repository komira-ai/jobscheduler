//! The Linux [`VmDriver`]: one Firecracker VM per run, started through Firecracker's jailer
//! by the helper (`js-vmm lease`, which runs as root), commands run in it through the guest
//! agent (`js-guest`) over vsock. The design is `docs/design/vm-leases-linux.md`.
//!
//! # The store
//!
//! ```text
//! <store>/base/                 the guest image directory: vmlinux, rootfs.ext4, manifest.json
//! <store>/bin/firecracker       the Firecracker binary
//! <store>/bin/jailer            the jailer binary
//! <store>/bin/manifest.json     {"firecracker": "<64 hex sha256>", "jailer": "<64 hex sha256>"}
//! <store>/runs/<name>/          one VM's per-run files: clone_base makes them, destroy removes them
//!     overlay.ext4              sparse writable layer of the root, made ext4 by clone_base
//!     seed.img                  4096 bytes: the token as 64 hex digits, a newline, zeros
//!     inputs.ext4               `mkfs.ext4 -d inputs/`, attached read-only
//!     inputs/                   the run's inputs directory
//!     outputs.ext4              sparse file the guest formats and mounts at /outputs
//!     jailer.log                the jailer's and Firecracker's standard error
//! <store>/jail/firecracker/<name>/root/
//!                               the jail the jailer builds: hard links to the kernel, the
//!                               base root disk and the run's disks, `vm.json`, the vsock
//!                               socket `v.sock_5002` the helper listens on, and
//!                               `firecracker.pid`, which the jailer writes
//! ```
//!
//! The store is on one file system, because the jail holds hard links. The files of
//! `<store>/base` must be readable by the VM user: the root disk and the kernel are linked
//! into the jail and never changed in owner, since they are shared by every VM. The disks the
//! guest writes, and the files it reads that are made per run, belong to the VM user.
//! `v.sock_5002` is a Unix socket, so its whole path must fit `sun_path` (108 bytes), or the
//! boot fails.
//!
//! # The end of a run
//!
//! The guest reboots after the command ended and its outputs are on the outputs disk, and
//! `reboot=k` makes Firecracker exit. [`VmDriver::collect`] therefore waits for Firecracker
//! to exit (the stop grace of [`DriverTiming`]) before it reads the outputs disk, which is
//! consistent only then, and it never mounts it: [`ext4::tail_of`] reads it in this process.
//! [`VmDriver::stop`] sends SIGKILL to Firecracker at once, since the runtime's own grace has
//! passed, and deletes the jail, whose device nodes belong to the VM user. It keeps no state
//! the rescue would lack: it finds Firecracker by the pid file in the jail.
//!
//! # Concurrency
//!
//! As the Mac driver ([`crate::lease_system`]): a VM's state is behind locks of its own, and
//! [`VmDriver::kill`] never waits for [`VmDriver::run_command`].

use std::collections::{BTreeMap, BTreeSet};
use std::io;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use js_guest::client::Client;
use js_guest::run::{STDERR, STDOUT};
use js_guest::wire::{End, RunRequest, TOKEN_LEN};
use js_vm_lease::{Collected, ExecEnd, ExecRequest, Step, VmDriver, VmError, VmName, VmSize};

use crate::ext4;
use crate::lease_linux_disks::{
    INPUTS_BYTES, INPUTS_DIR, INPUTS_IMAGE, JAILER_LOG, KERNEL, Layout, OUTPUTS, OUTPUTS_BYTES,
    OVERLAY, OVERLAY_BYTES, PID_FILE, ROOTFS, SEED, VM_JSON, VSOCK, check_name, jailer_argv,
    make_sparse, parse_pid, vm_config, write_seed,
};
use crate::lease_linux_host::VmHost;
use crate::lease_system::{Control, DriverTiming, EXEC_PORT, lock};

/// How much of the jailer's log an error carries.
const LOG_TAIL_BYTES: u64 = 1024;

/// What a booted VM has until it is stopped.
struct Launched {
    token: [u8; TOKEN_LEN],
    listener: UnixListener,
}

#[derive(Default)]
struct VmState {
    launched: Mutex<Option<Launched>>,
    client: Mutex<Option<Client<UnixStream>>>,
    control: Mutex<Control>,
}

/// The driver of the VMs of one store, over the host `H`.
pub struct LinuxDriver<H> {
    host: H,
    store: PathBuf,
    timing: DriverTiming,
    vms: Mutex<BTreeMap<VmName, Arc<VmState>>>,
}

impl<H: VmHost> LinuxDriver<H> {
    /// A driver over `host` for the store at `store`, with the default timing.
    #[must_use]
    pub fn new(host: H, store: PathBuf) -> Self {
        Self {
            host,
            store,
            timing: DriverTiming::default(),
            vms: Mutex::new(BTreeMap::new()),
        }
    }

    /// The same driver with `timing`.
    #[must_use]
    pub fn with_timing(mut self, timing: DriverTiming) -> Self {
        self.timing = timing;
        self
    }

    fn layout(&self, vm: &VmName) -> Layout {
        Layout::new(&self.store, vm)
    }

    fn lookup(&self, vm: &VmName) -> Option<Arc<VmState>> {
        lock(&self.vms).get(vm).cloned()
    }

    fn state(&self, vm: &VmName, step: Step) -> Result<Arc<VmState>, VmError> {
        self.lookup(vm)
            .ok_or_else(|| VmError::step(vm, step, "this driver made no clone of it"))
    }

    /// The pid in the jail's pid file: `None` when the jail has none.
    fn pid_of(layout: &Layout) -> Result<Option<u32>, String> {
        let path = layout.root_file(PID_FILE);
        match std::fs::read_to_string(&path) {
            Ok(text) => parse_pid(&text)
                .map(Some)
                .ok_or_else(|| format!("{} holds no pid", path.display())),
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(e) => Err(format!("read {}: {e}", path.display())),
        }
    }

    /// Whether the VM's Firecracker runs.
    fn running(&self, layout: &Layout) -> bool {
        matches!(Self::pid_of(layout), Ok(Some(pid)) if self.host.alive(pid))
    }

    /// Waits up to the stop grace for `pid` to end; whether it has.
    fn wait_exit(&self, pid: u32) -> bool {
        let clock = self.host.clock();
        let deadline = clock.now() + self.timing.stop_grace;
        loop {
            if !self.host.alive(pid) {
                return true;
            }
            if clock.now() >= deadline {
                return false;
            }
            clock.pause(self.timing.tick);
        }
    }

    /// Ends the VM's Firecracker, if one runs: SIGKILL at once, then the wait.
    fn end_firecracker(&self, layout: &Layout) -> Result<(), String> {
        let Some(pid) = Self::pid_of(layout)? else {
            return Ok(());
        };
        if !self.host.alive(pid) {
            return Ok(());
        }
        self.host
            .kill9(pid)
            .map_err(|e| format!("SIGKILL to {pid}: {e}"))?;
        if self.wait_exit(pid) {
            Ok(())
        } else {
            Err(format!(
                "Firecracker ({pid}) is still running after SIGKILL"
            ))
        }
    }

    /// Deletes the jail directory; a jail that is not there is deleted.
    fn remove_jail(&self, layout: &Layout) -> Result<(), String> {
        let jail = layout.jail();
        match self.host.remove_tree(&jail) {
            Ok(()) => Ok(()),
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()),
            Err(e) => Err(format!("remove {}: {e}", jail.display())),
        }
    }

    /// Everything of the boot after the cgroup, up to a VM whose guest can dial in.
    fn prepare(
        &self,
        layout: &Layout,
        size: VmSize,
        vm: &VmName,
        cgroup: Option<&Path>,
    ) -> Result<Launched, String> {
        let host = &self.host;
        let user = host.vm_user()?;
        let token = host.token().map_err(|e| format!("a token: {e}"))?;
        let ctx = |what: &str, path: &Path| {
            let (what, path) = (what.to_owned(), path.display().to_string());
            move |e: io::Error| format!("{what} {path}: {e}")
        };

        let seed = layout.run_file(SEED);
        write_seed(&seed, &token).map_err(ctx("write", &seed))?;
        let inputs = layout.run_file(INPUTS_IMAGE);
        make_sparse(&inputs, INPUTS_BYTES).map_err(ctx("make", &inputs))?;
        host.mkfs_ext4(&inputs, Some(&layout.run_file(INPUTS_DIR)))
            .map_err(|e| format!("make the inputs image: {e}"))?;

        // The shared files are linked as they are; the run's own files are linked and
        // given to the VM user (a link is the same file, so one owner change serves both).
        let linked = [
            (layout.base_file(KERNEL), KERNEL, false),
            (layout.base_file(ROOTFS), ROOTFS, false),
            (layout.run_file(OVERLAY), OVERLAY, true),
            (seed, SEED, true),
            (inputs, INPUTS_IMAGE, true),
            (layout.run_file(OUTPUTS), OUTPUTS, true),
        ];
        for (from, name, owned) in linked {
            let to = layout.root_file(name);
            std::fs::hard_link(&from, &to)
                .map_err(|e| format!("link {} to {}: {e}", from.display(), to.display()))?;
            if owned {
                host.chown(&to, user).map_err(ctx("chown", &to))?;
            }
        }
        let config = layout.root_file(VM_JSON);
        // `{:#}` is the pretty form; a JSON value always prints.
        let text = format!("{:#}", vm_config(size));
        std::fs::write(&config, text).map_err(ctx("write", &config))?;
        host.chown(&config, user).map_err(ctx("chown", &config))?;
        host.chown(&layout.root(), user)
            .map_err(ctx("chown", &layout.root()))?;

        let socket = layout.root_file(&format!("{VSOCK}_{EXEC_PORT}"));
        let listener = UnixListener::bind(&socket).map_err(ctx("listen on", &socket))?;
        // A listener that stays blocking would hold `wait_ready` past its deadline.
        listener
            .set_nonblocking(true)
            .map_err(ctx("make non-blocking", &socket))?;
        host.chown(&socket, user).map_err(ctx("chown", &socket))?;

        let log = layout.run_file(JAILER_LOG);
        host.start_jailer(&jailer_argv(layout, vm, user)?, &log)
            .map_err(|e| format!("{e}{}", log_note(&log)))?;
        let pid = Self::pid_of(layout)?
            .ok_or_else(|| format!("the jailer left no pid file{}", log_note(&log)))?;
        if cgroup.is_some() {
            let theirs = host
                .cgroup_of(Some(pid))
                .map_err(|e| format!("read the cgroup of Firecracker ({pid}): {e}"))?;
            let ours = host
                .cgroup_of(None)
                .map_err(|e| format!("read the cgroup of the helper: {e}"))?;
            if theirs != ours {
                return Err(format!(
                    "vm-clone-failed: Firecracker is not in the lease's vmm cgroup (it is in {:?}, the helper in {:?})",
                    theirs.trim(),
                    ours.trim()
                ));
            }
        }
        Ok(Launched { token, listener })
    }

    /// Undoes a boot that failed after it began: Firecracker is ended, the jail and the
    /// files made for the boot are removed. What could not be undone is added to `why`.
    fn abort(&self, layout: &Layout, mut why: String) -> String {
        match self.end_firecracker(layout) {
            Ok(()) => {
                if let Err(e) = self.remove_jail(layout) {
                    why = format!("{why}; and the jail is left: {e}");
                }
            }
            Err(e) => why = format!("{why}; and Firecracker is left: {e}"),
        }
        for name in [SEED, INPUTS_IMAGE] {
            let _ = std::fs::remove_file(layout.run_file(name));
        }
        why
    }
}

/// The end of the jailer's log as a suffix for an error, or nothing.
fn log_note(log: &Path) -> String {
    use std::io::{Read, Seek, SeekFrom};
    let Ok(mut file) = std::fs::File::open(log) else {
        return String::new();
    };
    let len = file.metadata().map_or(0, |m| m.len());
    let _ = file.seek(SeekFrom::Start(len.saturating_sub(LOG_TAIL_BYTES)));
    let mut bytes = Vec::new();
    let _ = file.take(LOG_TAIL_BYTES).read_to_end(&mut bytes);
    match String::from_utf8_lossy(&bytes).trim() {
        "" => String::new(),
        text => format!("; jailer log: {text}"),
    }
}

/// The names of the directories of `dir` that are VM names; a missing `dir` has none.
fn vm_dirs(dir: &Path) -> Result<Vec<VmName>, VmError> {
    let entries = match std::fs::read_dir(dir) {
        Ok(entries) => entries,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(e) => return Err(VmError::List(format!("{}: {e}", dir.display()))),
    };
    Ok(entries
        .flatten()
        .filter(|e| e.path().is_dir())
        .filter_map(|e| e.file_name().to_str().and_then(|n| VmName::new(n).ok()))
        .collect())
}

impl<H: VmHost> VmDriver for LinuxDriver<H> {
    fn clone_base(&self, vm: &VmName) -> Result<(), VmError> {
        let fail = |why: String| VmError::step(vm, Step::Clone, why);
        // Before anything is made: a name or a store the boot could not use.
        check_name(&self.store, vm).map_err(fail)?;
        let layout = self.layout(vm);
        let (runs, run) = (Layout::runs(&self.store), layout.run());
        std::fs::create_dir_all(&runs)
            .map_err(|e| fail(format!("make {}: {e}", runs.display())))?;
        // Atomic, and refuses a directory that is already there: a name that has a clone
        // keeps it.
        std::fs::create_dir(&run).map_err(|e| fail(format!("make {}: {e}", run.display())))?;
        let made = std::fs::create_dir(layout.run_file(INPUTS_DIR))
            .and_then(|()| make_sparse(&layout.run_file(OVERLAY), OVERLAY_BYTES))
            .and_then(|()| make_sparse(&layout.run_file(OUTPUTS), OUTPUTS_BYTES))
            .and_then(|()| {
                let overlay = layout.run_file(OVERLAY);
                self.host
                    .mkfs_ext4(&overlay, None)
                    .map_err(io::Error::other)
            });
        if let Err(why) = made {
            // Nothing of the failed clone is left.
            let _ = std::fs::remove_dir_all(&run);
            return Err(fail(why.to_string()));
        }
        lock(&self.vms).insert(vm.clone(), Arc::new(VmState::default()));
        Ok(())
    }

    fn boot(&self, vm: &VmName, size: VmSize, cgroup: Option<&Path>) -> Result<(), VmError> {
        let state = self.state(vm, Step::Boot)?;
        let fail = |why: String| VmError::step(vm, Step::Boot, why);
        let mut launched = lock(&state.launched);
        if launched.is_some() {
            return Err(fail("it is already booted".to_owned()));
        }
        // Before anything starts: what the helper starts from here on is in the cgroup.
        if let Some(dir) = cgroup {
            self.host
                .enter_cgroup(dir)
                .map_err(|e| fail(format!("enter the cgroup {}: {e}", dir.display())))?;
        }
        let layout = self.layout(vm);
        // Atomic, and refuses a jail that is already there.
        let jails = Layout::jails(&self.store);
        std::fs::create_dir_all(&jails)
            .map_err(|e| fail(format!("make {}: {e}", jails.display())))?;
        for dir in [layout.jail(), layout.root()] {
            std::fs::create_dir(&dir).map_err(|e| fail(format!("make {}: {e}", dir.display())))?;
        }
        match self.prepare(&layout, size, vm, cgroup) {
            Ok(ready) => {
                *launched = Some(ready);
                Ok(())
            }
            Err(why) => Err(fail(self.abort(&layout, why))),
        }
    }

    fn wait_ready(&self, vm: &VmName) -> Result<(), VmError> {
        let state = self.state(vm, Step::Ready)?;
        let fail = |why: String| VmError::step(vm, Step::Ready, why);
        let layout = self.layout(vm);
        let clock = self.host.clock();
        let deadline = clock.now() + self.timing.ready;
        let mut guard = lock(&state.launched);
        let launched = guard
            .as_mut()
            .ok_or_else(|| fail("it was not booted".to_owned()))?;
        let stream = loop {
            if clock.now() >= deadline {
                return Err(fail(format!(
                    "the guest agent did not connect within {:?}",
                    self.timing.ready
                )));
            }
            if !self.running(&layout) {
                let log = log_note(&layout.run_file(JAILER_LOG));
                return Err(fail(format!(
                    "Firecracker ended before the guest agent connected{log}"
                )));
            }
            // Any other accept error is retried until the deadline.
            if let Ok((stream, _)) = launched.listener.accept() {
                break stream;
            }
            clock.pause(self.timing.tick);
        };
        // A socket accepted from a non-blocking listener is blocking on Linux, but a
        // stream left non-blocking would fail the handshake below.
        let _ = stream.set_nonblocking(false);
        let left = deadline
            .saturating_sub(clock.now())
            .max(Duration::from_millis(1));
        let _ = stream.set_read_timeout(Some(left));
        // The timeout bounds the handshake only; the same socket option clears from here.
        let tuner = stream.try_clone().ok();
        let client = Client::connect(stream, launched.token).map_err(|e| fail(e.to_string()))?;
        tuner.iter().for_each(|s| {
            let _ = s.set_read_timeout(None);
        });
        // Without a second handle `kill` only marks the VM; `stop` still ends the command.
        let killer = client.killer().ok();
        *lock(&state.client) = Some(client);
        lock(&state.control).killer = killer;
        Ok(())
    }

    fn run_command(&self, vm: &VmName, request: &ExecRequest) -> Result<ExecEnd, VmError> {
        let state = self.state(vm, Step::Exec)?;
        let fail = |why: String| VmError::step(vm, Step::Exec, why);
        if lock(&state.control).killed {
            return Ok(ExecEnd::Killed);
        }
        let mut client = lock(&state.client).take().ok_or_else(|| {
            fail(
                "the guest agent is not connected (not ready, or the command already ran)"
                    .to_owned(),
            )
        })?;
        // An empty `cwd` is the guest's inputs directory.
        let run = RunRequest {
            argv: request.argv.clone(),
            env: request.env.clone(),
            cwd: String::new(),
            timeout_ms: request.timeout_ms,
            outputs: Vec::new(),
        };
        let result = client
            .run(&run)
            .map_err(|e| fail(e.to_string()))
            .and_then(|_pid| {
                // A `kill` between the check above and the guest starting the command was
                // ignored by the guest (nothing ran yet): repeat it now.
                let mut control = lock(&state.control);
                if control.killed {
                    control.strike();
                }
                drop(control);
                client.wait().map_err(|e| fail(e.to_string()))
            });
        // Nothing runs any more; closing the connection lets the guest agent finish.
        lock(&state.control).killer = None;
        let exit = result?;
        Ok(match exit.end {
            End::Exited(status) => ExecEnd::Exited(status),
            End::Signaled(signal) => ExecEnd::Signaled(signal),
            End::TimedOut => ExecEnd::TimedOut,
            End::Killed => ExecEnd::Killed,
        })
    }

    fn kill(&self, vm: &VmName) {
        if let Some(state) = self.lookup(vm) {
            let mut control = lock(&state.control);
            control.killed = true;
            control.strike();
        }
    }

    fn collect(&self, vm: &VmName, tail_bytes: usize) -> Result<Collected, VmError> {
        let fail = |why: String| VmError::step(vm, Step::Collect, why);
        let layout = self.layout(vm);
        // The outputs disk is consistent only once the guest has unmounted it and
        // Firecracker has exited with the reboot.
        if let Some(pid) = Self::pid_of(&layout).map_err(&fail)?
            && !self.wait_exit(pid)
        {
            return Err(fail(format!(
                "Firecracker ({pid}) has not exited, so the outputs disk is not consistent"
            )));
        }
        let image = layout.run_file(OUTPUTS);
        let read = |name: &str| {
            ext4::tail_of(&image, name, tail_bytes).map_err(|e| fail(format!("read {name}: {e}")))
        };
        let (stdout, stdout_cut) = read(STDOUT)?;
        let (stderr, stderr_cut) = read(STDERR)?;
        Ok(Collected {
            stdout,
            stderr,
            truncated: stdout_cut || stderr_cut,
        })
    }

    fn stop(&self, vm: &VmName) -> Result<(), VmError> {
        let fail = |why: String| VmError::step(vm, Step::Stop, why);
        let layout = self.layout(vm);
        self.end_firecracker(&layout).map_err(&fail)?;
        self.remove_jail(&layout).map_err(&fail)?;
        if let Some(state) = self.lookup(vm) {
            *lock(&state.client) = None;
            lock(&state.control).killer = None;
        }
        Ok(())
    }

    fn destroy(&self, vm: &VmName) -> Result<(), VmError> {
        self.stop(vm)?;
        lock(&self.vms).remove(vm);
        match self.host.remove_tree(&self.layout(vm).run()) {
            Ok(()) => Ok(()),
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()),
            Err(e) => Err(VmError::step(vm, Step::Destroy, e.to_string())),
        }
    }

    /// The VM names of the directories of `<store>/runs` and of `<store>/jail/firecracker`,
    /// in order: a jail whose run is gone is a leftover too. Anything else there was not
    /// made by this driver and is left alone.
    fn leftovers(&self) -> Result<Vec<VmName>, VmError> {
        let mut names: BTreeSet<VmName> = BTreeSet::new();
        names.extend(vm_dirs(&Layout::runs(&self.store))?);
        names.extend(vm_dirs(&Layout::jails(&self.store))?);
        Ok(names.into_iter().collect())
    }
}

#[cfg(test)]
#[path = "lease_linux_tests.rs"]
mod tests;
