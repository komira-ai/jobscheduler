# =============================================================================
# contract.mojo: the host contract the hello reports (design: pools,
# providers and host networking, section 3.6): `runtime`, `exec` and
# `gpu-toolkit` from what the agent actually found, `gpu-passthrough`, the
# job capabilities and the rest.
#
# The port of crates/js-agent/src/contract.rs and
# crates/js-agent/src/contract/container.rs (the Linux build). Each function
# puts capabilities into the `capabilities` of a hello; none is a flag, so an
# operator cannot set them and a pool that requires them is not satisfied by
# a host's say-so (`js_caps.detected_keys`).
#
# The probes the Rust functions take as types are values here: the result of
# the FUSE probe is the reason each condition failed (None: it passed), the
# providers are their names, in the order the flags gave them. Starting the
# toolkit hook goes through komira's `hostkeeper_hook.CommandRunner`, as
# Rust's goes through `CommandRunner`.
#
# `report_native_jobs` is the macOS build's in Rust (and its tests'); it is
# here for every build because nothing in Mojo is compiled out by platform.
# =============================================================================

from hostkeeper_hook import CommandRunner

from js_caps import (
    EXEC,
    FLAG_SET,
    FUSE_DEVICE,
    FUSE_JOBS,
    FUSE_URING,
    GPU_PASSTHROUGH,
    GPU_TOOLKIT,
    LAYERED_ROOTFS,
    LOCAL_MOUNTS,
    RUNTIME,
    RUN_FILES,
    SCRATCH_DEFAULT_GIB,
    SCRATCH_QUOTA,
    SCRATCH_QUOTA_PROJECT,
    UNIX_SOCKETS,
    mount_provider_key,
)
from js_types import ExecMode
from js_wire import (
    DISPATCH_CAPABILITY,
    EGRESS_TARGET_CAPABILITY,
    HELD_BEAT_CAPABILITY,
    HOST_JOBS_CAPABILITY,
    Hello,
    LOAD_ADMISSION_CAPABILITY,
    LOG_UPLOAD_CAPABILITY,
    NetworkCeiling,
    PER_JOB_CAPABILITY,
    SILENCE_BOUND_CAPABILITY,
    START_FENCE_CAPABILITY,
)

comptime EGRESS_TARGET_SET: StaticString = "yes"
"""The value of the capability `EGRESS_TARGET_CAPABILITY`: present means
set."""
comptime HOOK_PATH: StaticString = "/usr/bin:/bin:/usr/sbin:/sbin"
"""The `PATH` the toolkit hook runs with; it inherits nothing else."""


struct ContractError(Copyable, Movable, Writable):
    """Why a flag of the host contract is refused: a text that names the
    flag."""

    var message: String
    """The reason, in words."""

    def __init__(out self, var message: String):
        """The refusal `message`."""
        self.message = message^

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


def _set(mut hello: Hello, key: String):
    """Reports the capability `key` as set."""
    _ = hello.capabilities.insert(key.copy(), String(FLAG_SET))


def report_per_job(mut hello: Hello):
    """Says that the agent takes the job-keyed start and stop (`per-job`),
    that it fences them (`start-fence`), that it stops its jobs at the job
    bound the welcome's silence limit sets (`silence-bound`), that it beats
    again at once after a held reply (`held-beat`), that it polls the dispatch
    route when its welcome says the server serves it (`dispatch-poll`), and
    that it admits a job start by the job service's placement (`load-admission`):
    every agent does, the container runtime and the native one."""
    _set(hello, String(PER_JOB_CAPABILITY))
    _set(hello, String(START_FENCE_CAPABILITY))
    _set(hello, String(SILENCE_BOUND_CAPABILITY))
    _set(hello, String(HELD_BEAT_CAPABILITY))
    _set(hello, String(DISPATCH_CAPABILITY))
    _set(hello, String(LOAD_ADMISSION_CAPABILITY))


def report_layered(mut hello: Hello, layered: Bool):
    """Puts `layered-rootfs` into `hello` when the runtime gives jobs mounts of
    host paths (`layered`: the crun runtime when the kernel has the calls; the
    native runtime always, and it refuses layers itself)."""
    if layered:
        _set(hello, String(LAYERED_ROOTFS))


def report_mount_providers(mut hello: Hello, names: List[String], mounts: Bool):
    """Puts `mount-provider.<name>` into `hello` for each provider the agent was
    given (`--mount-provider`, `names`, in order), where it reports
    `layered-rootfs` or `vm-mounts` (`mounts`): a provider's tree is a layer or
    a mount of the job, which a host that gives neither cannot give, so a
    server never places a job that names the provider there."""
    if mounts:
        for i in range(len(names)):
            _set(hello, mount_provider_key(names[i]))


def report_native_jobs(mut hello: Hello, unix_sockets: Bool):
    """The job half of a native agent's hello: `per-job`, `start-fence`,
    `held-beat`, `dispatch-poll` and `layered-rootfs`, and what it can give a
    job beyond a network level and mounts of host paths: `local-mounts`, and
    `unix-sockets` when `unix_sockets` says the agent runs the level
    `loopback_unix` (its `--native-network` ceiling is `loopback` or above)."""
    report_per_job(hello)
    report_layered(hello, True)
    _set(hello, String(LOCAL_MOUNTS))
    if unix_sockets:
        _set(hello, String(UNIX_SOCKETS))


def report_run_files(mut hello: Hello, run_files: Bool):
    """Says that the agent writes a start's run files, when it has a files root
    (`run_files`); an older agent would ignore them, and one without a root
    refuses them."""
    if run_files:
        _set(hello, String(RUN_FILES))


struct ToolkitHook(Copyable, Equatable, Movable):
    """The checked `--gpu-toolkit-hook`: the absolute path of the program to
    run."""

    var path: String
    """The program's absolute path."""

    def __init__(out self, var path: String):
        """The hook that runs `path` (not checked: see `from_path`)."""
        self.path = path^

    @staticmethod
    def from_path(path: Optional[String]) raises ContractError -> Optional[ToolkitHook]:
        """The hook `--gpu-toolkit-hook` names (`path`); none without the flag.
        The toolkit is the container engine's: only an agent of the engine
        takes the flag.

        Raises:
            `ContractError` `--gpu-toolkit-hook: <path> is not an absolute
            path`.
        """
        if not path:
            return None
        if not path.value().startswith("/"):
            raise ContractError("--gpu-toolkit-hook: " + path.value() + " is not an absolute path")
        return Optional[ToolkitHook](ToolkitHook(path.value().copy()))

    def __eq__(self, other: Self) -> Bool:
        return self.path == other.path


def report_host_jobs(mut hello: Hello, allowed: Bool):
    """Says that the agent launches host jobs, when it was started with
    `--allow-host-jobs` (`allowed`), which the start check takes only with the
    crun runtime."""
    if allowed:
        _set(hello, String(HOST_JOBS_CAPABILITY))


def _fuse_warning(key: String, why: String) -> String:
    """The warning of a `--allow-fuse-jobs` key that is not reported."""
    return "--allow-fuse-jobs: " + key + " is not reported: " + why


def report_fuse(
    mut hello: Hello, allowed: Bool, jobs: Optional[String], uring: Optional[String]
) -> List[String]:
    """Says that the agent gives contained jobs the FUSE device, when it was
    started with `--allow-fuse-jobs` (`allowed`) and its probe found the host
    fit: `fuse-jobs` (`jobs` is None when that probe passed, else why it
    failed), and `fuse-uring` with it where FUSE over io_uring is usable too
    (`uring`, the same). Returns one warning for each condition that failed
    (`fuse-uring` is not blamed for what `fuse-jobs` already is), naming what
    is missing; an agent that was not given the flag says nothing."""
    var warnings = List[String]()
    if not allowed:
        return warnings^
    if jobs:
        warnings.append(_fuse_warning(String(FUSE_JOBS), jobs.value()))
        return warnings^
    _set(hello, String(FUSE_JOBS))
    if uring:
        warnings.append(_fuse_warning(String(FUSE_URING), uring.value()))
    else:
        _set(hello, String(FUSE_URING))
    return warnings^


def report_fuse_device(mut hello: Hello, allowed: Bool, failed: Optional[String]) -> List[String]:
    """Says that the agent gives contained jobs the FUSE device alone, when it
    was started with `--allow-fuse-device` (`allowed`) and its probe found the
    host fit: `fuse-device` (`failed` is None when the probe passed, else why
    it failed). Returns the warning naming what is missing where the probe
    failed; an agent that was not given the flag says nothing."""
    var warnings = List[String]()
    if not allowed:
        return warnings^
    if failed:
        warnings.append("--allow-fuse-device: " + String(FUSE_DEVICE) + " is not reported: " + failed.value())
    else:
        _set(hello, String(FUSE_DEVICE))
    return warnings^


def report[R: CommandRunner](
    mut hello: Hello,
    hook: Optional[ToolkitHook],
    mut runner: R,
    run_files: Bool,
    scratch_default_gib: Optional[UInt64],
    gpu_passthrough: Bool,
    ceiling: NetworkCeiling,
    log_upload: Bool,
) -> List[String]:
    """Adds the capabilities of the host contract to the hello of an agent that
    runs containers. `scratch_default_gib` is the default of an agent whose
    scratch quota is on; `gpu_passthrough` says the runtime gives jobs the GPUs
    they book; `ceiling` is the most network its jobs may ask for (an agent
    whose ceiling is above `none` also reports `egress-target`: it keeps the
    allow-list of the class `target` apart from the host's); `log_upload` says
    the runtime uploads live logs, reported as `log-upload`. The toolkit `hook`
    runs only when the hello offers GPUs, with `PATH` alone in its environment.
    Returns the warnings the operator should read."""
    var mode = ExecMode.Container.name()
    _ = hello.capabilities.insert(String(RUNTIME), mode.copy())
    _ = hello.capabilities.insert(String(EXEC), mode^)
    ceiling.insert_into(hello.capabilities)
    if not ceiling.level.is_none():
        _ = hello.capabilities.insert(String(EGRESS_TARGET_CAPABILITY), String(EGRESS_TARGET_SET))
    report_per_job(hello)
    report_run_files(hello, run_files)
    if log_upload:
        _set(hello, String(LOG_UPLOAD_CAPABILITY))
    if gpu_passthrough:
        _set(hello, String(GPU_PASSTHROUGH))
    if scratch_default_gib:
        _ = hello.capabilities.insert(String(SCRATCH_QUOTA), String(SCRATCH_QUOTA_PROJECT))
        _ = hello.capabilities.insert(String(SCRATCH_DEFAULT_GIB), String(scratch_default_gib.value()))
    var warnings = List[String]()
    if not hook or hello.shape.gpus == 0:
        return warnings^
    var env = List[String]()
    env.append("PATH=" + String(HOOK_PATH))
    try:
        _ = runner.run_in(hook.value().path, List[String](), env)
        _set(hello, String(GPU_TOOLKIT))
    except e:
        warnings.append(
            "--gpu-toolkit-hook: " + String(e) + "; the host is not reported as having the GPU toolkit"
        )
    return warnings^
