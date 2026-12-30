# =============================================================================
# js_job_service/validate_rig.mojo -- test support for the checks of a
# submitted job
# =============================================================================
#
# The port of the helpers of crates/js-lease-server/src/job_api/writes_rig.rs
# that the validation tests use (`CEILING`, `image`, `wire`) and of the
# builders of validate_tests.rs, validate_vm_tests.rs and rootfs_tests.rs
# (`host_layers`, `one_mount`, `one_host_port`, `provider_layer`,
# `provider_mount`, `mount_in`, ...), over the generated messages of
# `js_proto.job`. Rust builds a message with struct update syntax; here a
# builder answers the message with every field unset and the test sets what it
# changes.
# =============================================================================

from js_callback import AddressRule
from js_proto.job import Constraints as ConstraintsMsg
from js_proto.job import HostPort as HostPortMsg
from js_proto.job import JobFile as JobFileMsg
from js_proto.job import JobSpec as JobSpecMsg
from js_proto.job import Layer as LayerMsg
from js_proto.job import Mount as MountMsg
from js_proto.job import MountMode as MountModeMsg
from js_proto.job import MountPropagation as MountPropagationMsg
from js_proto.job import Needs as NeedsMsg
from js_proto.job import PortForward
from js_proto.job import PortProtocol as PortProtocolMsg
from js_proto.job import ProviderSource
from js_proto.job import Runtime as RuntimeMsg
from js_proto.job import NetworkLevel as NetworkLevelMsg

from js_job_service.validate import Valid, job
from js_job_service.validate_fault import Fault
from js_job_service.validate_host import default_constraints, default_needs

comptime CEILING_NS: UInt64 = 3600 * 1_000_000_000
"""The ceiling the tests' service holds a wall limit to: one hour."""


def repeat(text: String, count: Int) -> String:
    """`text` written `count` times."""
    var out = String()
    for _ in range(count):
        out += text
    return out^


def image() -> String:
    """The image every submitted job runs, pinned by digest."""
    return String("team/app@sha256:", repeat("a", 64))


def wire(id: String) -> JobSpecMsg:
    """A job `id` (empty: none) as a client submits it: `run --fast` from
    `image()`, with 1.5 cores and 1 GiB, for at most ten minutes, and nothing
    else."""
    var needs = default_needs()
    needs.cpu_millis = 1500
    needs.memory_bytes = UInt64(1) << 30
    return JobSpecMsg(
        job_id=id.copy(),
        image=image(),
        command=String("run"),
        args=["--fast"],
        env=Dict[String, String](),
        needs=Optional[NeedsMsg](needs^),
        constraints=None,
        wall_limit_seconds=Optional[UInt64](600),
        network=NetworkLevelMsg(NetworkLevelMsg.NETWORK_LEVEL_UNSPECIFIED),
        ports=List[PortForward](),
        host_ports=List[HostPortMsg](),
        native=None,
        files=List[JobFileMsg](),
        priority=Int32(0),
        labels=Dict[String, String](),
        history_key=String(),
        layers=List[LayerMsg](),
        mounts=List[MountMsg](),
        retry=None,
        callback=None,
        runtime=RuntimeMsg(RuntimeMsg.RUNTIME_UNSPECIFIED),
        vm=None,
    )


def checked(spec: JobSpecMsg) raises Fault -> Valid:
    """`spec` checked against the ceiling, a callback's address by the rule
    that knows no cluster address."""
    return job(Optional[JobSpecMsg](spec.copy()), CEILING_NS, AddressRule.default())


def fault(spec: JobSpecMsg) raises -> Fault:
    """The fault of `spec`; raises when `spec` is valid."""
    try:
        _ = checked(spec)
    except e:
        return e^
    raise Error("the job is valid, and the test expected it refused")


def valid(spec: JobSpecMsg) raises -> Valid:
    """The job `spec` becomes; raises when `spec` is refused."""
    try:
        return checked(spec)
    except e:
        raise Error(String("the job is refused: ", e))


def fault_or_ok(spec: JobSpecMsg) -> Optional[Fault]:
    """The fault of `spec`; none when it is valid."""
    try:
        _ = checked(spec)
    except e:
        return Optional[Fault](e^)
    return None


def constraints_spec(constraints: ConstraintsMsg) -> JobSpecMsg:
    """`wire("job-1")` with `constraints`."""
    var spec = wire("job-1")
    spec.constraints = Optional[ConstraintsMsg](constraints.copy())
    return spec^


def forward(host: UInt32, container: UInt32) -> PortForward:
    """A port forward from `host` to `container`."""
    return PortForward(host, container)


def host_layer(path: String) -> LayerMsg:
    """A layer from the host path `path`."""
    return LayerMsg(1, Optional[String](path.copy()), None, None)


def image_layer(image: String) -> LayerMsg:
    """A layer from the image `image`."""
    return LayerMsg(2, None, Optional[String](image.copy()), None)


def provider_layer(name: String, reference: String) -> LayerMsg:
    """A layer from the provider `name`, asked for `reference`."""
    return LayerMsg(
        3,
        None,
        None,
        Optional[ProviderSource](ProviderSource(name.copy(), reference.copy())),
    )


def no_source_layer() -> LayerMsg:
    """A layer with no source."""
    return LayerMsg(0, None, None, None)


def host_layers(count: Int) -> List[LayerMsg]:
    """A job's layers: each a host directory `/layer/<n>`."""
    var out = List[LayerMsg]()
    for at in range(count):
        out.append(host_layer(String("/layer/", at)))
    return out^


def mount_msg(
    target: String, mode: Int, source_case: Int, host_path: String, provider: Optional[ProviderSource]
) -> MountMsg:
    """A mount at `target` in `mode` (the number of a `MountMode`), whose
    source is the oneof case `source_case` (1: the host path `host_path`, 2:
    `provider`, 0: none), every other field unset."""
    var path = Optional[String]()
    if source_case == 1:
        path = host_path.copy()
    return MountMsg(
        target=target.copy(),
        mode=MountModeMsg(mode),
        sub_path=String(),
        no_exec=False,
        propagation=MountPropagationMsg(
            MountPropagationMsg.MOUNT_PROPAGATION_UNSPECIFIED
        ),
        _oneof0_case=source_case,
        host_path=path^,
        provider=provider.copy(),
    )


def mount_at(target: String) -> MountMsg:
    """A mount of the host path `/src` at `target`, every other field unset."""
    return mount_msg(target, 0, 1, String("/src"), None)


def mount_in(mode: Int, target: String) -> MountMsg:
    """A mount of the host path `/src<target>` at `target` in `mode`."""
    return mount_msg(target, mode, 1, String("/src", target), None)


def provider_mount(name: String, reference: String, target: String) -> MountMsg:
    """A mount at `target` from the provider `name`, asked for `reference`."""
    return mount_msg(
        target,
        0,
        2,
        String(),
        Optional[ProviderSource](ProviderSource(name.copy(), reference.copy())),
    )


def one_mount() -> List[MountMsg]:
    """One mount of `/src` at `/data`."""
    return [mount_at("/data")]


def read_only(count: Int) -> List[MountMsg]:
    """`count` `READ_ONLY` mounts at `/work/in/<i>`."""
    var out = List[MountMsg]()
    for at in range(count):
        out.append(
            mount_in(MountModeMsg.MOUNT_MODE_READ_ONLY, String("/work/in/", at))
        )
    return out^


def port_msg(host: UInt32, job: Optional[UInt32]) -> HostPortMsg:
    """A host port, with the job port when given."""
    return HostPortMsg(
        host, job.copy(), PortProtocolMsg(PortProtocolMsg.PORT_PROTOCOL_UNSPECIFIED)
    )


def one_host_port(host: UInt32, job: Optional[UInt32]) -> List[HostPortMsg]:
    """One host port from `host`, to `job` when given."""
    return [port_msg(host, job)]


def caps_text(checked_job: Valid) -> String:
    """The capabilities a valid job records, as `key=value` joined by `;`, in
    key order."""
    var caps = checked_job.spec.constraints.capabilities.copy()
    var out = String()
    var keys = caps.keys()
    for i in range(len(keys)):
        if i > 0:
            out += ";"
        out += String(keys[i], "=", caps.get(keys[i]).value())
    return out^
