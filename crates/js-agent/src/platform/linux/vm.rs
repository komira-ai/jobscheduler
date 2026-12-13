//! The VM backend of the Linux build: its flags ([`VmFlags`], flattened into [`super::Flags`]),
//! the start check that decides whether the backend is offered ([`offer`]) and what the hello
//! says of it ([`report_vm`]). The VMs run beside `crun`, in the cgroups the crun runtime sets
//! up, so the flags are refused with `--allow-container-engine` and with `--no-jobs`.

use std::io::Write;
use std::path::PathBuf;

use js_agent_wire::Hello;
use js_caps::{FLAG_SET, VM_MOUNTS};

use crate::vm::check::{VmHostFacts, start_check};
use crate::vm::{VM_IMAGE_CAPABILITY, VmSettings, report, schedulable_slots, store_image};

/// The VM flags of the Linux build, flattened into [`super::Flags`].
#[derive(Debug, clap::Args)]
pub struct VmFlags {
    /// Turns the VM backend on (Linux build, beside the crun runtime): the absolute path of
    /// the `js-vmm` binary, started as `js-vmm lease --store <dir>`, as root, once for each VM,
    /// to make and drive the VMs: Firecracker microVMs started through the jailer. A VM start
    /// then runs in a fresh VM and is destroyed when it ends, as many at once as the host has
    /// schedulable whole CPUs, and the hello reports `vm.slots`, `vm.max_cpus`,
    /// `vm.max_mem_gib`, `vm-mounts` (the VMs take a start's mounts) and `vm.image` (the image in `--vm-store`'s `base`, as
    /// `<name>@sha256:<hex>`: its manifest's name and the SHA-256 of the manifest file). A VM
    /// start for another image is refused `image-unavailable`. The backend is offered only when the host passes the start check
    /// (`/dev/kvm` answering API version 12, the cgroup version 2 controllers `memory`, `cpu`
    /// and `pids` offered to the agent's unit, this driver, the guest image of `--vm-store`'s
    /// `base`, the binaries of its `bin` matching their manifest, the user `jsvm`, and no
    /// cgroup named `firecracker`); when it does not, the agent logs which check failed and
    /// the file it found missing, reports no `vm.*` key and runs its containers as before.
    /// js-agent's amd64 package installs the driver at `/usr/bin/js-vmm` and the store at
    /// `/var/lib/js-vm`; the arm64 package carries no VM file, so an arm64 agent given the flags
    /// fails the driver item and serves containers. Without the flag a VM start is refused `vm-unavailable`. Must be an
    /// absolute path. Needs `--vm-store`; not with `--no-jobs` or `--allow-container-engine`.
    #[arg(long, value_name = "PATH")]
    pub vm_driver: Option<PathBuf>,
    /// The directory of the VM backend: `base/` holds the guest image (`vmlinux`, `rootfs.ext4` and
    /// `manifest.json`), `bin/` the
    /// `firecracker` and `jailer` binaries and their `manifest.json` (the SHA-256 of each),
    /// `runs/` each run's disks and `jail/` the jailer's chroots. Must be an absolute path.
    /// Needs `--vm-driver`.
    #[arg(long, value_name = "DIR")]
    pub vm_store: Option<PathBuf>,
}

impl VmFlags {
    /// Each of the flags with whether it was given.
    #[must_use]
    pub fn given(&self) -> [(&'static str, bool); 2] {
        [
            ("--vm-driver", self.vm_driver.is_some()),
            ("--vm-store", self.vm_store.is_some()),
        ]
    }

    /// The flags, checked for their form: `None` when neither is given. What the paths hold is
    /// the start check's ([`offer`]), so missing VM files never ends the agent.
    ///
    /// # Errors
    ///
    /// The flag at fault and why ([`VmSettings::paths`]).
    pub(super) fn settings(&self) -> Result<Option<VmSettings>, String> {
        VmSettings::paths(self.vm_driver.as_deref(), self.vm_store.as_deref())
    }
}

/// `settings` with what the host gives the runtime, when the host passes the start check
/// (`facts`); otherwise `None`, after one warning line to `err` that names the check that
/// failed. Given no settings (the backend is off) it reads nothing and says nothing.
pub(super) fn offer(
    settings: Option<VmSettings>,
    facts: &dyn VmHostFacts,
    err: &mut dyn Write,
) -> Option<VmSettings> {
    let settings = settings?;
    match start_check(facts, settings.driver(), settings.store()) {
        Ok(passed) => Some(settings.with_provision(passed.provision())),
        Err(why) => {
            let _ = writeln!(
                err,
                "js-agent: warning: --vm-driver: no VM is offered, the host failed the start \
                 check: {why}"
            );
            None
        }
    }
}

/// Whether the agent gives a job a provider's tree as a mount: `layered`, the crun runtime's
/// answer, or the VM backend being on (`vm`), whose VM starts take a provider's tree as a
/// read-only mount.
pub(super) fn gives_mounts(layered: bool, vm: Option<&VmSettings>) -> bool {
    layered || vm.is_some()
}

/// Puts the VM capabilities into `hello` when the backend is on (`vm`): one slot for each
/// schedulable whole CPU of the shape the hello offers, `vm-mounts` (the VMs take a job's
/// mounts, whatever the store holds), and `vm.image`, the reference of the
/// image in the store (`<name>@sha256:<hex>`, [`store_image`]). A store whose manifest cannot
/// be read or does not make a reference is reported without `vm.image`, and the warning line
/// that says why comes back. With the backend off the hello has no `vm.*` key.
pub(super) fn report_vm(hello: &mut Hello, vm: Option<&VmSettings>) -> Option<String> {
    let vm = vm?;
    let slots = schedulable_slots(hello.shape.cpu_millis);
    report(hello, slots);
    hello
        .capabilities
        .insert(VM_MOUNTS.to_owned(), FLAG_SET.to_owned());
    match store_image(vm.store()) {
        Ok(image) => {
            hello
                .capabilities
                .insert(VM_IMAGE_CAPABILITY.to_owned(), image.to_string());
            None
        }
        Err(why) => Some(format!(
            "--vm-store: no guest image is reported, so no VM job is sent \
             here: {why}"
        )),
    }
}

#[cfg(test)]
#[path = "vm_tests.rs"]
mod tests;
