# =============================================================================
# js_job_service/view_spec.mojo -- a job's spec as the job service shows it
# =============================================================================
#
# The spec half of crates/js-lease-server/src/job_api/read/view.rs: the
# private functions `spec`, `needs`, `native`, `accelerator`, `layer`,
# `mount`, `host_port`, `retry`, `callback`, `network`, `exec`, `isolation`
# and `capability` that turn the `JobSpec` of a record into the `JobSpec`
# message. `js_job_service.view` calls `shown_spec` (Rust's `view::spec`);
# the rest is only here so that file stays short.
#
# The differences from the Rust code:
#
# - `spec` is `shown_spec`, because Mojo cannot hold a function and a
#   parameter of one name in a signature the way Rust can, and `view.job`
#   keeps the name `spec` for the record's field.
# - The Rust function `capability` answers `Option<String>` for a `&str` key;
#   here the key is a `String` and the answer an `Optional[String]`.
# - An accelerator number (`accelerator.count`, `accelerator.memory-gib`) is
#   read the way Rust's `str::parse::<u32>` reads it: ASCII digits with an
#   optional leading `+`, at most `UInt32.MAX`; any other text is no number
#   and shows the field absent (`parse_u32`).
# - The record's environment and labels are ordered maps and the message's
#   `Dict`s are filled in key order; a retry policy's waits are kept in
#   nanoseconds and shown in whole seconds, cut at `UInt32.MAX`.
# - A message with a `oneof` (`Layer`, `Mount`) is built with its positional
#   fields: the case (1 = host path; for a layer 2 = image and 3 = provider,
#   for a mount 2 = provider), then each arm's field.
# - The ISA level key (`validate.rs`'s `ISA_LEVEL_KEY`) is written here, as
#   `ISA_LEVEL_KEY`, so this module needs nothing of the validation modules.
# =============================================================================

from js_caps import FUSE_DEVICE, LOCAL_MOUNTS, UNIX_SOCKETS, XCODE
from js_jobs import Isolation, JobCallback, JobSpec, Needs, NetworkPolicy
from js_proto import job as pb
from js_types import (
    ACCEL_COUNT_KEY,
    ACCEL_FORM_FACTOR_KEY,
    ACCEL_INTERCONNECT_KEY,
    ACCEL_MEMORY_GIB_KEY,
    ACCEL_MODEL_KEY,
    ACCEL_VENDOR_KEY,
    ExecMode,
    OS_VERSION_KEY,
    RetryPolicy,
    accel_keys,
)
from js_wire import HostPort, JobMount, Layer, MountMode, MountSource

comptime ISA_LEVEL_KEY: StaticString = "isa_level"
"""The capability key under which a submit records the ISA level it was given."""


def capability(spec: JobSpec, key: String) -> Optional[String]:
    """The capability `key` of `spec`, when it holds one."""
    return spec.constraints.capabilities.get(key)


def parse_u32(text: String) -> Optional[UInt32]:
    """`text` as the `u32` Rust's `str::parse` reads: ASCII digits, a leading
    `+` allowed, at most `UInt32.MAX`; nothing for any other text (empty,
    signed negative, with a space, too large)."""
    var bytes = text.as_bytes()
    var n = len(bytes)
    var i = 0
    if n > 0 and Int(bytes[0]) == ord("+"):
        i = 1
    if i >= n:
        return None
    var value = UInt64(0)
    while i < n:
        var c = Int(bytes[i])
        if c < ord("0") or c > ord("9"):
            return None
        value = value * 10 + UInt64(c - ord("0"))
        if value > UInt64(UInt32.MAX):
            return None
        i += 1
    return Optional[UInt32](UInt32(value))


def saturate_u32(value: UInt64) -> UInt32:
    """`value`, or `UInt32.MAX` when it does not fit."""
    if value > UInt64(UInt32.MAX):
        return UInt32.MAX
    return UInt32(value)


def network(policy: NetworkPolicy) -> pb.NetworkLevel:
    """The network level of the job service that `policy` is shown as."""
    if policy == NetworkPolicy.Nothing:
        return pb.NetworkLevel(pb.NetworkLevel.NETWORK_LEVEL_NONE)
    if policy == NetworkPolicy.AllowList:
        return pb.NetworkLevel(pb.NetworkLevel.NETWORK_LEVEL_ALLOW_LIST)
    return pb.NetworkLevel(pb.NetworkLevel.NETWORK_LEVEL_OPEN)


def exec_mode(exec: Optional[ExecMode]) -> pb.ExecMode:
    """The exec mode of the job service that `exec` is shown as: unspecified
    for none."""
    if not exec:
        return pb.ExecMode(pb.ExecMode.EXEC_MODE_UNSPECIFIED)
    if exec.value() == ExecMode.Container:
        return pb.ExecMode(pb.ExecMode.EXEC_MODE_CONTAINER)
    return pb.ExecMode(pb.ExecMode.EXEC_MODE_SANDBOX_EXEC)


def isolation(isolation: Isolation) -> pb.Isolation:
    """The isolation of the job service that `isolation` is shown as:
    contained is unspecified, the default, so the read-back of a job that never
    asked for host isolation is unchanged."""
    if isolation == Isolation.Host:
        return pb.Isolation(pb.Isolation.ISOLATION_HOST)
    return pb.Isolation(pb.Isolation.ISOLATION_UNSPECIFIED)


def needs(needs: Needs) -> pb.Needs:
    """What a job needs, as the job service shows it: a whole-host job has
    `whole_host` set and no other need; a disk of 0 and an ask of no open files
    are absent."""
    if needs.is_whole_host():
        return pb.Needs(
            cpu_millis=0,
            memory_bytes=0,
            disk_bytes=None,
            gpus=0,
            gpu_class=String(),
            whole_host=True,
            open_files=None,
        )
    var resources = needs.resources()
    var disk = Optional[UInt64]()
    if resources.disk_bytes() > 0:
        disk = Optional[UInt64](resources.disk_bytes())
    var files = Optional[UInt64]()
    if resources.open_files() > 0:
        files = Optional[UInt64](resources.open_files())
    var gpu_class = String()
    var class_ = resources.gpu_class()
    if class_:
        gpu_class = class_.value().copy()
    var gpus = UInt32.MAX
    if resources.gpus() <= UInt64(UInt32.MAX):
        gpus = UInt32(resources.gpus())
    return pb.Needs(
        cpu_millis=resources.cpu_millis(),
        memory_bytes=resources.memory_bytes(),
        disk_bytes=disk^,
        gpus=gpus,
        gpu_class=gpu_class^,
        whole_host=False,
        open_files=files^,
    )


def native(spec: JobSpec) -> Optional[pb.NativeOptions]:
    """The native options the `unix-sockets` and `local-mounts` capabilities
    of `spec` state; nothing when it holds neither."""
    var sockets = Bool(capability(spec, String(UNIX_SOCKETS)))
    var mounts = Bool(capability(spec, String(LOCAL_MOUNTS)))
    if not (sockets or mounts):
        return None
    return Optional[pb.NativeOptions](
        pb.NativeOptions(unix_sockets=sockets, local_mounts=mounts)
    )


def accelerator(spec: JobSpec) -> Optional[pb.Accelerator]:
    """The accelerator the `accelerator.*` capabilities of `spec` state;
    nothing when they state none."""
    var named = False
    var keys = accel_keys()
    for i in range(len(keys)):
        if capability(spec, keys[i]):
            named = True
    if not named:
        return None
    var count = Optional[UInt32]()
    var count_text = capability(spec, String(ACCEL_COUNT_KEY))
    if count_text:
        count = parse_u32(count_text.value())
    var memory = Optional[UInt32]()
    var memory_text = capability(spec, String(ACCEL_MEMORY_GIB_KEY))
    if memory_text:
        memory = parse_u32(memory_text.value())
    return Optional[pb.Accelerator](
        pb.Accelerator(
            vendor=capability(spec, String(ACCEL_VENDOR_KEY)),
            model=capability(spec, String(ACCEL_MODEL_KEY)),
            count=count^,
            memory_per_device_gib=memory^,
            interconnect=capability(spec, String(ACCEL_INTERCONNECT_KEY)),
            form_factor=capability(spec, String(ACCEL_FORM_FACTOR_KEY)),
        )
    )


def provider_source(provider: String, reference: String) -> pb.ProviderSource:
    """A provider source as the job service shows it: the name and the ref as
    recorded."""
    return pb.ProviderSource(provider=provider.copy(), ref_=reference.copy())


def layer(layer: Layer) -> pb.Layer:
    """A layer as the job service shows it."""
    if layer.kind == Layer.HOST_PATH:
        return pb.Layer(1, Optional[String](layer.path.copy()), None, None)
    if layer.kind == Layer.IMAGE:
        return pb.Layer(2, None, Optional[String](layer.image.copy()), None)
    return pb.Layer(
        3,
        None,
        None,
        Optional[pb.ProviderSource](
            provider_source(layer.provider, layer.reference)
        ),
    )


def mount(mount: JobMount) -> pb.Mount:
    """A mount as the job service shows it: its mode and propagation
    explicit, an absent `sub_path` empty."""
    var mode = pb.MountMode(pb.MountMode.MOUNT_MODE_COPY_ON_WRITE)
    if mount.mode == MountMode.ReadOnly:
        mode = pb.MountMode(pb.MountMode.MOUNT_MODE_READ_ONLY)
    elif mount.mode == MountMode.ReadWrite:
        mode = pb.MountMode(pb.MountMode.MOUNT_MODE_READ_WRITE)
    var sub_path = String()
    if mount.sub_path:
        sub_path = mount.sub_path.value().copy()
    var propagation = pb.MountPropagation(
        pb.MountPropagation.MOUNT_PROPAGATION_PRIVATE
    )
    if mount.source.kind == MountSource.HOST_PATH:
        return pb.Mount(
            mount.target.copy(),
            mode,
            sub_path^,
            mount.no_exec,
            propagation,
            1,
            Optional[String](mount.source.path.copy()),
            None,
        )
    return pb.Mount(
        mount.target.copy(),
        mode,
        sub_path^,
        mount.no_exec,
        propagation,
        2,
        None,
        Optional[pb.ProviderSource](
            provider_source(mount.source.provider, mount.source.reference)
        ),
    )


def host_port(port: HostPort) -> pb.HostPort:
    """A host port as the job service shows it: its job port and its protocol
    explicit."""
    return pb.HostPort(
        host_port=UInt32(port.host_port),
        container_port=Optional[UInt32](UInt32(port.job_port())),
        protocol=pb.PortProtocol(pb.PortProtocol.PORT_PROTOCOL_TCP),
    )


def retry(policy: RetryPolicy) -> pb.RetryPolicy:
    """A job's retry policy as the job service shows it: its waits in whole
    seconds, as a submit gave them."""
    var initial = Optional[UInt32]()
    if policy.initial_backoff_ns:
        initial = Optional[UInt32](
            saturate_u32(policy.initial_backoff_ns.value() // 1_000_000_000)
        )
    var longest = Optional[UInt32]()
    if policy.max_backoff_ns:
        longest = Optional[UInt32](
            saturate_u32(policy.max_backoff_ns.value() // 1_000_000_000)
        )
    return pb.RetryPolicy(
        max_attempts=policy.max_attempts,
        initial_backoff_seconds=initial^,
        max_backoff_seconds=longest^,
    )


def callback(callback: JobCallback) -> pb.Callback:
    """A job's callback as the job service shows it: its URL and deadline as
    given, and an empty key, whichever form the record holds it in."""
    return pb.Callback(
        url=callback.url.copy(),
        signing_key=List[UInt8](),
        deadline_seconds=callback.deadline_seconds.copy(),
    )


def shown_spec(id: String, spec: JobSpec, priority: Int32) -> pb.JobSpec:
    """The job `spec` of the job `id` with `priority`, as the job service shows
    it (Rust's `view::spec`): the command's first item is the program and the
    rest of it goes before the arguments; every file is named with empty
    contents; the capabilities that have a field are shown in it and no other
    is."""
    var program = String()
    var args = List[String]()
    for i in range(len(spec.command)):
        if i == 0:
            program = spec.command[i].copy()
        else:
            args.append(spec.command[i].copy())
    for i in range(len(spec.args)):
        args.append(spec.args[i].copy())
    var image = String()
    if spec.image:
        image = spec.image.value().name() + "@" + spec.image.value().digest()
    var env = Dict[String, String]()
    var env_keys = spec.env.keys()
    for i in range(len(env_keys)):
        env[env_keys[i].copy()] = spec.env.value_at(i)
    var ports = List[pb.PortForward]()
    for i in range(len(spec.ports)):
        ports.append(
            pb.PortForward(
                host_port=UInt32(spec.ports[i].host),
                container_port=UInt32(spec.ports[i].container),
            )
        )
    var files = List[pb.JobFile]()
    var names = spec.files.names()
    for i in range(len(names)):
        files.append(pb.JobFile(name=names[i].copy(), contents=String()))
    var labels = Dict[String, String]()
    var label_keys = spec.labels.keys()
    for i in range(len(label_keys)):
        labels[label_keys[i].copy()] = spec.labels.get(label_keys[i]).value()
    var host_ports = List[pb.HostPort]()
    for i in range(len(spec.host_ports)):
        host_ports.append(host_port(spec.host_ports[i]))
    var layers = List[pb.Layer]()
    for i in range(len(spec.layers)):
        layers.append(layer(spec.layers[i]))
    var mounts = List[pb.Mount]()
    for i in range(len(spec.mounts)):
        mounts.append(mount(spec.mounts[i]))
    var history_key = String()
    if spec.history_key:
        history_key = spec.history_key.value().as_str()
    var retry_shown = Optional[pb.RetryPolicy]()
    if spec.retry:
        retry_shown = Optional[pb.RetryPolicy](retry(spec.retry.value()))
    var callback_shown = Optional[pb.Callback]()
    if spec.callback:
        callback_shown = Optional[pb.Callback](callback(spec.callback.value()))
    var runtime = pb.Runtime(pb.Runtime.RUNTIME_UNSPECIFIED)
    var vm = Optional[pb.VmSpec]()
    if spec.vm:
        runtime = pb.Runtime(pb.Runtime.RUNTIME_VM)
        vm = Optional[pb.VmSpec](
            pb.VmSpec(
                image=spec.vm.value().image.as_str(),
                outputs=spec.vm.value().outputs.copy(),
            )
        )
    var os = String()
    if spec.constraints.os:
        os = spec.constraints.os.value().copy()
    var arch = String()
    if spec.constraints.arch:
        arch = spec.constraints.arch.value().copy()
    var isa = capability(spec, String(ISA_LEVEL_KEY)).or_else(String())
    var os_version = capability(spec, String(OS_VERSION_KEY)).or_else(String())
    var xcode = capability(spec, String(XCODE)).or_else(String())
    return pb.JobSpec(
        job_id=id.copy(),
        image=image^,
        command=program^,
        args=args^,
        env=env^,
        needs=Optional[pb.Needs](needs(spec.needs)),
        constraints=Optional[pb.Constraints](
            pb.Constraints(
                os=os^,
                arch=arch^,
                exec=exec_mode(spec.constraints.exec),
                isa_level=isa^,
                accelerator=accelerator(spec),
                isolation=isolation(spec.constraints.isolation),
                os_version=os_version^,
                xcode=xcode^,
                fuse_device=Bool(capability(spec, String(FUSE_DEVICE))),
            )
        ),
        wall_limit_seconds=Optional[UInt64](spec.wall_limit_secs),
        network=network(spec.network),
        ports=ports^,
        host_ports=host_ports^,
        native=native(spec),
        files=files^,
        priority=priority,
        labels=labels^,
        history_key=history_key^,
        layers=layers^,
        mounts=mounts^,
        retry=retry_shown^,
        callback=callback_shown^,
        runtime=runtime,
        vm=vm^,
    )
