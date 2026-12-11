//! [`VmRuntime`]: the [`Runtime`] of VM runs. Each run gets a fresh VM of its own on a
//! thread of its own: the thread clones the base image, boots the clone, waits for the
//! guest, runs the command, collects its output, and reports how it ended; then it stops
//! and destroys the VM, gives back the VM slot and reports that too. The lifecycle's
//! worker waits on a VM in two calls only: [`Runtime::stop`], for at most its grace before it
//! forces the VM off, and [`Runtime::remove`], for the destroy.
//!
//! On a Linux host ([`VmPlatform::cgroups`]) each run also has a lease cgroup,
//! `vm-<run id>` in the agent's actions cgroup, made before the VM's thread starts and
//! removed by [`Runtime::remove`] once the VM is destroyed (so its counters can be read
//! until then). The VM's monitor runs in the lease's child `vmm`. Whenever the VM cannot be
//! stopped or destroyed, the lease's `cgroup.kill` ends whatever of it is left and the stop
//! and destroy are asked again, by a helper that never boots and so is outside the lease; a
//! destroy that fails twice, or a lease that cannot be removed, is a failed removal, which
//! the lifecycle takes as a host that may still hold the VM (it taints the host)
//! (`docs/design/vm-leases-linux.md`, 2.3, 2.8 and 3.1).
//!
//! A host whose platform has mounts ([`VmPlatform::mounts`]; a Linux host's) gives a VM start
//! its mounts: [`Runtime::resolve_fs`] opens each host path beneath the agent's mount roots
//! ([`VmFs`]), and the run's VM is booted with them as the driver's [`VmMount`]s. The start's
//! declared outputs ([`RunSpec::vm_outputs`]) are asked of the guest, copied into the put mount
//! by the driver at the collect, and any that failed to reach it, however it failed, makes
//! [`Runtime::remove`] answer [`RuntimeError::outputs`] once the VM is destroyed and its lease
//! removed (`docs/design/vm-leases-linux.md`, 9.4 and 9.5).

use std::collections::BTreeMap;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::time::Duration;

use js_agent_wire::limits::{MAX_LOG_STREAM_LEN, MAX_WALL_MS};
use js_agent_wire::{JobUsage, LogTail, refusal};
use js_types::VmImage;
use js_vm_lease::{
    Collected, ExecEnd, ExecRequest, OutputCopied, OutputCopy, Step, VmDriver, VmError, VmMount,
    VmName, VmSize,
};

use super::fs::{FsPlan, HostDirs, OutputPlan, VmFs, VmMounts};
use super::image::store_image;
use super::lease::Lease;
use super::{NoVmSlot, VM_SLOTS, VmSlot, VmSlots};
use crate::cli_runtime::tail_of;
use crate::facts::Streams;
use crate::lifecycle::{
    Body, Exit, Found, FsPrepared, JobFs, NativeRefusal, RunHandle, RunSpec, Runtime, RuntimeError,
    Status, label,
};

/// What the VMM needs of memory beyond the guest's own, in MiB: the lease books the guest's
/// memory plus this, and the guest is sized as the booking less this. It is a first value,
/// not a measured overhead (`docs/design/vm-leases-linux.md`, 3.1): Firecracker states a few
/// MiB for itself, and the rest is left for what the host spends on the guest's behalf.
pub const VMM_ALLOWANCE_MIB: u64 = 64;

/// The least memory a guest is given on Linux, in MiB. It is this change's choice, not a
/// measured floor: a systemd guest of the VM image needs about this much to boot and run a
/// command, so a booking below [`VMM_ALLOWANCE_MIB`] plus this is refused.
pub const MIN_GUEST_MIB: u64 = 256;

/// Where the cgroups of a Linux host's VM leases are.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VmCgroups {
    /// The cgroup version 2 mount.
    pub mount: PathBuf,
    /// The cgroup the leases' cgroups are made in (the agent's actions cgroup), relative to
    /// the mount and starting with `/`.
    pub parent: String,
}

/// What differs between the hosts a [`VmRuntime`] runs on: a Mac has [`VM_SLOTS`] slots, books
/// exactly the guest's memory and has no lease cgroup; a Linux host has as many slots as it
/// has schedulable CPUs, books [`VMM_ALLOWANCE_MIB`] over the guest's memory and a lease cgroup
/// for each VM.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VmPlatform {
    /// How many VMs run at once.
    pub slots: usize,
    /// The MiB of a booking that are the VMM's, not the guest's.
    pub allowance_mib: u64,
    /// The fewest MiB a guest is given; a booking below the allowance plus this is refused.
    pub min_guest_mib: u64,
    /// Where the lease cgroups are made; `None` makes none.
    pub cgroups: Option<VmCgroups>,
    /// The VM store (`--vm-store`) whose image a start must name: its `base/manifest.json` is
    /// read at each admission ([`super::image::store_image`]) and a start whose image has
    /// another digest is refused. `None` (a Mac's) checks no image.
    pub store: Option<PathBuf>,
    /// What a start's mounts are opened beneath and its outputs are written with: the agent's
    /// mount roots and the ids of a container job's writes. `None` (a Mac's) takes no mounts.
    pub mounts: Option<VmMounts>,
}

impl VmPlatform {
    /// The Mac's: [`VM_SLOTS`] slots, no allowance, no minimum guest, no cgroups, no image
    /// check and no mounts.
    pub fn mac() -> Self {
        Self {
            slots: VM_SLOTS,
            allowance_mib: 0,
            min_guest_mib: 0,
            cgroups: None,
            store: None,
            mounts: None,
        }
    }
}

/// How the collect of a run's output went.
enum Collection {
    /// The run was stopped before the guest ran: nothing was collected.
    Skipped,
    /// The output could not be read.
    Failed(VmError),
    /// The output, with how the copy of each declared output went.
    Done(Collected),
}

/// What a VM's thread reports, in order: how the command ended, then how the VM's end
/// went.
enum Report {
    /// The command's end and how its output was collected, or the step that failed before it
    /// ended.
    Ended(Result<(ExecEnd, Collection), VmError>),
    /// The VM is stopped and destroyed (or a step of that failed), and its slot is free.
    Destroyed(Result<(), VmError>),
}

/// One run's VM, as the worker sees it.
struct Run {
    name: VmName,
    /// Set by a stop: the VM's thread runs no command after it (the driver cannot mark a VM
    /// it has not cloned yet).
    cancel: Arc<AtomicBool>,
    reports: Receiver<Report>,
    /// How the run ended, once its thread said.
    ended: Option<Status>,
    /// The tail of the command's output, once collected.
    tail: Option<LogTail>,
    /// The run's declared outputs and what is asked of the driver for them.
    outputs: OutputPlan,
    /// How the copy of the outputs went: what the driver reported, or why nothing was
    /// collected (that the run has not ended, until the thread says).
    copied: Result<Vec<OutputCopied>, String>,
    /// How the destroy went, once its thread said.
    destroyed: Option<Result<(), VmError>>,
    /// The run's lease cgroup, on a host that has them.
    lease: Option<Arc<Lease>>,
}

impl Run {
    /// Takes what the thread has reported so far, without waiting. (The thread always
    /// reports the end before it stops and destroys the VM, so a thread that died after that
    /// is found by the removal.)
    fn take_reports(&mut self) {
        while let Ok(report) = self.reports.try_recv() {
            self.note(report);
        }
    }

    fn note(&mut self, report: Report) {
        match report {
            Report::Ended(Ok((end, collection))) => {
                self.ended = Some(Status::Exited(Exit {
                    code: code_of(end),
                    oom_killed: false,
                }));
                self.copied = match collection {
                    Collection::Skipped => {
                        Err("the run was stopped before the guest ran".to_owned())
                    }
                    Collection::Failed(why) => Err(format!("the output was not collected: {why}")),
                    Collection::Done(out) => {
                        self.tail = Some(tail_of(&Streams {
                            stdout: out.stdout,
                            stderr: out.stderr,
                            dropped: out.truncated,
                        }));
                        Ok(out.outputs)
                    }
                };
            }
            Report::Ended(Err(why)) => {
                tracing::warn!(vm = %self.name, "the VM's run failed: {why}");
                self.ended = Some(Status::Gone);
                self.copied = Err(format!(
                    "the run failed before its output was collected: {why}"
                ));
            }
            Report::Destroyed(destroyed) => self.destroyed = Some(destroyed),
        }
    }

    /// The thread is gone without saying that the VM was destroyed (it died in the stop or
    /// the destroy): the VM may be left, which the removal reports.
    fn lost(&mut self) {
        self.ended.get_or_insert(Status::Gone);
        self.destroyed = Some(Err(VmError::step(
            &self.name,
            Step::Destroy,
            "the VM's thread ended before it destroyed the VM",
        )));
    }
}

/// The exit status a command's end reads as: its own status, or 128 plus the signal that
/// ended it (a kill is SIGKILL's, 9), and 124 for the guest's own timeout, as `timeout(1)`.
fn code_of(end: ExecEnd) -> i32 {
    match end {
        ExecEnd::Exited(code) => code,
        ExecEnd::Signaled(signal) => 128_i32.saturating_add(signal),
        ExecEnd::Killed => 128 + 9,
        ExecEnd::TimedOut => 124,
    }
}

/// The size of a run's VM: its CPU booking rounded up to whole CPUs (at least one), its
/// memory booking rounded up to whole MiB, less the platform's allowance for the VMM, and the
/// disk it books, from the agent's own label of it ([`label::DISK_BYTES`], which a job's
/// labels cannot set): none when the label is absent or says 0.
///
/// # Errors
///
/// The booking is below the allowance plus the platform's minimum guest.
fn size_of(spec: &RunSpec, platform: &VmPlatform) -> Result<VmSize, RuntimeError> {
    let cpus = spec.cpu_millis.div_ceil(1000).max(1);
    let booked_mib = spec.memory_bytes.div_ceil(1 << 20);
    let needed_mib = platform
        .allowance_mib
        .saturating_add(platform.min_guest_mib);
    if booked_mib < needed_mib {
        return Err(RuntimeError::new(format!(
            "a VM run books {booked_mib} MiB of memory, below the {needed_mib} MiB a VM needs ({} MiB for the VMM and {} MiB for the guest)",
            platform.allowance_mib, platform.min_guest_mib
        )));
    }
    Ok(VmSize {
        cpus: u32::try_from(cpus).unwrap_or(u32::MAX),
        memory_mib: booked_mib.saturating_sub(platform.allowance_mib),
        disk_bytes: spec
            .labels
            .get(label::DISK_BYTES)
            .and_then(|bytes| bytes.parse().ok())
            .filter(|bytes| *bytes > 0),
    })
}

/// What a start says when every slot of `slots` is held: [`NoVmSlot`]'s words for the Mac's
/// two, and the count's own for any other.
fn full_words(slots: &VmSlots) -> String {
    match slots.count() == VM_SLOTS {
        true => NoVmSlot.to_string(),
        false => format!(
            "all {} VM slots are in use: another VM is refused, never queued",
            slots.count()
        ),
    }
}

/// What a VM's thread holds besides the VM: its slot, its cancel mark, and its lease.
struct Held {
    slot: VmSlot,
    cancel: Arc<AtomicBool>,
    lease: Option<Arc<Lease>>,
}

/// How the VM's end went, with a lease: its `cgroup.kill` is written whatever the stop and
/// destroy (`first`) said, to end what is left of the VM. When they failed, the stop and the
/// destroy are asked once more: the driver starts a helper for each call, one that never
/// boots and so is never in the lease, which the kill ends and so does not end it.
fn end_in_lease(
    driver: &dyn VmDriver,
    name: &VmName,
    lease: &Lease,
    first: Result<(), VmError>,
) -> Result<(), VmError> {
    lease.kill();
    match first {
        Ok(()) => Ok(()),
        Err(why) => {
            tracing::warn!(vm = %name, "the VM was not stopped and destroyed, so it is again: {why}");
            driver.stop(name).and(driver.destroy(name))
        }
    }
}

/// What a VM's thread is given to make the VM: its name and size, the command, the mounts it
/// boots with, and the outputs the collect copies.
struct Launch {
    name: VmName,
    size: VmSize,
    request: ExecRequest,
    mounts: Vec<VmMount>,
    copy: Option<OutputCopy>,
}

/// The life of one VM, on its own thread; see the [module](self).
fn life(driver: &dyn VmDriver, launch: Launch, held: Held, reports: &Sender<Report>) {
    let Launch {
        name,
        size,
        request,
        mounts,
        copy,
    } = launch;
    let Held {
        slot,
        cancel,
        lease,
    } = held;
    let vmm = lease.as_deref().map(Lease::vmm_dir);
    let steps = || {
        driver.clone_base(&name)?;
        // A stop that came before the clone existed is the run's own mark: nothing boots.
        if cancel.load(Ordering::SeqCst) {
            return Ok((ExecEnd::Killed, Collection::Skipped));
        }
        driver.boot(&name, size, vmm.as_deref(), &mounts)?;
        driver.wait_ready(&name)?;
        let end = driver.run_command(&name, &request)?;
        // Output that cannot be read costs the result its tail and its outputs, never its end.
        let collected = driver.collect(&name, MAX_LOG_STREAM_LEN, copy.as_ref());
        let collection = match collected {
            Ok(out) => Collection::Done(out),
            Err(why) => {
                tracing::warn!(vm = %name, "the VM's output was not collected: {why}");
                Collection::Failed(why)
            }
        };
        Ok((end, collection))
    };
    // A driver that panics fails the run, and the VM is still stopped and destroyed below.
    let ran = catch_unwind(AssertUnwindSafe(steps))
        .unwrap_or_else(|_| Err(VmError::step(&name, Step::Exec, "the VM driver panicked")));
    let _ = reports.send(Report::Ended(ran));
    // Both always run, whatever came before: a VM is never reused and never left. (A clone
    // of this name that an earlier process left is destroyed with it.)
    let stopped = driver.stop(&name);
    let destroyed = driver.destroy(&name);
    let ended = stopped.and(destroyed);
    let ended = match lease.as_deref() {
        Some(lease) => end_in_lease(driver, &name, lease, ended),
        None => ended,
    };
    drop(slot);
    let _ = reports.send(Report::Destroyed(ended));
}

/// Whether the store at `store` holds the guest image `wanted` (by digest, whatever the name),
/// read from its manifest now, so an image lost or replaced since the hello is seen.
fn check_image(store: &Path, wanted: &str) -> Result<(), NativeRefusal> {
    let unavailable = |why: String| NativeRefusal {
        code: refusal::IMAGE_UNAVAILABLE,
        why,
    };
    let wanted = VmImage::parse(wanted)
        .map_err(|why| unavailable(format!("the start's image is not a guest image: {why}")))?;
    let held = store_image(store)
        .map_err(|why| unavailable(format!("this host's guest image is unavailable: {why}")))?;
    match held.same_image(&wanted) {
        true => Ok(()),
        false => Err(unavailable(format!(
            "this host does not hold the guest image {}",
            wanted.digest()
        ))),
    }
}

/// What opens the host paths of a start's mounts: the system's.
#[cfg(target_os = "linux")]
fn system_dirs() -> Arc<dyn HostDirs> {
    Arc::new(super::dirs::SystemDirs)
}

/// What opens the host paths of a start's mounts: nothing, off Linux, where no platform has
/// mounts.
#[cfg(not(target_os = "linux"))]
fn system_dirs() -> Arc<dyn HostDirs> {
    Arc::new(super::fs::NoDirs)
}

/// The runtime of VM runs; see the [module](self).
pub struct VmRuntime {
    driver: Arc<dyn VmDriver>,
    platform: VmPlatform,
    slots: VmSlots,
    runs: BTreeMap<RunHandle, Run>,
    /// The mounts of the runs being prepared, on a host that gives them.
    fs: Option<VmFs>,
}

impl VmRuntime {
    /// A runtime whose VMs `driver` makes, as a Mac runs them: [`VM_SLOTS`] slots, the
    /// booking is the guest's memory, no lease cgroups ([`VmPlatform::mac`]).
    pub fn new(driver: Arc<dyn VmDriver>) -> Self {
        Self::with_platform(driver, VmPlatform::mac())
    }

    /// A runtime whose VMs `driver` makes, on the host `platform` describes.
    pub fn with_platform(driver: Arc<dyn VmDriver>, platform: VmPlatform) -> Self {
        Self::with_host_dirs(driver, platform, system_dirs())
    }

    /// As [`VmRuntime::with_platform`], whose start's host paths `dirs` opens instead of the
    /// system: for a test.
    pub fn with_host_dirs(
        driver: Arc<dyn VmDriver>,
        platform: VmPlatform,
        dirs: Arc<dyn HostDirs>,
    ) -> Self {
        Self {
            driver,
            slots: VmSlots::new(platform.slots),
            fs: platform
                .mounts
                .as_ref()
                .map(|mounts| VmFs::new(mounts, dirs)),
            platform,
            runs: BTreeMap::new(),
        }
    }

    /// The lease of the VM `name`, as an earlier process of the agent made it; `None` when the
    /// host has no lease cgroups.
    fn lease_named(&self, name: &VmName) -> Option<Lease> {
        let cgroups = self.platform.cgroups.as_ref()?;
        Lease::at(cgroups, name.as_str())
    }

    /// Whether `id` names a run of this runtime that is not yet removed.
    pub fn holds(&self, id: &RunHandle) -> bool {
        self.runs.contains_key(id)
    }

    /// The slots of this runtime's VMs.
    pub fn slots(&self) -> &VmSlots {
        &self.slots
    }
}

impl Runtime for VmRuntime {
    /// Takes a VM slot and starts the run's VM on a thread of its own; the slot is given
    /// back when the VM is destroyed, however the run ends. Every slot held is
    /// [`super::NoVmSlot`]: the start is refused, never queued. On a host with lease cgroups
    /// the run's is made first, and a booking too small for a VM is refused before anything
    /// is made.
    fn create_and_start(&mut self, spec: &RunSpec) -> Result<RunHandle, RuntimeError> {
        let Body::Container { args, .. } = &spec.body else {
            return Err(RuntimeError::new("a VM runs a command, not a native body"));
        };
        let name = VmName::new(&spec.run_id).map_err(|why| RuntimeError::new(why.to_string()))?;
        let id = RunHandle(spec.run_id.clone());
        if self.runs.contains_key(&id) {
            return Err(RuntimeError::new(format!("run {name} already has a VM")));
        }
        // Before anything is made, so that a start whose mounts are not ready makes nothing.
        let plan = match self.fs.as_mut().and_then(|fs| fs.take(&spec.run_id)) {
            Some(plan) => plan?,
            None => FsPlan::default(),
        };
        let size = size_of(spec, &self.platform)?;
        let slot = self
            .slots
            .acquire()
            .map_err(|_| RuntimeError::new(full_words(&self.slots)))?;
        // Before the VM's thread, so that nothing of the VM ever runs outside the lease. A
        // failure leaves nothing: the slot goes with `slot`, and the cgroup was removed.
        let lease = match &self.platform.cgroups {
            Some(cgroups) => {
                let booking = (spec.cpu_millis, spec.memory_bytes);
                let made = Lease::make(cgroups, name.as_str(), booking);
                Some(Arc::new(made.map_err(RuntimeError::new)?))
            }
            None => None,
        };
        // The lifecycle ends the run at its wall limit (a stop, then the kill); the guest's
        // own bound is the wire's longest, a backstop only.
        let outputs = OutputPlan::new(&spec.vm_outputs, plan.put.as_ref());
        let request = ExecRequest {
            argv: args.clone(),
            env: spec.env.clone(),
            timeout_ms: MAX_WALL_MS,
            outputs: outputs.disk_paths(),
        };
        let (sender, reports) = channel();
        let driver = Arc::clone(&self.driver);
        let vm = Launch {
            name: name.clone(),
            size,
            request,
            mounts: plan.mounts,
            copy: outputs.copy().cloned(),
        };
        let cancel = Arc::new(AtomicBool::new(false));
        let held = Held {
            slot,
            cancel: Arc::clone(&cancel),
            lease: lease.clone(),
        };
        std::thread::spawn(move || life(&*driver, vm, held, &sender));
        let run = Run {
            name,
            cancel,
            reports,
            ended: None,
            tail: None,
            outputs,
            copied: Err("the run ended before its outputs were collected".to_owned()),
            destroyed: None,
            lease,
        };
        self.runs.insert(id.clone(), run);
        Ok(id)
    }

    fn poll(&mut self, id: &RunHandle) -> Result<Status, RuntimeError> {
        let Some(run) = self.runs.get_mut(id) else {
            return Ok(Status::Gone);
        };
        run.take_reports();
        Ok(run.ended.unwrap_or(Status::Running))
    }

    /// Ends the run's command (or, before it runs, keeps it from running): the kill is sent
    /// at once, and a command that has not ended within `grace` (a guest that does not answer)
    /// has its VM forced off, which ends it. The VM is then stopped and destroyed by its
    /// thread.
    ///
    /// # Errors
    ///
    /// The VM could not be forced off (the lease's `cgroup.kill` is written first, so the VM
    /// is ended all the same).
    fn stop(&mut self, id: &RunHandle, grace: Duration) -> Result<(), RuntimeError> {
        let Some(run) = self.runs.get_mut(id) else {
            return Ok(());
        };
        run.cancel.store(true, Ordering::SeqCst);
        self.driver.kill(&run.name);
        // The end is waited for whether or not it has already come: the thread reports the
        // end before anything else, so the first report waiting is it, and one already sent
        // is received at once.
        if run.ended.is_none() {
            match run.reports.recv_timeout(grace) {
                Ok(report) => run.note(report),
                Err(_) => {
                    let forced = self.driver.stop(&run.name);
                    if let (Err(_), Some(lease)) = (&forced, &run.lease) {
                        lease.kill();
                    }
                    forced.map_err(|why| RuntimeError::new(why.to_string()))?;
                }
            }
        }
        Ok(())
    }

    /// Waits until the run's VM is destroyed, and forgets the run, with its lease cgroup. A
    /// failed destroy is an error: something of the VM may be left on the host. So is a lease
    /// cgroup that cannot be removed: a process may be left in it. When the VM is destroyed
    /// and the lease removed but a declared output was not copied (it lies outside the put
    /// mount, the run ended before the collect, the collect failed, or the driver reported
    /// it failed or did not report it), the error is [`RuntimeError::outputs`], naming each
    /// output and why: the host holds nothing of the run.
    fn remove(&mut self, id: &RunHandle) -> Result<(), RuntimeError> {
        let Some(mut run) = self.runs.remove(id) else {
            return Ok(());
        };
        while run.destroyed.is_none() {
            match run.reports.recv() {
                Ok(report) => run.note(report),
                Err(_) => run.lost(),
            }
        }
        // Removed whether or not the destroy went well: the lease was killed by then.
        let removed = run.lease.as_deref().map(Lease::remove);
        let failed = run.outputs.failures(&run.copied);
        match (run.destroyed, removed) {
            (Some(Err(why)), _) => Err(RuntimeError::new(why.to_string())),
            (_, Some(Err(why))) => Err(RuntimeError::new(why)),
            _ if failed.is_empty() => Ok(()),
            _ => Err(RuntimeError::outputs(format!(
                "outputs not copied: {}",
                failed.join("; ")
            ))),
        }
    }

    /// `false`: a VM does not outlive the agent's process. The next process destroys it at
    /// its start ([`Runtime::reclaim`]), so a hand-over waits for it to end.
    fn adopted_by_next(&self, _id: &RunHandle) -> bool {
        false
    }

    /// None: a VM is never adopted. One an earlier process left is destroyed by
    /// [`Runtime::reclaim`].
    fn list_labelled(&mut self) -> Result<Vec<Found>, RuntimeError> {
        Ok(Vec::new())
    }

    fn log_tail(&mut self, id: &RunHandle) -> Result<Option<LogTail>, RuntimeError> {
        Ok(self.runs.get(id).and_then(|run| run.tail.clone()))
    }

    /// The lease cgroup of the run `id`, while the run is held and the cgroup is there.
    fn cgroup(&mut self, id: &RunHandle) -> Option<PathBuf> {
        let lease = self.runs.get(id)?.lease.as_ref()?;
        lease.exists().then(|| lease.dir().to_path_buf())
    }

    /// What the run's lease cgroup counted, as a container's is read. It is read until the
    /// removal removes the cgroup, which is after the VM's end.
    fn usage(&mut self, id: &RunHandle) -> Option<JobUsage> {
        self.runs.get(id)?.lease.as_ref()?.usage()
    }

    /// Stops and destroys every VM whose clone an earlier process of the agent left. Each VM's
    /// lease cgroup, if the earlier process made one, is killed first (a helper that died
    /// leaves its VMM in it) and removed after.
    fn reclaim(&mut self) -> Vec<String> {
        let names = match self.driver.leftovers() {
            Ok(names) => names,
            Err(why) => return vec![format!("vm: {why}")],
        };
        let end = |name: &VmName| {
            let lease = self.lease_named(name).filter(Lease::exists);
            if let Some(lease) = &lease {
                lease.kill();
            }
            let ended = self.driver.stop(name).and(self.driver.destroy(name));
            let removed = lease.as_ref().map(Lease::remove);
            ended
                .map_err(|why| why.to_string())
                .and(removed.unwrap_or(Ok(())))
        };
        let line = |name: VmName| match end(&name) {
            Ok(()) => format!("vm: destroyed the VM {name} an earlier process left"),
            Err(why) => format!("vm: {why}"),
        };
        names.into_iter().map(line).collect()
    }

    fn check_vm(&self, image: &str) -> Result<(), NativeRefusal> {
        if let Some(store) = &self.platform.store {
            check_image(store, image)?;
        }
        match self.slots.free() {
            0 => Err(NativeRefusal {
                code: refusal::NO_CAPACITY,
                why: full_words(&self.slots),
            }),
            _ => Ok(()),
        }
    }

    fn supports_gpus(&self) -> bool {
        false
    }

    /// Whether the platform has mounts: a Linux host's does, a Mac's does not.
    fn vm_mounts(&self) -> bool {
        self.platform.mounts.is_some()
    }

    /// Looks up the host paths of the run's mounts, off the lifecycle's worker, as
    /// [`VmFs::resolve`] does. A platform without mounts fails: admission refused the start
    /// before it came here.
    fn resolve_fs(&mut self, run_id: &str, _image: &str, fs: &JobFs, now_ms: u64) -> FsPrepared {
        match self.fs.as_mut() {
            Some(prepared) => prepared.resolve(run_id, fs, now_ms),
            None => FsPrepared::Failed(RuntimeError::new("this host gives a VM no mounts")),
        }
    }

    /// Forgets what [`Runtime::resolve_fs`] found for a run that is never made.
    fn discard_fs(&mut self, run_id: &str) -> Result<(), RuntimeError> {
        self.fs.iter_mut().for_each(|fs| fs.discard(run_id));
        Ok(())
    }
}
