# =============================================================================
# host.mojo: the host contract: the capabilities an agent reports about what
# its host can run jobs with, and the check a pool makes of them at admission.
#
# The port of `js_caps::host` (crates/js-caps/src/host.rs), with the unit tests
# of that file in tests/test_host_contract.mojo.
#
# An agent reports these keys in its hello, from what it actually finds, and
# an operator cannot set them (`detected_keys`): `runtime` (the program the
# agent runs jobs with), `gpu-toolkit`, `gpu-passthrough`, `exec`, `disk-gib`,
# `memory-cap-bytes`, `swap-bytes`, `zswap`, `compressor`, `run-files`,
# `scratch-quota`, `scratch-default-gib`, `bundle`, `bundle-root`,
# `layered-rootfs`, `vm-mounts`, `full-disk-access`, `fuse-device`,
# `fuse-jobs`, `fuse-uring`, `os_version`, `xcode`, `unix-sockets`,
# `local-mounts`, the three open-file keys (`js_caps.open_files`) and the
# `mount-provider.<name>` family (`mount_provider_key`), which is not a fixed
# name and so is not among the detected keys.
#
# A pool that declares an execution mode makes a `HostContract` of it:
# `runtime` must equal the mode, and a host booked GPUs also needs
# `gpu-toolkit`. The check is `HostContract.check`; it answers with the
# `Breach` that decides which refusal the registry sends. Keys missing from a
# report are never filled in: an agent that predates the contract reports none
# of them.
#
# What the port does differently from Rust:
#
#   - The Rust constant `DETECTED_KEYS` (a static slice of strings) is the
#     function `detected_keys()`.
#   - `Breach` is a struct holding its variant and the capability key at
#     fault; `HostContract.check` raises the `Breach` it would return as an
#     error.
#   - The `FLAG_SET` flag value and the keys that `js_types` names
#     (`EXEC`, `OS_VERSION`, `DISK_GIB`, `SWAP_BYTES`, `ZSWAP`, `COMPRESSOR`)
#     are the `js_types` constants, never a second copy.
# =============================================================================

from js_types import (
    COMPRESSOR_KEY,
    DISK_GIB_KEY,
    EXEC_KEY,
    ExecMode,
    OS_VERSION_KEY,
    SWAP_BYTES_KEY,
    TextMap,
    ZSWAP_KEY,
)

from .open_files import (
    OPEN_FILES_BUDGET,
    OPEN_FILES_DEFAULT,
    OPEN_FILES_PER_JOB,
)

# The capability key of the program the agent runs jobs with.
comptime RUNTIME: StaticString = "runtime"
# The capability key of a working GPU container toolkit.
comptime GPU_TOOLKIT: StaticString = "gpu-toolkit"
# The capability key of the mode the agent runs jobs in.
comptime EXEC: StaticString = EXEC_KEY
# The capability key of the major version of the host's operating system (`26`:
# macOS 26). A job names the least version it needs under it, and a host is
# capable when it reports that major version or a later one.
comptime OS_VERSION: StaticString = OS_VERSION_KEY
# The capability key of the ready Xcodes a Mac's agent found: their builds
# (`16C5032a`), ascending and comma-separated in the one value a hello holds
# per key. A job names one build under it, and a host is capable when that
# build is among its builds (membership, not equality).
comptime XCODE: StaticString = "xcode"
# The capability key of a Mac agent that can give a native job Unix sockets
# below the run's own directory. Its value is `FLAG_SET`; a request compares it
# exactly.
comptime UNIX_SOCKETS: StaticString = "unix-sockets"
# The capability key of a Mac agent that can allow a native job to mount a file
# system below its own run directory. Its value is `FLAG_SET`; a request
# compares it exactly.
comptime LOCAL_MOUNTS: StaticString = "local-mounts"
# The capability key of whether the Mac's agent holds Full Disk Access: its
# value is `granted`, `not-granted` or `undetermined`. A request cannot name it.
comptime FULL_DISK_ACCESS: StaticString = "full-disk-access"
# The capability key of the free disk, in whole GiB, of the volume jobs work
# on.
comptime DISK_GIB: StaticString = DISK_GIB_KEY
# The capability key of the memory cap of the jobs together, in bytes: the
# lowest `memory.max` of the cgroup the agent runs in and of each cgroup above
# it. An agent on Linux reports it when that path has a limit, and never on a
# Mac. A request cannot name it.
comptime MEMORY_CAP_BYTES: StaticString = "memory-cap-bytes"
# The capability key of the host's swap size, in whole bytes: `SwapTotal` of
# `/proc/meminfo` as the agent last read it, 0 for a host with no swap. Derived
# from the hello's (or a later heartbeat's) `swap_bytes` when the server builds
# the host's shape; an agent cannot claim it any other way and a request cannot
# name it.
comptime SWAP_BYTES: StaticString = SWAP_BYTES_KEY
# The capability key of zswap being on: `FLAG_SET` when the agent last stated
# zswap on, absent otherwise. Derived from the hello's (or a later heartbeat's)
# `zswap` when the server builds the host's shape; an agent cannot claim it any
# other way and a request cannot name it.
comptime ZSWAP: StaticString = ZSWAP_KEY
# The capability key of macOS's compressor and swap: `true` when the agent's
# hello stated both active, `false` when it stated either inactive, absent when
# it stated nothing. A request cannot name it.
comptime COMPRESSOR: StaticString = COMPRESSOR_KEY
# The capability key of an agent that writes a start's run files and mounts
# them at `/run/js-files`. The server sends a start with files only to a host
# that reports it as `FLAG_SET`.
comptime RUN_FILES: StaticString = "run-files"
# The capability key of an agent that bounds a run's scratch disk with a
# project quota and refuses a run it has no room for. Its value is
# `SCRATCH_QUOTA_PROJECT`.
comptime SCRATCH_QUOTA: StaticString = "scratch-quota"
# The value of `SCRATCH_QUOTA` for a quota enforced by an XFS project quota.
comptime SCRATCH_QUOTA_PROJECT: StaticString = "project"
# The capability key of the quota, in whole GiB, the agent enforces on a run
# that names no `disk_bytes`. Reported with `SCRATCH_QUOTA`.
comptime SCRATCH_DEFAULT_GIB: StaticString = "scratch-default-gib"
# The capability key of the bundles a host holds: the manifest digests
# (`sha256:<hex>`), comma-separated, in ascending order.
comptime BUNDLE: StaticString = "bundle"
# The capability key of the bundle store's root path, a fact: a fleet uses one
# path and a host with another is not eligible.
comptime BUNDLE_ROOT: StaticString = "bundle-root"
# The capability key of an agent whose crun runtime gives a job the device
# nodes, driver mounts and variables of the GPUs it booked. Its value is
# `FLAG_SET`. No pool or request reads this key.
comptime GPU_PASSTHROUGH: StaticString = "gpu-passthrough"
# The capability key of an agent that reads a job start's layers, mounts and
# host ports and refuses by name what its runtime cannot make of them. Its value
# is `FLAG_SET`; a request compares it exactly.
comptime LAYERED_ROOTFS: StaticString = "layered-rootfs"
# The capability key of an agent that runs a VM job's mounts in its guest. Its
# value is `FLAG_SET`; a request compares it exactly.
comptime VM_MOUNTS: StaticString = "vm-mounts"
# The capability key of an agent that gives a contained job the FUSE device
# alone (`--allow-fuse-device`). Its value is `FLAG_SET`; a request compares it
# exactly.
comptime FUSE_DEVICE: StaticString = "fuse-device"
# The capability key of an agent that gives a contained job the FUSE device and
# `CAP_SYS_ADMIN` of the container's own user namespace (`--allow-fuse-jobs`).
# Its value is `FLAG_SET`; a request compares it exactly.
comptime FUSE_JOBS: StaticString = "fuse-jobs"
# The capability key of a host where FUSE over io_uring is usable. Its value is
# `FLAG_SET`; it is reported only together with `FUSE_JOBS`.
comptime FUSE_URING: StaticString = "fuse-uring"
# The value of a capability that is a flag: present means set.
comptime FLAG_SET: StaticString = "true"
# The prefix of the capability key of a node-local mount provider an agent was
# given: `mount-provider.<name>` (`mount_provider_key`). Its value is
# `FLAG_SET`; a request compares it exactly.
comptime MOUNT_PROVIDER_PREFIX: StaticString = "mount-provider."


def mount_provider_key(name: String) -> String:
    """The capability key of the mount provider `name`:
    `MOUNT_PROVIDER_PREFIX` and the name."""
    return String(MOUNT_PROVIDER_PREFIX) + name


def is_mount_provider_key(key: String) -> Bool:
    """Whether `key` is a mount provider's key: `MOUNT_PROVIDER_PREFIX` and a
    name of at least one byte."""
    var prefix = String(MOUNT_PROVIDER_PREFIX)
    return key.startswith(prefix) and key.byte_length() > prefix.byte_length()


def detected_keys() -> List[String]:
    """The keys an agent detects and an operator cannot set with a flag, in
    the order the Rust list gives them."""
    var out = List[String]()
    out.append(String(RUNTIME))
    out.append(String(GPU_TOOLKIT))
    out.append(String(GPU_PASSTHROUGH))
    out.append(String(EXEC))
    out.append(String(DISK_GIB))
    out.append(String(MEMORY_CAP_BYTES))
    out.append(String(SWAP_BYTES))
    out.append(String(ZSWAP))
    out.append(String(COMPRESSOR))
    out.append(String(RUN_FILES))
    out.append(String(SCRATCH_QUOTA))
    out.append(String(SCRATCH_DEFAULT_GIB))
    out.append(String(BUNDLE))
    out.append(String(BUNDLE_ROOT))
    out.append(String(LAYERED_ROOTFS))
    out.append(String(VM_MOUNTS))
    out.append(String(FUSE_DEVICE))
    out.append(String(FUSE_JOBS))
    out.append(String(FUSE_URING))
    out.append(String(LOCAL_MOUNTS))
    out.append(String(UNIX_SOCKETS))
    out.append(String(OS_VERSION))
    out.append(String(XCODE))
    out.append(String(FULL_DISK_ACCESS))
    out.append(String(OPEN_FILES_BUDGET))
    out.append(String(OPEN_FILES_DEFAULT))
    out.append(String(OPEN_FILES_PER_JOB))
    return out^


struct Breach(Copyable, Movable, Equatable, Writable):
    """How a report fails a `HostContract`. Each names the capability at
    fault. Built by `Breach.Missing(field)` and `Breach.Mismatch(field)`;
    written as the Rust message."""

    var _tag: UInt8
    var _field: String

    def __init__(out self, tag: UInt8, var field: String):
        self._tag = tag
        self._field = field^

    @staticmethod
    def Missing(var field: String) -> Self:
        """A capability the contract needs is not in the report (or, for the
        toolkit, is not set): the host has no runtime, or no working
        toolkit."""
        return Self(0, field^)

    @staticmethod
    def Mismatch(var field: String) -> Self:
        """A capability names another execution mode than the pool's."""
        return Self(1, field^)

    def is_missing(self) -> Bool:
        """Whether this is `Missing`."""
        return self._tag == 0

    def is_mismatch(self) -> Bool:
        """Whether this is `Mismatch`."""
        return self._tag == 1

    def field(self) -> String:
        """The capability key at fault."""
        return self._field.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._tag == other._tag and self._field == other._field

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust message of the breach."""
        if self._tag == 0:
            writer.write("the host contract needs the capability ", self._field)
        else:
            writer.write(
                "the capability ",
                self._field,
                " names another execution mode than the pool's",
            )


struct HostContract(Copyable, Movable, Equatable):
    """What a pool requires of the hosts that join it."""

    var _exec: ExecMode
    var _gpus: Bool

    def __init__(out self, exec: ExecMode, gpus: Bool):
        """The contract of a pool whose hosts run jobs in `exec`; `gpus` is
        whether the pool offers GPUs, which makes the toolkit part of the
        contract."""
        self._exec = exec
        self._gpus = gpus

    def check(self, reported: TextMap) raises Breach:
        """Checks the capabilities a hello reported, in this order, and
        raises the first breach:

        1. `exec`, when reported, differs from the pool's mode:
           `Breach.Mismatch` on `exec`.
        2. `runtime` is not reported: `Breach.Missing` on `runtime`.
        3. `runtime` differs from the pool's mode: `Breach.Mismatch` on
           `runtime`.
        4. The pool has GPUs and `gpu-toolkit` is not `FLAG_SET`:
           `Breach.Missing` on `gpu-toolkit`.
        """
        var mode = self._exec.name()
        if _differs(reported, String(EXEC), mode):
            raise Breach.Mismatch(String(EXEC))
        if not reported.contains(String(RUNTIME)):
            raise Breach.Missing(String(RUNTIME))
        if _differs(reported, String(RUNTIME), mode):
            raise Breach.Mismatch(String(RUNTIME))
        var toolkit = reported.get(String(GPU_TOOLKIT))
        var has_toolkit = Bool(toolkit) and toolkit.value() == String(FLAG_SET)
        if self._gpus and not has_toolkit:
            raise Breach.Missing(String(GPU_TOOLKIT))

    def __eq__(self, other: Self) -> Bool:
        return self._exec == other._exec and self._gpus == other._gpus

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _differs(reported: TextMap, key: String, mode: String) -> Bool:
    """Whether the report holds `key` with a value other than `mode`."""
    var value = reported.get(key)
    return Bool(value) and value.value() != mode
