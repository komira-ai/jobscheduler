//! The host contract: the capabilities an agent reports about what its host can run
//! jobs with, and the check a pool makes of them at admission.
//!
//! An agent reports these keys in its hello, from what it actually finds, and an
//! operator cannot set them ([`DETECTED_KEYS`]):
//!
//! | Key | Value | Reported when |
//! |---|---|---|
//! | [`RUNTIME`] | an [`ExecMode`] name: `container` or `sandbox-exec` | the program the agent runs jobs with was found and ran |
//! | [`GPU_TOOLKIT`] | [`FLAG_SET`] | the host offers GPUs and the toolkit check passed |
//! | [`GPU_PASSTHROUGH`] | [`FLAG_SET`] | the crun runtime gives a job the device nodes of the GPUs it booked |
//! | [`EXEC`] | an [`ExecMode`] name | the agent runs jobs, in that mode |
//! | [`DISK_GIB`] | whole GiB | the agent has a work volume (`--scratch-root`) and could read its free space |
//! | [`MEMORY_CAP_BYTES`] | whole bytes | the agent runs on Linux and a cgroup on its own path (`jobscheduler.slice`, which the js-agent package caps at 85% of the host) has a `memory.max` other than `max`: the lowest such value |
//! | [`SWAP_BYTES`] | whole bytes | the agent runs on Linux and read `SwapTotal` of `/proc/meminfo` |
//! | [`ZSWAP`] | [`FLAG_SET`] | the agent runs on Linux and zswap's `enabled` parameter (`/sys/module/zswap/parameters/enabled`) reads `Y` |
//! | [`COMPRESSOR`] | `true` or `false` | the agent runs on macOS and read `vm.compressor.config.compressor_active` and `vm.compressor.config.swap_active`: `true` when both are 1 |
//! | [`RUN_FILES`] | [`FLAG_SET`] | the agent runs containers and writes a start's run files |
//! | [`SCRATCH_QUOTA`] | [`SCRATCH_QUOTA_PROJECT`] | the agent enforces a quota on each run's scratch disk |
//! | [`SCRATCH_DEFAULT_GIB`] | whole GiB | the quota it enforces on a run that names none |
//! | [`BUNDLE`] | the held bundle manifest digests, `sha256:<hex>`, comma-separated | the agent has a bundle store and holds at least one bundle |
//! | [`BUNDLE_ROOT`] | the absolute path of the bundle store | the agent has a bundle store |
//! | [`LAYERED_ROOTFS`] | [`FLAG_SET`] | the agent reads a job start's layers, mounts and host ports, and its runtime and kernel can make them (or refuse by name what they cannot) |
//! | [`VM_MOUNTS`] | [`FLAG_SET`] | the agent runs VM jobs and makes a VM job's mounts in its guest: each `READ_ONLY` mount an inputs disk, the `READ_WRITE` mount the place its outputs are copied to |
//! | [`FULL_DISK_ACCESS`] | `granted`, `not-granted` or `undetermined` | the agent runs native jobs on a Mac and found at start whether it holds Full Disk Access; only `granted` runs native jobs |
//! | [`FUSE_DEVICE`] | [`FLAG_SET`] | the agent gives a contained job that asks for it the FUSE device alone, no capability (`--allow-fuse-device`), its kernel is at least 4.18, and `/dev/fuse` is the kernel's FUSE device (char 10:229) |
//! | [`FUSE_JOBS`] | [`FLAG_SET`] | the agent runs contained jobs that ask for FUSE (`--allow-fuse-jobs`), its kernel is at least 6.14, and `/dev/fuse` is the kernel's FUSE device (char 10:229) |
//! | [`FUSE_URING`] | [`FLAG_SET`] | as [`FUSE_JOBS`], and the fuse module's `enable_uring` is on and `kernel.io_uring_disabled` is 0, so FUSE over io_uring is usable; reported only together with [`FUSE_JOBS`] |
//! | [`OS_VERSION`] | the major version of the host's operating system, a decimal number such as `26` | the agent runs on macOS and could read the version |
//! | [`XCODE`] | the builds of the Xcodes installed in `/Applications` that answered the agent's survey, ascending, comma-separated | the agent runs on macOS and at least one Xcode is ready |
//! | [`UNIX_SOCKETS`] | [`FLAG_SET`] | the agent runs native jobs on a Mac and its `--native-network` ceiling is loopback or above, so it can give a job Unix sockets below the run's own directory |
//! | [`LOCAL_MOUNTS`] | [`FLAG_SET`] | the agent runs native jobs on a Mac, which can allow a job to mount a file system below its own run directory and unmounts it when the run ends |
//! | [`OPEN_FILES_BUDGET`], [`OPEN_FILES_PER_JOB`], [`OPEN_FILES_DEFAULT`] | whole numbers of open files ([`crate::HostOpenFiles`]) | the agent runs native jobs on a Mac: half of `kern.maxfiles`, the most one job may be charged, and a slot's share |
//! | `mount-provider.<name>` ([`mount_provider_key`]) | [`FLAG_SET`] | the agent reports layered rootfs or VM mounts and was given the node-local provider `<name>` (`--mount-provider`) |
//!
//! A job request may require [`EXEC`] (the same mode), [`DISK_GIB`] (at least that
//! much free disk), [`LAYERED_ROOTFS`], [`VM_MOUNTS`], [`FUSE_DEVICE`], [`FUSE_JOBS`], [`FUSE_URING`], a `mount-provider.<name>` key (the same
//! value), [`XCODE`] (one build the host has), [`OS_VERSION`] (at least that major
//! version), [`UNIX_SOCKETS`] and [`LOCAL_MOUNTS`]; see [`crate::Request`]. The provider keys are a family, not names, so they are
//! not among [`DETECTED_KEYS`]: [`is_mount_provider_key`] says whether a key is one.
//!
//! A pool that declares an execution mode makes a [`HostContract`] of it: `runtime` must
//! equal the mode, and a host booked GPUs also needs `gpu-toolkit`. The check is
//! [`HostContract::check`]; it answers with the [`Breach`] that decides which refusal
//! the registry sends. Keys missing from a report are never filled in: an agent that
//! predates the contract reports none of them.

use std::collections::BTreeMap;

use js_types::ExecMode;

use crate::open_files::{OPEN_FILES_BUDGET, OPEN_FILES_DEFAULT, OPEN_FILES_PER_JOB};

/// The capability key of the program the agent runs jobs with.
pub const RUNTIME: &str = "runtime";

/// The capability key of a working GPU container toolkit.
pub const GPU_TOOLKIT: &str = "gpu-toolkit";

/// The capability key of the mode the agent runs jobs in.
pub const EXEC: &str = js_types::EXEC_KEY;

/// The capability key of the major version of the host's operating system (`26`: macOS 26).
/// A job names the least version it needs under it, and a host is capable when it reports
/// that major version or a later one.
pub const OS_VERSION: &str = js_types::OS_VERSION_KEY;

/// The capability key of the ready Xcodes a Mac's agent found: their builds (`16C5032a`, the
/// `ProductBuildVersion` of each `Xcode*.app` that answered the agent's survey), ascending
/// and comma-separated in the one value a hello holds per key. A job names one build under
/// it, and a host is capable when
/// that build is among its builds (membership, not equality).
pub const XCODE: &str = "xcode";

/// The capability key of a Mac agent that can give a native job Unix sockets: the network
/// level `loopback_unix`, the loopback interface plus binding and connecting Unix sockets
/// below the run's own directory. Its value is [`FLAG_SET`]. The agent reports it when its
/// `--native-network` ceiling is loopback or above. An agent without it fails to decode a
/// start at that level and runs nothing, so a job that asks for Unix sockets is placed only
/// on a host that reports this key. An operator cannot set it with a flag; a request
/// compares it exactly.
pub const UNIX_SOCKETS: &str = "unix-sockets";

/// The capability key of a Mac agent that can allow a native job to mount a file system
/// below its own run directory (`local_mounts` of a start's `run`) and unmounts everything
/// mounted there when the run ends. Its value is [`FLAG_SET`]. An agent without it ignores
/// the field and would run the job with the mount denied, so a job that asks for it is
/// placed only on a host that reports this key, and its start is sent only there. An
/// operator cannot set it with a flag; a request compares it exactly.
pub const LOCAL_MOUNTS: &str = "local-mounts";

/// The capability key of whether the Mac's agent holds Full Disk Access (the privacy service
/// `SystemPolicyAllFiles`), which a native job needs of the host: the agent lists the privacy
/// database's directory at start. Its value is `granted`, `not-granted` or `undetermined`
/// (the listing failed for a reason other than a refusal); an agent whose value is not
/// `granted` refuses every native job (`no-full-disk-access`). A host's listing shows the value
/// as reported. An operator cannot set it with a flag, and a request cannot name it.
pub const FULL_DISK_ACCESS: &str = "full-disk-access";

/// The capability key of the free disk, in whole GiB, of the volume jobs work on.
pub const DISK_GIB: &str = js_types::DISK_GIB_KEY;

/// The capability key of the memory cap of the jobs together, in bytes: the lowest `memory.max`
/// of the cgroup the agent runs in and of each cgroup above it (the js-agent package gives
/// `jobscheduler.slice` `MemoryMax=85%`), which the kernel holds the agent and every job it starts
/// to. An agent on Linux reports it when that path has a limit, and never on a Mac. The placer
/// judges a host's memory by its jobs' memory curves only when the host reports a cap at or
/// below its memory; every other host keeps the flat memory test
/// (`docs/design/memory-over-time.md`, section 1). A request cannot name it.
pub const MEMORY_CAP_BYTES: &str = "memory-cap-bytes";

/// The capability key of the host's swap size, in whole bytes: `SwapTotal` of `/proc/meminfo` as
/// the agent last read it, 0 for a host with no swap. Derived from the hello's (or a later
/// heartbeat's) `swap_bytes` when the server builds the host's shape; an agent cannot claim it any
/// other way and a request cannot name it.
pub const SWAP_BYTES: &str = js_types::SWAP_BYTES_KEY;

/// The capability key of zswap being on: [`FLAG_SET`] when the agent last stated zswap on, absent
/// otherwise. Derived from the hello's (or a later heartbeat's) `zswap` when the server builds the
/// host's shape; an agent cannot claim it any other way and a request cannot name it.
pub const ZSWAP: &str = js_types::ZSWAP_KEY;

/// The capability key of macOS's compressor and swap: `true` when the agent's hello stated both
/// active, `false` when it stated either inactive, absent when it stated nothing. Derived from the
/// hello's `compressor` when the server builds the host's shape; an agent cannot claim it any
/// other way and a request cannot name it.
pub const COMPRESSOR: &str = js_types::COMPRESSOR_KEY;

/// The capability key of an agent that writes a start's run files (`JobSpec::files`) and
/// mounts them at `/run/js-files`. An agent without it ignores the field, so the server
/// sends a start with files only to a host that reports it as [`FLAG_SET`].
pub const RUN_FILES: &str = "run-files";

/// The capability key of an agent that bounds a run's scratch disk with a project quota
/// and refuses a run it has no room for. Its value is [`SCRATCH_QUOTA_PROJECT`]. An agent
/// without it runs a job's `disk_bytes` unbounded, so the server sends a job that sets it
/// only to a host that reports this key, and a pool that names it in its capabilities
/// must book disk (`disk_bytes` above zero in its shape).
pub const SCRATCH_QUOTA: &str = "scratch-quota";

/// The value of [`SCRATCH_QUOTA`] for a quota enforced by an XFS project quota.
pub const SCRATCH_QUOTA_PROJECT: &str = "project";

/// The capability key of the quota, in whole GiB, the agent enforces on a run that names
/// no `disk_bytes`. Reported with [`SCRATCH_QUOTA`]; the server books it for such a run.
pub const SCRATCH_DEFAULT_GIB: &str = "scratch-default-gib";

/// The capability key of the bundles a host holds: the manifest digests (`sha256:<hex>`),
/// comma-separated, in ascending order. A job that names a bundle goes to a host that holds
/// it, because a host does not fetch one by default.
pub const BUNDLE: &str = "bundle";

/// The capability key of the bundle store's root path, a fact: tools embed it in their
/// output, so a fleet uses one path and a host with another is not eligible.
pub const BUNDLE_ROOT: &str = "bundle-root";

/// The capability key of an agent whose crun runtime gives a job the device nodes, driver
/// mounts and variables of the GPUs it booked (`--gpu-device`). Its value is [`FLAG_SET`].
/// It tells the operator so; a GPU job is placed by the GPUs a host reports, and no pool or
/// request reads this key.
pub const GPU_PASSTHROUGH: &str = "gpu-passthrough";

/// The capability key of an agent that reads a job start's `layers`, `mounts` and
/// `host_ports` (`js_agent_wire::JobStartSpec`) and refuses by name what its runtime cannot
/// make of them. Its value is [`FLAG_SET`]. An agent without it ignores the three fields and
/// would run the job on its image alone, so a job that sets any of them is placed only on a
/// host that reports this key, and its start is sent only there. A request compares it
/// exactly.
pub const LAYERED_ROOTFS: &str = "layered-rootfs";

/// The capability key of an agent that runs a VM job's `mounts` (`js_agent_wire::JobStartSpec`
/// of the kind `vm`) in its guest: each `READ_ONLY` mount an inputs disk of the VM, the one
/// `READ_WRITE` mount the place the job's outputs are copied to after the guest exits
/// (`docs/design/vm-leases-linux.md`, section 9). Its value is [`FLAG_SET`]. An agent without it
/// refuses a VM start with mounts, so a VM job that names any is placed only on a host that
/// reports this key, and its start is sent only there; such a job does not ask for
/// [`LAYERED_ROOTFS`], since the guest makes its mounts, not the agent's container runtime. A
/// request compares it exactly.
pub const VM_MOUNTS: &str = "vm-mounts";

/// The capability key of an agent that gives a contained job the FUSE device alone
/// (`--allow-fuse-device`): `/dev/fuse` and its device rule, no capability and the job's usual
/// seccomp filter, so the job mounts FUSE from a user namespace it makes itself. Its value is
/// [`FLAG_SET`]. The agent reports it only when its kernel is at least 4.18 (a user namespace
/// may mount `fuse`) and `/dev/fuse` is the kernel's FUSE device (char 10:229). An agent without
/// it runs a job that asks for the device without it, so such a job is placed only on a host
/// that reports this key. An operator cannot set it with a flag; a request compares it exactly.
pub const FUSE_DEVICE: &str = "fuse-device";

/// The capability key of an agent that gives a contained job the FUSE device (`--allow-fuse-jobs`):
/// `/dev/fuse` and `CAP_SYS_ADMIN` of the container's own user namespace. Its value is
/// [`FLAG_SET`]. The agent reports it only when its kernel is at least 6.14 and `/dev/fuse` is
/// the kernel's FUSE device (char 10:229). An agent without it runs a job that asks for FUSE
/// without the device, so such a job is placed only on a host that reports this key, and its
/// start is sent only there. An operator cannot set it with a flag; a request compares it
/// exactly.
pub const FUSE_JOBS: &str = "fuse-jobs";

/// The capability key of a host where FUSE over io_uring is usable: the agent reports
/// [`FUSE_JOBS`], the fuse module's `enable_uring` is on and `kernel.io_uring_disabled` is 0.
/// Its value is [`FLAG_SET`]. It is reported only together with [`FUSE_JOBS`]. An operator
/// cannot set it with a flag; a request compares it exactly.
pub const FUSE_URING: &str = "fuse-uring";

/// The value of a capability that is a flag: present means set.
pub const FLAG_SET: &str = "true";

/// The prefix of the capability key of a node-local mount provider an agent was given:
/// `mount-provider.<name>` ([`mount_provider_key`]). Its value is [`FLAG_SET`]. A job
/// that names the provider `<name>` for a layer or a mount requires the key, so it is
/// placed only on a host that reports it, and its start is sent only there. An operator
/// cannot set such a key with a flag; a request compares it exactly.
pub const MOUNT_PROVIDER_PREFIX: &str = "mount-provider.";

/// The capability key of the mount provider `name`: [`MOUNT_PROVIDER_PREFIX`] and the name.
#[must_use]
pub fn mount_provider_key(name: &str) -> String {
    format!("{MOUNT_PROVIDER_PREFIX}{name}")
}

/// Whether `key` is a mount provider's key: [`MOUNT_PROVIDER_PREFIX`] and a name of at
/// least one byte.
#[must_use]
pub fn is_mount_provider_key(key: &str) -> bool {
    key.strip_prefix(MOUNT_PROVIDER_PREFIX)
        .is_some_and(|name| !name.is_empty())
}

/// The keys an agent detects and an operator cannot set with a flag.
pub const DETECTED_KEYS: &[&str] = &[
    RUNTIME,
    GPU_TOOLKIT,
    GPU_PASSTHROUGH,
    EXEC,
    DISK_GIB,
    MEMORY_CAP_BYTES,
    SWAP_BYTES,
    ZSWAP,
    COMPRESSOR,
    RUN_FILES,
    SCRATCH_QUOTA,
    SCRATCH_DEFAULT_GIB,
    BUNDLE,
    BUNDLE_ROOT,
    LAYERED_ROOTFS,
    VM_MOUNTS,
    FUSE_DEVICE,
    FUSE_JOBS,
    FUSE_URING,
    LOCAL_MOUNTS,
    UNIX_SOCKETS,
    OS_VERSION,
    XCODE,
    FULL_DISK_ACCESS,
    OPEN_FILES_BUDGET,
    OPEN_FILES_DEFAULT,
    OPEN_FILES_PER_JOB,
];

/// How a report fails a [`HostContract`]. Each names the capability at fault.
#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub enum Breach {
    /// A capability the contract needs is not in the report (or, for the toolkit, is not
    /// set): the host has no runtime, or no working toolkit.
    #[error("the host contract needs the capability {field}")]
    Missing {
        /// The capability key.
        field: &'static str,
    },
    /// A capability names a mode other than the pool's.
    #[error("the capability {field} names another execution mode than the pool's")]
    Mismatch {
        /// The capability key.
        field: &'static str,
    },
}

impl Breach {
    /// The capability key at fault.
    #[must_use]
    pub fn field(self) -> &'static str {
        match self {
            Self::Missing { field } | Self::Mismatch { field } => field,
        }
    }
}

/// What a pool requires of the hosts that join it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct HostContract {
    exec: ExecMode,
    gpus: bool,
}

impl HostContract {
    /// The contract of a pool whose hosts run jobs in `exec`; `gpus` is whether the pool
    /// offers GPUs, which makes the toolkit part of the contract.
    #[must_use]
    pub fn new(exec: ExecMode, gpus: bool) -> Self {
        Self { exec, gpus }
    }

    /// Checks the capabilities a hello reported, in this order, and answers with the
    /// first breach:
    ///
    /// 1. `exec`, when reported, differs from the pool's mode: [`Breach::Mismatch`] on `exec`.
    /// 2. `runtime` is not reported: [`Breach::Missing`] on `runtime`.
    /// 3. `runtime` differs from the pool's mode: [`Breach::Mismatch`] on `runtime`.
    /// 4. The pool has GPUs and `gpu-toolkit` is not [`FLAG_SET`]: [`Breach::Missing`] on
    ///    `gpu-toolkit`.
    ///
    /// # Errors
    ///
    /// The first [`Breach`] of the list above.
    pub fn check(&self, reported: &BTreeMap<String, String>) -> Result<(), Breach> {
        let mode = self.exec.name();
        let differs = |key: &str| reported.get(key).is_some_and(|value| value != mode);
        if differs(EXEC) {
            return Err(Breach::Mismatch { field: EXEC });
        }
        if !reported.contains_key(RUNTIME) {
            return Err(Breach::Missing { field: RUNTIME });
        }
        if differs(RUNTIME) {
            return Err(Breach::Mismatch { field: RUNTIME });
        }
        let toolkit = reported.get(GPU_TOOLKIT).map(String::as_str) == Some(FLAG_SET);
        if self.gpus && !toolkit {
            return Err(Breach::Missing { field: GPU_TOOLKIT });
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn report(pairs: &[(&str, &str)]) -> BTreeMap<String, String> {
        pairs
            .iter()
            .map(|(k, v)| ((*k).to_owned(), (*v).to_owned()))
            .collect()
    }

    /// Asserts each step of the check on its own, so the order of the list in
    /// [`HostContract::check`] is the order that decides: a report that breaks two steps
    /// gets the first one's breach.
    #[test]
    fn the_first_breach_decides() {
        let pool = HostContract::new(ExecMode::Container, true);
        let whole = [
            (RUNTIME, "container"),
            (EXEC, "container"),
            (GPU_TOOLKIT, "true"),
        ];
        assert_eq!(pool.check(&report(&whole)), Ok(()));

        let none = report(&[]);
        assert_eq!(pool.check(&none), Err(Breach::Missing { field: RUNTIME }));

        let other_exec = report(&[(RUNTIME, "container"), (EXEC, "sandbox-exec")]);
        let breach = Breach::Mismatch { field: EXEC };
        assert_eq!(pool.check(&other_exec), Err(breach));
        assert_eq!(breach.field(), "exec");

        let other_runtime = report(&[(RUNTIME, "sandbox-exec"), (GPU_TOOLKIT, "true")]);
        let breach = Breach::Mismatch { field: RUNTIME };
        assert_eq!(pool.check(&other_runtime), Err(breach));
        assert_eq!(breach.field(), "runtime");

        let no_toolkit = report(&[(RUNTIME, "container"), (EXEC, "container")]);
        let breach = Breach::Missing { field: GPU_TOOLKIT };
        assert_eq!(pool.check(&no_toolkit), Err(breach));
        assert!(breach.to_string().contains("gpu-toolkit"));
        assert_eq!(breach.field(), "gpu-toolkit");
        let said = Breach::Mismatch { field: RUNTIME }.to_string();
        assert!(said.contains("another execution mode"), "{said}");
        let unset = report(&[(RUNTIME, "container"), (GPU_TOOLKIT, "false")]);
        assert_eq!(pool.check(&unset), Err(breach));
    }

    /// Asserts that a pool without GPUs does not ask for the toolkit, and that a report
    /// with no `exec` passes when `runtime` is right (an agent need not name both).
    #[test]
    fn a_pool_without_gpus_needs_no_toolkit() {
        let pool = HostContract::new(ExecMode::SandboxExec, false);
        let mac = report(&[(RUNTIME, "sandbox-exec")]);
        assert_eq!(pool.check(&mac), Ok(()));
        let container = report(&[(RUNTIME, "container")]);
        let breach = Breach::Mismatch { field: RUNTIME };
        assert_eq!(pool.check(&container), Err(breach));
    }
}
