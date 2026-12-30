# =============================================================================
# js_job_service/validate.mojo -- the checks of a submitted job, for
# `SubmitJob`
# =============================================================================
#
# The port of crates/js-lease-server/src/job_api/validate.rs (the VM rules are
# in validate_vm.mojo, the needs and the host constraints in
# validate_host.mojo, the faults in validate_fault.mojo; the layers, mounts and
# host ports are rootfs.mojo and the callback is callback_check.mojo): a job of
# the job service (`js_proto.job.JobSpec`) becomes the job the tables record
# (`js_jobs.JobSpec`), its id and priority, and what admission asks of a host
# (`Requirements`), or the first field that is not valid. Every function here
# is pure: it reads the request and the ceiling, and nothing else, and the
# address rule a callback's literal address is judged by.
#
# The fields are checked in the order the message declares them, and the first
# fault is the answer:
#
# | field | rule | refused as |
# |---|---|---|
# | `spec` | present | `field: spec` |
# | `spec.jobId` | empty (the store mints an id), or 1 to 100 bytes of letters, digits, `.`, `_` and `-` | `field: spec.jobId: <fault>`: `is N bytes, more than 100`, or `has a byte other than a letter, a digit, '.', '_' or '-' at offset N`, the offset of the first such byte, which is judged before the length; never the id |
# | `spec.image` | `NAME[:TAG]@sha256:<64 hex>`: a tag alone is refused; empty only beside `spec.layers` | `field: spec.image` |
# | `spec.command` | with an empty image, an absolute path in normal form | `field: spec.command` |
# | `spec.env` | as a start's environment is (`js_wire.check_env`) | `field: spec.env: invalid-env` |
# | `spec.needs` | `whole_host` with no other need and no host port; a GPU count with a class (from `gpu_class`, else `constraints.accelerator.model`) and a class with a count; `openFiles` absent or from `MIN_OPEN_FILES` to `MAX_OPEN_FILES` | `field: spec.needs`, `spec.needs.gpus`, `spec.needs.gpuClass`, `spec.needs.openFiles` |
# | `spec.constraints` | `os` empty, `linux` or `macos`; `arch` any name, `aarch64` stored as `arm64`; `exec` a known mode, and not `sandbox-exec` for a job with layers or a host port at a job port of its own; `isaLevel` empty or a level; `osVersion` empty or a whole major version of one to four digits without a leading zero; `xcode` empty or a build id; `accelerator` keys valid and not contradicting the booked class; `isolation` a known value (unspecified is contained), and not `host` for a job with layers, mounts or host ports; `fuseDevice` not with `isolation` `host` and not for a job that runs natively | `field: spec.constraints.<name>` |
# | `spec.wallLimitSeconds` | present and above 0, and at most the ceiling | the refusals `wall-time-not-positive` and `wall-time-above-ceiling` |
# | `spec.network` | a known level | `field: spec.network` |
# | `spec.ports` | each port 1 to 65535, no host port twice | `field: spec.ports[i].hostPort`, `spec.ports[i].containerPort` |
# | `spec.hostPorts` | the rules of `rootfs` | `field: spec.hostPorts[i].<name>` |
# | `spec.native` | `unixSockets` or `localMounts` only for a job that runs natively: it has an image and its mode is `sandbox-exec`, or it names no mode and its `os` is `macos`, once the layers and host ports have decided the mode | `field: spec.native` |
# | `spec.files` | as a start's run files are (`js_wire.validate_files`) | `field: spec.files` |
# | `spec.labels` | as a lease's labels are (`Labels.from_caller`) | `field: spec.labels` |
# | `spec.historyKey` | empty, or 1 to 512 bytes of printable ASCII, kept as sent | `field: spec.historyKey: bad-length`, `field: spec.historyKey: not-printable-ascii` |
# | `spec.layers`, `spec.mounts` | the rules of `rootfs` | `field: spec.layers[i].<name>`, `spec.mounts[i].<name>` |
# | `spec.retry` | a `maxBackoffSeconds` given below the effective initial wait (`initialBackoffSeconds`, 10 when absent, cut to 3600) is refused, and nothing else is | `field: spec.retry.maxBackoffSeconds` |
# | `spec.callback` | the rules of `callback_check` | `field: spec.callback.url: <code>`, `spec.callback.signingKey: bad-length` |
# | `spec.runtime`, `spec.vm` | the rules of `validate_vm` | `field: spec.runtime`, `spec.vm`, ... |
#
# The cross-field rules (an empty image, its command, `exec`, `needs.wholeHost`
# and `isolation` beside the layers, mounts and host ports) are checked once
# those fields are, and before `isolation`. A whole-host job may carry layers
# and mounts, and records the same capabilities as any job with them; it may
# name no host port (`field: spec.needs`).
#
# A job with layers, mounts or host ports records `layered-rootfs=true` among
# its capabilities and asks admission for it; one with layers, or a host port at
# a job port of its own, records `exec=container` when it left `exec`
# unspecified. A VM job with mounts records `vm-mounts=true` in place of
# `layered-rootfs=true` for its mounts. A native job that asks for Unix sockets
# or for mounts records `unix-sockets=true` or `local-mounts=true`; one that
# asks for the FUSE device alone records `fuse-device=true`; one that names a
# provider for a layer or a mount records `mount-provider.<name>=true` for each
# distinct name and lists the names in `Requirements.mount_providers`.
#
# A field is named by its JSON name, as the gateway names it. A refusal never
# repeats a value of the request: not the id, not the image, not a file.
#
# Differences from the Rust code:
# - `job` takes the ceiling as nanoseconds (`ceiling_ns`), and the spec as an
#   `Optional` message (a copy of it is made).
# - `Fault` and `Valid` are defined in validate_fault.mojo and imported here,
#   so `from js_job_service.validate import Fault, Valid, job` is the import.
# - `job_start::runs_natively` is ported privately here (`_runs_natively`).
# - The environment and the labels, which the message holds in a `Dict`
#   (unordered), are kept in ordered maps.
# =============================================================================

from js_callback import AddressRule
from js_caps import (
    FLAG_SET,
    FUSE_DEVICE,
    LAYERED_ROOTFS,
    LOCAL_MOUNTS,
    UNIX_SOCKETS,
    VM_MOUNTS,
    mount_provider_key,
)
from js_jobs import (
    Constraints,
    DeclaredPort,
    Isolation,
    JobFiles,
    JobId,
    JobSpec,
    Needs,
)
from js_jobs._ordered import OrderedMap, OrderedSet
from js_proto.job import JobFile as JobFileMsg
from js_proto.job import JobSpec as JobSpecMsg
from js_proto.job import PortForward
from js_proto.job import RetryPolicy as RetryPolicyMsg
from js_types import (
    AcceleratorNeed,
    ExecMode,
    HistoryKey,
    ImageDigestRef,
    Labels,
    Os,
    Requirements,
    RetryPolicy,
    TextMap,
)
from js_types.path import absolute
from js_wire import Layer, RunFile, check_env, validate_files

from js_job_service.callback_check import callback as check_callback
from js_job_service.rootfs import host_ports as check_host_ports
from js_job_service.rootfs import layers as check_layers
from js_job_service.rootfs import mounts as check_mounts
from js_job_service.rootfs import needs_container, providers
from js_job_service.validate_fault import Fault, Valid
from js_job_service.validate_host import (
    default_constraints,
    host,
    isolation,
    job_network,
    network,
    resources,
    wall,
)
from js_job_service.validate_vm import vm

comptime _NANOS_PER_SECOND: UInt64 = 1_000_000_000


def job(
    spec: Optional[JobSpecMsg], ceiling_ns: UInt64, callbacks: AddressRule
) raises Fault -> Valid:
    """The job `spec` checked against `ceiling_ns`, the most a wall limit may
    be (in nanoseconds), and its callback, if it asks for one, with an address
    literal in its URL judged by `callbacks`. Raises the `Fault` of the first
    field, in the message's order, that is not valid."""
    if not spec:
        raise Fault.field("spec")
    var given = spec.value().copy()
    var id = _id(given.job_id)
    var image = Optional[ImageDigestRef]()
    if given.image.byte_length() > 0:
        try:
            image = ImageDigestRef.parse(given.image)
        except:
            raise Fault.field("spec.image")
    _env(given.env)
    var constraints = default_constraints()
    if given.constraints:
        constraints = given.constraints.value().copy()
    var asked = resources(given.needs, constraints)
    var hosted = host(constraints)
    var wall_limit_secs = wall(given.wall_limit_seconds, ceiling_ns)
    var policy = network(given.network)
    var ports = _ports(given.ports)
    var host_ports = check_host_ports(given.host_ports, ports)
    var files = _files(given.files)
    var labels = _labels(given.labels)
    var history_key = _history_key(given.history_key)
    var layers = check_layers(given.layers)
    var mounts = check_mounts(given.mounts)
    var retry = _retry(given.retry)
    var callback = check_callback(given.callback, callbacks)
    var in_vm = vm(given, layers, mounts)
    var accelerator: Optional[AcceleratorNeed]
    try:
        accelerator = AcceleratorNeed.requested(
            hosted.capabilities, asked.shape()
        )
    except:
        raise Fault.field("spec.constraints.accelerator")
    if not in_vm:
        _imageless(image, given.command, layers)
    # A VM job's mounts are made by its guest, not by the agent's container
    # runtime: they ask a host for `vm-mounts`, not for `layered-rootfs`.
    var vm_mounted = Bool(in_vm) and len(mounts) > 0
    var layered = not (
        len(layers) == 0
        and (len(mounts) == 0 or vm_mounted)
        and len(host_ports) == 0
    )
    var kept = hosted.kept.copy()
    var capabilities = hosted.capabilities.copy()
    if needs_container(layers, host_ports):
        if Bool(kept.exec) and kept.exec.value() == ExecMode.SandboxExec:
            raise Fault.field("spec.constraints.exec")
        kept.exec = ExecMode.Container
    var native_sockets = False
    var native_mounts = False
    if given.native:
        native_sockets = given.native.value().unix_sockets
        native_mounts = given.native.value().local_mounts
    if native_sockets or native_mounts:
        var natively = Bool(image) and _runs_natively(
            kept.exec, _os_of(kept.os)
        )
        if not natively:
            raise Fault.field("spec.native")
        if native_sockets:
            _ = capabilities.insert(String(UNIX_SOCKETS), String(FLAG_SET))
        if native_mounts:
            _ = capabilities.insert(String(LOCAL_MOUNTS), String(FLAG_SET))
    if layered:
        # A whole-host job carries its layers and mounts as any job does, and
        # is held to the hosts that report them; a host port it may not name,
        # since the whole-host pass does not weigh a host's port ceiling.
        if asked.is_whole_host() and len(host_ports) > 0:
            raise Fault.field("spec.needs")
        _ = capabilities.insert(String(LAYERED_ROOTFS), String(FLAG_SET))
    if vm_mounted:
        _ = capabilities.insert(String(VM_MOUNTS), String(FLAG_SET))
    var mount_providers = providers(layers, mounts)
    for name in mount_providers:
        _ = capabilities.insert(mount_provider_key(name), String(FLAG_SET))
    var confined = isolation(constraints.isolation)
    if layered and confined == Isolation.Host:
        raise Fault.field("spec.constraints.isolation")
    if constraints.fuse_device:
        if confined == Isolation.Host or _runs_natively(
            kept.exec, _os_of(kept.os)
        ):
            raise Fault.field("spec.constraints.fuseDevice")
        _ = capabilities.insert(String(FUSE_DEVICE), String(FLAG_SET))
    var disk_bytes = Optional[UInt64]()
    if asked.resources.disk_bytes() > 0:
        disk_bytes = asked.resources.disk_bytes()
    var host_port_set = OrderedSet[UInt16]()
    for port in ports:
        _ = host_port_set.insert(port.host)
    var wanted = Requirements(
        resources=asked.shape(),
        disk_bytes=disk_bytes^,
        os=kept.os.copy(),
        arch=kept.arch.copy(),
        isa_level=kept.isa_level.copy(),
        os_version=kept.os_version.copy(),
        exec=kept.exec.copy(),
        accelerator=accelerator^,
        network=job_network(policy),
        host_ports=host_port_set.keys(),
        layered_rootfs=layered,
        vm_mounts=vm_mounted,
        mount_providers=mount_providers.copy(),
    )
    var command = List[String]()
    if given.command.byte_length() > 0:
        command.append(given.command.copy())
    var needs: Needs
    if asked.is_whole_host():
        needs = Needs.whole_host()
    else:
        needs = Needs.shape(asked.shape())
    var recorded = JobSpec(
        image=image^,
        command=command^,
        args=given.args.copy(),
        env=_ordered(given.env),
        needs=needs^,
        constraints=Constraints(
            os=kept.os.copy(),
            arch=kept.arch.copy(),
            exec=kept.exec.copy(),
            capabilities=_ordered_caps(capabilities),
            isolation=confined,
        ),
        wall_limit_secs=wall_limit_secs,
        network=policy,
        ports=ports^,
        files=files^,
        labels=labels^,
        layers=layers^,
        mounts=mounts^,
        host_ports=host_ports^,
        history_key=history_key^,
        retry=retry^,
        callback=callback^,
        vm=in_vm^,
    )
    return Valid(id^, recorded^, given.priority, wanted^)


def _runs_natively(exec: Optional[ExecMode], os: Optional[Os]) -> Bool:
    """Whether a job of the mode `exec` on the operating system `os` runs as a
    bundle, not a container (`job_start::runs_natively`): `sandbox-exec`
    always, `container` never, and a job that names no mode when its system is
    macOS. The mode a job names is honoured over its system."""
    if exec:
        return exec.value() == ExecMode.SandboxExec
    return Bool(os) and os.value() == Os.Macos


def _os_of(name: Optional[String]) -> Optional[Os]:
    """The operating system `name` names, none for none or one `Os` does not
    know."""
    if not name:
        return None
    try:
        return Optional[Os](Os.parse(name.value()))
    except:
        return None


def _imageless(
    image: Optional[ImageDigestRef], command: String, layers: List[Layer]
) raises Fault:
    """The command of a job without an image: an absolute path, since no image
    configuration names a program; and such a job has layers, which are then
    its whole root."""
    if image:
        return
    if len(layers) == 0:
        raise Fault.field("spec.image")
    try:
        absolute(command)
    except:
        raise Fault.field("spec.command")


def _id(text: String) raises Fault -> Optional[JobId]:
    """The client's id: none when empty, else a job id, or why the text is not
    one."""
    if text.byte_length() == 0:
        return None
    try:
        return Optional[JobId](JobId.parse(text))
    except e:
        raise Fault.job_id(e.fault)


def _port(port: UInt32) -> Optional[UInt16]:
    """A port of 1 to 65535."""
    if port == 0 or port > 65535:
        return None
    return UInt16(port)


def _ports(given: List[PortForward]) raises Fault -> List[DeclaredPort]:
    """The declared ports: each port 1 to 65535, and no host port twice."""
    var seen = OrderedSet[UInt16]()
    var out = List[DeclaredPort]()
    for at in range(len(given)):
        var host_port = _port(given[at].host_port)
        if not host_port or not seen.insert(host_port.value()):
            raise Fault.port(at, "hostPort")
        var container = _port(given[at].container_port)
        if not container:
            raise Fault.port(at, "containerPort")
        out.append(DeclaredPort(host_port.value(), container.value()))
    return out^


def _files(given: List[JobFileMsg]) raises Fault -> JobFiles:
    """The files, checked as a start's run files are, by name."""
    var run = List[RunFile]()
    for file in given:
        run.append(RunFile(file.name.copy(), file.contents.copy()))
    try:
        validate_files(run)
    except:
        raise Fault.field("spec.files")
    var contents = OrderedMap[String, List[UInt8]]()
    for file in run:
        _ = contents.insert(
            file.name.copy(), List[UInt8](file.contents.as_bytes())
        )
    return JobFiles.of_contents(contents^)


def _text_map(given: Dict[String, String]) -> TextMap:
    """The entries of `given` in an ordered map."""
    var out = TextMap()
    for entry in given.items():
        _ = out.insert(entry.key.copy(), entry.value.copy())
    return out^


def _ordered(given: Dict[String, String]) -> OrderedMap[String, String]:
    """The entries of `given` in the ordered map a job record keeps."""
    var out = OrderedMap[String, String]()
    for entry in given.items():
        _ = out.insert(entry.key.copy(), entry.value.copy())
    return out^


def _ordered_caps(given: TextMap) -> OrderedMap[String, String]:
    """The entries of `given` in the ordered map a job record keeps."""
    var out = OrderedMap[String, String]()
    var keys = given.keys()
    var values = given.values()
    for i in range(len(keys)):
        _ = out.insert(keys[i].copy(), values[i].copy())
    return out^


def _env(given: Dict[String, String]) raises Fault:
    """The environment, checked as a start's is, so that no job is admitted
    whose start the wire would refuse and which would then never be sent."""
    try:
        check_env("spec.env", _text_map(given))
    except e:
        raise Fault.wire("spec.env", e.code)


def _labels(given: Dict[String, String]) raises Fault -> Labels:
    """The labels, checked as a lease's are."""
    try:
        return Labels.from_caller(_text_map(given))
    except:
        raise Fault.field("spec.labels")


def _history_key(text: String) raises Fault -> Optional[HistoryKey]:
    """The history key: none when empty, else kept as sent when it is a
    `HistoryKey` (1 to 512 bytes of printable ASCII), refused with the word of
    its fault otherwise."""
    if text.byte_length() == 0:
        return None
    try:
        return Optional[HistoryKey](HistoryKey.parse(text))
    except e:
        raise Fault.wire("spec.historyKey", e.code())


def _retry(policy: Optional[RetryPolicyMsg]) raises Fault -> Optional[RetryPolicy]:
    """The retry policy `policy` as the record keeps it, its waits in
    nanoseconds (whole seconds as given): none when absent. A longest wait
    below the effective initial wait (`RetryPolicy.initial_wait`) is refused;
    nothing else is, so `max_attempts` may be anything its type holds, 0 and 1
    meaning one attempt."""
    if not policy:
        return None
    var given = policy.value().copy()
    var initial = Optional[UInt64]()
    if given.initial_backoff_seconds:
        initial = UInt64(given.initial_backoff_seconds.value()) * _NANOS_PER_SECOND
    var longest = Optional[UInt64]()
    if given.max_backoff_seconds:
        longest = UInt64(given.max_backoff_seconds.value()) * _NANOS_PER_SECOND
    var kept = RetryPolicy(given.max_attempts, initial^, longest^)
    if Bool(kept.max_backoff_ns) and kept.max_backoff_ns.value() < kept.initial_wait():
        raise Fault.field("spec.retry.maxBackoffSeconds")
    return Optional[RetryPolicy](kept^)
