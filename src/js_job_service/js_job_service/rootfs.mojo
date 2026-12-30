# =============================================================================
# js_job_service/rootfs.mojo -- the checks of a submitted job's layers, mounts
# and host ports
# =============================================================================
#
# The port of crates/js-lease-server/src/job_api/rootfs.rs
# (`docs/design/job-rootfs.md`, section 2.5): a job's layers, mounts and host
# ports become the forms the job's record keeps, each default in its explicit
# form (a mode, a propagation and a protocol left unspecified are read-only,
# private and TCP; an absent job port is the host port; an empty `subPath` is
# none), so a resubmit that spells a default either way is the same job. The
# shape only is checked here: which host paths and ports a host allows is its
# agent's to say, at the start.
#
# | field | rule | refused as |
# |---|---|---|
# | `spec.layers` | at most 16 | `field: spec.layers` |
# | `spec.layers[i]` | exactly one source this server knows | `field: spec.layers[i]: no source this server knows` |
# | `spec.layers[i].hostPath` | absolute, normal form, at most 4096 bytes, no control character | `field: spec.layers[i].hostPath` |
# | `spec.layers[i].image` | `NAME[:TAG]@sha256:<64 hex>` | `field: spec.layers[i].image` |
# | `spec.layers[i].provider.provider` | 1 to 32 bytes of `[a-z0-9-]`, the first a letter | `field: spec.layers[i].provider.provider` |
# | `spec.layers[i].provider.ref` | 1 to 1024 bytes, no control or format character | `field: spec.layers[i].provider.ref` |
# | `spec.mounts` | at most 64 | `field: spec.mounts` |
# | `spec.mounts[i]` | exactly one source this server knows | `field: spec.mounts[i]: no source this server knows` |
# | `spec.mounts[i].hostPath`, `.provider.*` | as a layer's | `field: spec.mounts[i].<name>` |
# | `spec.mounts[i].target` | absolute, normal form, not `/`, ASCII, no `:`, `,` or `\`, at most 4096 bytes, outside the runtime's places; no two equal in lower case | `field: spec.mounts[i].target` |
# | `spec.mounts[i].mode` | a known value | `field: spec.mounts[i].mode` |
# | `spec.mounts[i].subPath` | empty, or relative in normal form | `field: spec.mounts[i].subPath` |
# | `spec.mounts[i].propagation` | a known value | `field: spec.mounts[i].propagation` |
# | `spec.hostPorts` | at most 16 | `field: spec.hostPorts` |
# | `spec.hostPorts[i].hostPort` | 1 to 65535 | `field: spec.hostPorts[i].hostPort` |
# | `spec.hostPorts[i].containerPort` | absent or 1 to 65535; no job port twice for one protocol, and none the `containerPort` of one of `spec.ports` | `field: spec.hostPorts[i].containerPort` |
# | `spec.hostPorts[i].protocol` | a known value | `field: spec.hostPorts[i].protocol` |
#
# A provider source is a message in the entry's `provider` member, so a
# refusal names the field as the gateway's JSON spells it, through that member
# (`field: spec.layers[0].provider.provider`, `.provider.ref`). A refusal never
# repeats the name or the ref.
#
# Differences from the Rust code:
# - The oneof of a `Layer` or a `Mount` message is its `_oneof0_case` (0: none,
#   1: `host_path`; a layer's 2 is `image`, 3 `provider`; a mount's 2 is
#   `provider`). A case this release does not know is a source none of its
#   own: `Fault.no_source`, as Rust's `None` is.
# - The protobuf enums are structs holding the number: an unknown number is a
#   value none of the known constants equals.
# - The `Fault` of a function is raised (`raises Fault`) where Rust returns
#   `Err(Fault)`.
# =============================================================================

from js_jobs import DeclaredPort
from js_jobs._ordered import OrderedSet
from js_proto.job import HostPort as HostPortMsg
from js_proto.job import Layer as LayerMsg
from js_proto.job import Mount as MountMsg
from js_proto.job import MountMode as MountModeMsg
from js_proto.job import MountPropagation as MountPropagationMsg
from js_proto.job import PortProtocol as PortProtocolMsg
from js_proto.job import ProviderSource
from js_types import ImageDigestRef
from js_types.path import absolute as path_absolute
from js_types.path import relative as path_relative
from js_types.path import target as path_target
from js_types.text import hidden
from js_wire import (
    HostPort,
    JobMount,
    Layer,
    MountMode,
    MountSource,
    PortProtocol,
    Propagation,
    is_provider_name,
)
from js_wire.limits import (
    MAX_LAYERS,
    MAX_MOUNTS,
    MAX_PORTS,
    MAX_PROVIDER_REF_LEN,
)

from js_job_service.validate_fault import Fault

comptime _LAYER_HOST_PATH = 1
comptime _LAYER_IMAGE = 2
comptime _LAYER_PROVIDER = 3
comptime _MOUNT_HOST_PATH = 1
comptime _MOUNT_PROVIDER = 2


def layers(given: List[LayerMsg]) raises Fault -> List[Layer]:
    """The layers of `given`: at most `MAX_LAYERS`, each with a source
    this server knows, in order. Raises the `Fault` of the first that is not."""
    _count("spec.layers", len(given), MAX_LAYERS)
    var out = List[Layer]()
    for at in range(len(given)):
        var layer = given[at].copy()
        var kind = layer._oneof0_case
        if kind == _LAYER_HOST_PATH and layer.host_path:
            var text = layer.host_path.value().copy()
            if not _absolute(text):
                raise Fault.entry("layers", at, "hostPath")
            out.append(Layer.from_host_path(text))
        elif kind == _LAYER_IMAGE and layer.image:
            var text = layer.image.value().copy()
            if not _image(text):
                raise Fault.entry("layers", at, "image")
            out.append(Layer.from_image(text))
        elif kind == _LAYER_PROVIDER and layer.provider:
            var named = _provided(layer.provider.value())
            if not named:
                raise Fault.entry("layers", at, named.error())
            out.append(Layer.from_provider(named.provider, named.reference))
        else:
            raise Fault.no_source("layers", at)
    return out^


def mounts(given: List[MountMsg]) raises Fault -> List[JobMount]:
    """The mounts of `given`: at most `MAX_MOUNTS`, each with a source
    this server knows, a target, a known mode and propagation and a `subPath`
    in its form, and no two targets equal in lower case. Raises the `Fault` of
    the first field that is not valid, the fields of an entry in the order
    source, target, mode, subPath, propagation."""
    _count("spec.mounts", len(given), MAX_MOUNTS)
    var targets = OrderedSet[String]()
    var out = List[JobMount]()
    for at in range(len(given)):
        var mount = given[at].copy()
        var source: MountSource
        var kind = mount._oneof0_case
        if kind == _MOUNT_HOST_PATH and mount.host_path:
            var text = mount.host_path.value().copy()
            if not _absolute(text):
                raise Fault.entry("mounts", at, "hostPath")
            source = MountSource.from_host_path(text)
        elif kind == _MOUNT_PROVIDER and mount.provider:
            var named = _provided(mount.provider.value())
            if not named:
                raise Fault.entry("mounts", at, named.error())
            source = MountSource.from_provider(named.provider, named.reference)
        else:
            raise Fault.no_source("mounts", at)
        var unique = targets.insert(_lower_ascii(mount.target))
        if not (_target(mount.target) and unique):
            raise Fault.entry("mounts", at, "target")
        var mode: MountMode
        if (
            mount.mode.value == MountModeMsg.MOUNT_MODE_UNSPECIFIED
            or mount.mode.value == MountModeMsg.MOUNT_MODE_READ_ONLY
        ):
            mode = MountMode.ReadOnly
        elif mount.mode.value == MountModeMsg.MOUNT_MODE_READ_WRITE:
            mode = MountMode.ReadWrite
        elif mount.mode.value == MountModeMsg.MOUNT_MODE_COPY_ON_WRITE:
            mode = MountMode.CopyOnWrite
        else:
            raise Fault.entry("mounts", at, "mode")
        if not _relative(mount.sub_path):
            raise Fault.entry("mounts", at, "subPath")
        var propagation: Propagation
        if (
            mount.propagation.value
            == MountPropagationMsg.MOUNT_PROPAGATION_UNSPECIFIED
            or mount.propagation.value
            == MountPropagationMsg.MOUNT_PROPAGATION_PRIVATE
        ):
            propagation = Propagation.Private
        else:
            raise Fault.entry("mounts", at, "propagation")
        var sub_path = Optional[String]()
        if mount.sub_path.byte_length() > 0:
            sub_path = mount.sub_path.copy()
        out.append(
            JobMount(
                source=source^,
                target=mount.target.copy(),
                mode=mode,
                sub_path=sub_path^,
                no_exec=mount.no_exec,
                propagation=propagation,
            )
        )
    return out^


def providers(layers: List[Layer], mounts: List[JobMount]) -> List[String]:
    """The names of the providers of `layers` and of `mounts`, sorted, each
    once: the capabilities `mount-provider.<name>` the job requires."""
    var names = OrderedSet[String]()
    for layer in layers:
        if layer.kind == Layer.PROVIDER:
            _ = names.insert(layer.provider.copy())
    for mount in mounts:
        if mount.source.kind == MountSource.PROVIDER:
            _ = names.insert(mount.source.provider.copy())
    return names.keys()


def host_ports(
    given: List[HostPortMsg], forwards: List[DeclaredPort]
) raises Fault -> List[HostPort]:
    """The host ports of `given`, beside the job's declared `forwards`: at
    most `MAX_PORTS`, each port 1 to 65535 and a known protocol, the
    job port given (the host port when absent), no job port twice for one
    protocol and none a declared forward's container port. Raises the `Fault`
    of the first field that is not valid, the fields of an entry in the order
    hostPort, containerPort, protocol."""
    _count("spec.hostPorts", len(given), MAX_PORTS)
    # (protocol, job port) pairs seen: TCP is the one protocol, so the job
    # port alone is the key.
    var seen = OrderedSet[UInt16]()
    var out = List[HostPort]()
    for at in range(len(given)):
        var port = given[at].copy()
        var host_port = _number(port.host_port)
        if not host_port:
            raise Fault.entry("hostPorts", at, "hostPort")
        var job_port: Optional[UInt16]
        if port.container_port:
            job_port = _number(port.container_port.value())
        else:
            job_port = host_port
        if not job_port:
            raise Fault.entry("hostPorts", at, "containerPort")
        if (
            port.protocol.value != PortProtocolMsg.PORT_PROTOCOL_UNSPECIFIED
            and port.protocol.value != PortProtocolMsg.PORT_PROTOCOL_TCP
        ):
            raise Fault.entry("hostPorts", at, "protocol")
        var job = job_port.value()
        var declared = False
        for forward in forwards:
            if forward.container == job:
                declared = True
        if declared or not seen.insert(job):
            raise Fault.entry("hostPorts", at, "containerPort")
        out.append(
            HostPort(
                host_port=host_port.value(),
                container_port=Optional[UInt16](job),
                protocol=PortProtocol.Tcp,
            )
        )
    return out^


def needs_container(layers: List[Layer], host_ports: List[HostPort]) -> Bool:
    """Whether a job of `layers` and `host_ports` must run in a container: it
    has layers, which only a container's root can stack, or a host port at a
    job port of its own, which needs a network of its own."""
    var remapped = False
    for port in host_ports:
        if port.job_port() != port.host_port:
            remapped = True
    return len(layers) > 0 or remapped


struct _Provided(Movable):
    """The result of `_provided`: the name and the ref of a provider source,
    or the path, below the entry, of the field that is not valid."""

    var provider: String
    var reference: String
    var bad: String

    def __init__(
        out self, var provider: String, var reference: String, var bad: String
    ):
        self.provider = provider^
        self.reference = reference^
        self.bad = bad^

    def __bool__(self) -> Bool:
        return self.bad.byte_length() == 0

    def error(self) -> String:
        return self.bad.copy()


def _provided(source: ProviderSource) -> _Provided:
    """The name and the ref of the provider source `source`, or the JSON path,
    below the entry, of the field that is not valid: `provider.provider` when
    the name is not `is_provider_name`, else `provider.ref` when the ref is
    empty, longer than `MAX_PROVIDER_REF_LEN` bytes or holds a
    character the wire refuses (`hidden`). Neither is repeated in the
    refusal."""
    var reference = source.ref_.copy()
    var usable = (
        reference.byte_length() > 0
        and reference.byte_length() <= MAX_PROVIDER_REF_LEN
    )
    if usable:
        for c in reference.codepoints():
            if hidden(c):
                usable = False
    var bad = String()
    if not is_provider_name(source.provider):
        bad = String("provider.provider")
    elif not usable:
        bad = String("provider.ref")
    return _Provided(source.provider.copy(), reference^, bad^)


def _number(port: UInt32) -> Optional[UInt16]:
    """A port of 1 to 65535."""
    if port == 0 or port > 65535:
        return None
    return UInt16(port)


def _count(field: StringSlice, size: Int, most: Int) raises Fault:
    """Passes when `size` is at most `most`, else raises a fault naming
    `field`."""
    if size > most:
        raise Fault.field(field)


def _absolute(text: String) -> Bool:
    """Whether `text` is an absolute path in normal form."""
    try:
        path_absolute(text)
    except:
        return False
    return True


def _target(text: String) -> Bool:
    """Whether `text` is a mount target."""
    try:
        path_target(text)
    except:
        return False
    return True


def _relative(text: String) -> Bool:
    """Whether `text` is empty or a relative path in normal form."""
    try:
        path_relative(text, True)
    except:
        return False
    return True


def _image(text: String) -> Bool:
    """Whether `text` is an image reference pinned by digest."""
    try:
        _ = ImageDigestRef.parse(text)
    except:
        return False
    return True


def _lower_ascii(text: String) -> String:
    """`text` with its ASCII upper-case letters in lower case."""
    var out = List[UInt8]()
    for b in text.as_bytes():
        if b >= 0x41 and b <= 0x5A:
            out.append(b + 0x20)
        else:
            out.append(b)
    return String(unsafe_from_utf8=Span(out))
