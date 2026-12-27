//! [`Lease`]: the cgroup of one VM run on a Linux host, `<parent>/vm-<run id>` under the
//! agent's actions cgroup. It is made with [`LeasePolicy::Vm`] before the VM's thread
//! starts, holds the VM's monitor process in its child [`js_contain::cgroup::VMM_CHILD`],
//! and is read for the run's usage and killed and removed when the VM ends
//! (`docs/design/vm-leases-linux.md`, 2.3 and 2.8). Where the host has no cgroups (the
//! Mac) no lease exists: [`Lease`] has no value there.

/// What the name of a VM run's lease cgroup begins with, before the run id. No container's lease
/// begins with it. The update hook finds the VM runs of a Linux host by it.
pub(crate) const LEASE_PREFIX: &str = "vm-";

#[cfg(not(target_os = "linux"))]
pub(super) use absent::Lease;
#[cfg(target_os = "linux")]
pub(super) use linux::Lease;

#[cfg(target_os = "linux")]
mod linux {
    use std::io;
    use std::path::{Path, PathBuf};

    use js_agent_wire::{CpuThrottle, JobUsage};
    use js_contain::cgroup::{LeaseCgroup, LeasePolicy};
    use js_contain::cgroup_usage::NumaSample;
    use js_types::Resources;

    use super::LEASE_PREFIX;
    use crate::vm::runtime::VmCgroups;

    /// One VM run's lease cgroup.
    #[derive(Debug)]
    pub(in crate::vm) struct Lease {
        cgroup: LeaseCgroup,
    }

    impl Lease {
        /// The lease of the run `name`, as a lease that was made names it; nothing is
        /// created or read.
        pub(in crate::vm) fn at(cgroups: &VmCgroups, name: &str) -> Option<Self> {
            Some(Self::named(cgroups, name))
        }

        /// The lease cgroup `vm-<name>` below the platform's parent.
        fn named(cgroups: &VmCgroups, name: &str) -> Self {
            let leaf = format!("{LEASE_PREFIX}{name}");
            Self {
                cgroup: LeaseCgroup::at(&cgroups.mount, &cgroups.parent, &leaf),
            }
        }

        /// Makes the lease of the run `name` from its booking (`cpu_millis`, `memory_bytes`).
        /// A cgroup left half-made by a failure is removed before the error returns.
        pub(in crate::vm) fn make(
            cgroups: &VmCgroups,
            name: &str,
            (cpu_millis, memory_bytes): (u64, u64),
        ) -> Result<Self, String> {
            let lease = Self::named(cgroups, name);
            let booking = Resources::default()
                .with_cpu_millis(cpu_millis)
                .with_memory_bytes(memory_bytes);
            if let Err(why) = lease.cgroup.create_with(&booking, None, LeasePolicy::Vm) {
                let cleaned = lease.remove();
                let left = cleaned.err().map(|e| format!("; {e}")).unwrap_or_default();
                return Err(format!(
                    "make the lease cgroup {}: {why}{left}",
                    lease.dir().display()
                ));
            }
            Ok(lease)
        }

        /// The lease's directory.
        pub(in crate::vm) fn dir(&self) -> &Path {
            self.cgroup.dir()
        }

        /// The directory of the lease's child cgroup, where the VM's monitor runs.
        pub(in crate::vm) fn vmm_dir(&self) -> PathBuf {
            self.cgroup.vmm_dir()
        }

        /// Whether the lease's directory exists.
        pub(in crate::vm) fn exists(&self) -> bool {
            self.dir().is_dir()
        }

        /// Writes the lease's `cgroup.kill`: every process in it ends. A lease that is not
        /// there has nothing to kill; any other failure is warned of, and the removal that
        /// follows reports whether anything is left.
        pub(in crate::vm) fn kill(&self) {
            match self.cgroup.kill() {
                Ok(()) => {}
                Err(why) if why.kind() == io::ErrorKind::NotFound => {}
                Err(why) => {
                    tracing::warn!(
                        lease = %self.dir().display(),
                        "the VM's lease cgroup was not killed: {why}"
                    );
                }
            }
        }

        /// Removes the lease and its child; a lease that is already gone is removed.
        pub(in crate::vm) fn remove(&self) -> Result<(), String> {
            self.cgroup.remove().map_err(|why| why.to_string())
        }

        /// What the lease counted: its peak memory and CPU time, with the throttle counts
        /// and the CPU pressure when the files are there; as a container's lease is read
        /// (`crun`). `None` when the peak or the CPU time cannot be read.
        pub(in crate::vm) fn usage(&self) -> Option<JobUsage> {
            let counted = NumaSample::default().finish(self.dir());
            let cpu_throttle = counted.cpu_periods.zip(counted.cpu_throttled_periods).map(
                |(periods, throttled_periods)| CpuThrottle {
                    periods,
                    throttled_periods,
                },
            );
            Some(JobUsage {
                peak_memory_bytes: counted.memory_peak_bytes?,
                cpu_usage_usec: counted.cpu_usage_micros?,
                cpu_throttle,
                cpu_pressure_some_usec: counted.cpu_pressure_some_micros,
                cpu_peak: None,
                peak_swap_bytes: counted.memory_swap_peak_bytes,
                peak_open_files: None,
            })
        }
    }
}

#[cfg(not(target_os = "linux"))]
mod absent {
    use std::path::{Path, PathBuf};

    use js_agent_wire::JobUsage;

    use crate::vm::runtime::VmCgroups;

    /// A lease cgroup, which no host but a Linux one has: this type has no value, so every
    /// method below is never reached.
    #[derive(Debug)]
    pub(in crate::vm) enum Lease {}

    impl Lease {
        /// None: there are no cgroups to name.
        pub(in crate::vm) fn at(_cgroups: &VmCgroups, _name: &str) -> Option<Self> {
            None
        }

        /// Refused: a lease cgroup is Linux's.
        pub(in crate::vm) fn make(
            _cgroups: &VmCgroups,
            _name: &str,
            _booking: (u64, u64),
        ) -> Result<Self, String> {
            Err("a VM lease cgroup is made on Linux only".to_owned())
        }

        pub(in crate::vm) fn dir(&self) -> &Path {
            match *self {}
        }

        pub(in crate::vm) fn vmm_dir(&self) -> PathBuf {
            match *self {}
        }

        pub(in crate::vm) fn exists(&self) -> bool {
            match *self {}
        }

        pub(in crate::vm) fn kill(&self) {
            match *self {}
        }

        pub(in crate::vm) fn remove(&self) -> Result<(), String> {
            match *self {}
        }

        pub(in crate::vm) fn usage(&self) -> Option<JobUsage> {
            match *self {}
        }
    }
}
