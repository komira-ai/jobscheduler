//! The VM backend: a VM start ([`js_agent_wire::StartKind::Vm`]) runs in a fresh VM of its
//! own (a macOS VM on a Mac, a Firecracker microVM on Linux), cloned or made from the base
//! image for that run and destroyed when it ends, whatever its end
//! (`docs/design/vm-backend.md`, 5.14; `docs/design/vm-leases-linux.md`). The machine is
//! reused, the VM never.
//!
//! The backend is off unless the agent is given `--vm-driver` (the signed `js-vmm` binary,
//! which the agent starts as `js-vmm lease` for each VM: [`HelperDriver`]) and `--vm-store` (the directory of the base image, `base`, and the
//! clones, `runs/`); both are flags, never environment. It runs on a Mac, beside the
//! native jobs (`--native-accounts`), and on Linux, beside the crun runtime. With it off the
//! hello says nothing of VMs and a VM start is refused
//! [`js_agent_wire::refusal::VM_UNAVAILABLE`]; with it on the hello reports `vm.slots` (on a
//! Mac [`VM_SLOTS`], on Linux the host's schedulable whole CPUs, [`schedulable_slots`]),
//! `vm.max_cpus` and `vm.max_mem_gib` ([`report`]).
//!
//! On Linux the backend is on only when the start check passes (`check`): it reads the
//! host once at start and, when something is missing (the driver and the store's files among
//! it, which js-agent's amd64 package installs at `/usr/bin/js-vmm` and `/var/lib/js-vm`; the
//! arm64 package carries no VM file, so an arm64 agent given the flags fails the driver item), the agent logs which check failed and what
//! is missing, reports no `vm.*` key and runs its containers as before. A Linux host also names the one
//! guest image its store holds, `<store>/base/manifest.json`, in the hello's `vm.image`
//! ([`store_image`]), and refuses a VM start for another image
//! ([`js_agent_wire::refusal::IMAGE_UNAVAILABLE`]); a Mac checks no image.
//!
//! - [`VmSlots`]: the gate of the two VMs a host runs at once. A third is refused
//!   ([`NoVmSlot`]), never queued, and a slot is given back on every way a run ends.
//! - [`VmRuntime`]: the [`Runtime`] of VM runs, a thread per VM over a
//!   [`js_vm_lease::VmDriver`].
//! - [`WithVms`]: the agent's runtime with the VM runtime beside it.
//! - [`HelperDriver`]: the real driver, one `js-vmm lease` process for each VM, started
//!   through the disclaiming spawner and driven over [`js_vm_lease::protocol`].

#[cfg(target_os = "linux")]
pub mod check;
#[cfg(target_os = "linux")]
mod check_system;
#[cfg(target_os = "linux")]
mod dirs;
mod fs;
mod helper;
mod image;
pub(crate) mod lease;
mod runtime;
mod split;

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};

use js_agent_wire::Hello;
use js_vm_lease::VmDriver;

#[cfg(target_os = "linux")]
pub use self::check_system::{KVM_DEVICE, SystemFacts};
#[cfg(target_os = "linux")]
pub use self::dirs::SystemDirs;
pub use self::fs::{DirFault, HostDirs, LOOKUP_MS, VmMounts};
pub use self::helper::{HelperDriver, HelperLaunch, Launch, Launched};
pub use self::image::store_image;
pub use self::runtime::{MIN_GUEST_MIB, VMM_ALLOWANCE_MIB, VmCgroups, VmPlatform, VmRuntime};
pub use self::split::WithVms;
use crate::lifecycle::{MountRoots, Runtime};
use crate::system::Machine;

/// How many VMs a host runs at once: the most macOS's virtualization lets one host run.
pub const VM_SLOTS: usize = 2;

/// The hello capability that says how many VMs the host runs at once.
pub const SLOTS_CAPABILITY: &str = "vm.slots";
/// The hello capability that says how many CPUs one VM may be given.
pub const MAX_CPUS_CAPABILITY: &str = "vm.max_cpus";
/// The hello capability that says how many GiB of memory one VM may be given.
pub const MAX_MEM_GIB_CAPABILITY: &str = "vm.max_mem_gib";
/// The hello capability that names the guest image a Linux host's store holds,
/// `<name>@sha256:<hex>` ([`store_image`]); a Mac reports none.
pub const VM_IMAGE_CAPABILITY: &str = "vm.image";

/// Why `--vm-driver` is refused: not an absolute path, or (on a Mac) not a file.
const DRIVER_REFUSED: &str = "--vm-driver: must be an absolute path to the js-vmm binary";

/// Why `--vm-store` is refused: not an absolute path, or (on a Mac) no base image in it.
const STORE_REFUSED: &str =
    "--vm-store: must be an absolute path to a directory holding the base image `base`";

/// A VM start found both VM slots held: it is refused, never queued.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
#[error("both VM slots are in use: a third VM is refused, never queued")]
pub struct NoVmSlot;

/// The gate of the host's VMs: a count of slots ([`VM_SLOTS`] on a Mac, the platform's on
/// Linux), each held by one VM from its clone to its destroy ([`VmSlot`]).
#[derive(Debug, Clone)]
pub struct VmSlots {
    count: usize,
    held: Arc<Mutex<usize>>,
}

impl VmSlots {
    /// A gate of `count` slots, all free.
    pub fn new(count: usize) -> Self {
        Self {
            count,
            held: Arc::new(Mutex::new(0)),
        }
    }

    /// How many slots the gate has.
    pub fn count(&self) -> usize {
        self.count
    }

    /// Takes a slot, which is given back when the [`VmSlot`] drops.
    ///
    /// # Errors
    ///
    /// [`NoVmSlot`] when every slot is held.
    pub fn acquire(&self) -> Result<VmSlot, NoVmSlot> {
        let mut held = self.held.lock().unwrap_or_else(PoisonError::into_inner);
        match *held < self.count {
            true => {
                *held += 1;
                Ok(VmSlot(self.clone()))
            }
            false => Err(NoVmSlot),
        }
    }

    /// How many slots are free.
    pub fn free(&self) -> usize {
        let held = self.held.lock().unwrap_or_else(PoisonError::into_inner);
        self.count.saturating_sub(*held)
    }
}

/// One held VM slot; dropping it gives the slot back.
#[derive(Debug)]
pub struct VmSlot(VmSlots);

impl Drop for VmSlot {
    fn drop(&mut self) {
        let mut held = (self.0).held.lock().unwrap_or_else(PoisonError::into_inner);
        *held = held.saturating_sub(1);
    }
}

/// The VM flags, checked: the backend is on.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VmSettings {
    driver: PathBuf,
    store: PathBuf,
    provision: Option<Provision>,
}

/// What a Linux host gives the VM runtime that a Mac fixes: where the agent's lease cgroups
/// are, and how many whole CPUs the host's jobs may book (the VM slots follow from it,
/// [`schedulable_slots`]). The start check finds the cgroups (`check::start_check`); the
/// worker adds the CPUs from the hello's shape ([`VmSettings::sized_for`]).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Provision {
    /// The cgroup version 2 mount.
    pub cgroup_mount: PathBuf,
    /// The agent's cgroup the leases' cgroups are made in, relative to the mount, starting
    /// with `/`.
    pub cgroup_parent: String,
    /// The CPUs the host offers its jobs, in thousandths; 0 until the worker sets them.
    pub cpu_millis: u64,
}

impl VmSettings {
    /// The VM flags (`--vm-driver` and `--vm-store`), checked, the files included; `None` when
    /// neither is given (the backend is off). The macOS build takes them so, beside the native
    /// runtime the VMs run next to; the Linux build takes them through [`VmSettings::paths`],
    /// beside the crun runtime.
    ///
    /// # Errors
    ///
    /// The flag at fault and why: one of the two without the other, a driver that is not an
    /// absolute path to a file, or a store that is not an absolute path to a directory holding
    /// the base image `base`.
    pub fn new(driver: Option<&Path>, store: Option<&Path>) -> Result<Option<Self>, String> {
        let Some(settings) = Self::paths(driver, store)? else {
            return Ok(None);
        };
        if !settings.driver.is_file() {
            return Err(DRIVER_REFUSED.to_owned());
        }
        if !settings.store.join("base").is_dir() {
            return Err(STORE_REFUSED.to_owned());
        }
        Ok(Some(settings))
    }

    /// The VM flags checked for their form alone: `None` when neither is given, and both
    /// absolute paths otherwise. What the paths hold is not read: the Linux build leaves that to
    /// its start check, which names a missing file and runs the agent without VMs instead of
    /// ending it (`check::start_check`), so an agent whose VM files are not installed yet does not
    /// exit at every start of its unit.
    ///
    /// # Errors
    ///
    /// The flag at fault and why: one of the two without the other, or a path that is not
    /// absolute.
    pub fn paths(driver: Option<&Path>, store: Option<&Path>) -> Result<Option<Self>, String> {
        let (driver, store) = match (driver, store) {
            (None, None) => return Ok(None),
            (Some(driver), Some(store)) => (driver, store),
            (None, Some(_)) => return Err("--vm-store: needs --vm-driver".to_owned()),
            (Some(_), None) => return Err("--vm-driver: needs --vm-store".to_owned()),
        };
        if !driver.is_absolute() {
            return Err(DRIVER_REFUSED.to_owned());
        }
        if !store.is_absolute() {
            return Err(STORE_REFUSED.to_owned());
        }
        Ok(Some(Self {
            driver: driver.to_owned(),
            store: store.to_owned(),
            provision: None,
        }))
    }

    /// The same settings with what the Linux host gives the runtime: the cgroups the start
    /// check found.
    #[must_use]
    pub fn with_provision(mut self, provision: Provision) -> Self {
        self.provision = Some(provision);
        self
    }

    /// The `js-vmm` binary (`--vm-driver`).
    pub fn driver(&self) -> &Path {
        &self.driver
    }

    /// The directory of the VM store (`--vm-store`).
    pub fn store(&self) -> &Path {
        &self.store
    }

    /// What the host gives the runtime; none on a Mac.
    pub fn provision(&self) -> Option<&Provision> {
        self.provision.as_ref()
    }

    /// The same settings, told the CPUs the host offers its jobs (`cpu_millis`, thousandths):
    /// a Linux host runs as many VMs as it has schedulable whole CPUs. Settings with no
    /// provision (a Mac's) are unchanged.
    #[must_use]
    pub fn sized_for(mut self, cpu_millis: u64) -> Self {
        if let Some(provision) = self.provision.as_mut() {
            provision.cpu_millis = cpu_millis;
        }
        self
    }
}

/// How many VMs a Linux host runs at once: its schedulable whole CPUs, at least one when it
/// offers any CPU (each VM books at least one whole CPU), none when it offers none.
pub fn schedulable_slots(cpu_millis: u64) -> usize {
    match cpu_millis {
        0 => 0,
        millis => usize::try_from(millis / 1000).map_or(usize::MAX, |cpus| cpus.max(1)),
    }
}

/// Puts the VM capabilities into `hello`: `slots` VMs at once ([`VM_SLOTS`] on a Mac, the
/// platform's count on Linux), and as the most one VM may be given, the CPUs and the memory
/// the host offers its jobs in all (a VM books both from the same shape as every other job).
pub fn report(hello: &mut Hello, slots: usize) {
    let cpus = hello.shape.cpu_millis / 1000;
    let mem_gib = hello.shape.memory_bytes >> 30;
    let entries = [
        (SLOTS_CAPABILITY, slots.to_string()),
        (MAX_CPUS_CAPABILITY, cpus.to_string()),
        (MAX_MEM_GIB_CAPABILITY, mem_gib.to_string()),
    ];
    for (key, value) in entries {
        hello.capabilities.insert(key.to_owned(), value);
    }
}

/// `runtime`, with the VM runtime of `vm` beside it when the backend is on; its VMs are
/// the machine's ([`Machine::vm_driver`]). On a host with a provision (Linux), the VMs take a
/// start's mounts: host paths beneath `roots`, the outputs written with the ids `runtime`
/// gives a container job's writes ([`Runtime::container_ids`]); a runtime that gives none
/// leaves them without mounts.
///
/// # Errors
///
/// The machine cannot run VMs.
pub fn with_vms(
    machine: &dyn Machine,
    vm: Option<&VmSettings>,
    roots: &MountRoots,
    runtime: Box<dyn Runtime>,
) -> Result<Box<dyn Runtime>, String> {
    match vm {
        None => Ok(runtime),
        Some(settings) => {
            let driver = machine.vm_driver(settings)?;
            let vms = match settings.provision() {
                None => VmRuntime::new(driver),
                Some(provision) => {
                    let mounts = runtime.container_ids().map(|owner| VmMounts {
                        roots: roots.clone(),
                        owner,
                    });
                    let platform = platform_of(provision, settings.store(), mounts);
                    VmRuntime::with_platform(driver, platform)
                }
            };
            Ok(Box::new(WithVms::new(vms, runtime)))
        }
    }
}

/// What a Linux host's VM runtime is made with: a slot for each schedulable whole CPU, the
/// VMM's allowance and the smallest guest, the agent's lease cgroups and the store whose image
/// a start must name, and `mounts`.
fn platform_of(provision: &Provision, store: &Path, mounts: Option<VmMounts>) -> VmPlatform {
    VmPlatform {
        slots: schedulable_slots(provision.cpu_millis),
        allowance_mib: VMM_ALLOWANCE_MIB,
        min_guest_mib: MIN_GUEST_MIB,
        cgroups: Some(VmCgroups {
            mount: provision.cgroup_mount.clone(),
            parent: provision.cgroup_parent.clone(),
        }),
        store: Some(store.to_owned()),
        mounts,
    }
}

/// The VMs of this machine: the `js-vmm` binary of the flags, one `js-vmm lease` process for
/// each VM ([`HelperDriver`]).
///
/// # Errors
///
/// None on macOS and Linux.
#[cfg(any(target_os = "macos", target_os = "linux"))]
pub fn system_driver(settings: &VmSettings) -> Result<Arc<dyn VmDriver>, String> {
    let launch = HelperLaunch::new(settings.driver.clone(), settings.store.clone());
    Ok(Arc::new(HelperDriver::new(Box::new(launch))))
}

/// The VMs of this machine: none, off macOS and Linux.
///
/// # Errors
///
/// Always: VMs run on macOS and Linux only.
#[cfg(not(any(target_os = "macos", target_os = "linux")))]
pub fn system_driver(_settings: &VmSettings) -> Result<Arc<dyn VmDriver>, String> {
    Err("VM leases run on macOS and Linux only".to_owned())
}
