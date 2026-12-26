# =============================================================================
# rootfs_fields.mojo: a job's file system beyond its image, in a job row.
#
# The port of crates/js-jobs/src/codec/rootfs_fields.rs (docs/design/job-rootfs.md):
# the job row's layers (tag 54), mounts (55) and host ports (56), the agent's
# code of a refused start (57), the code of an input that failed while the job
# ran (58, a result field), and the job row's format when the job has no image.
#
# Each of tags 54 to 56 is a list, and is written only when it holds an item, so
# the row of a job that names none is the bytes a build before these fields
# wrote. Tags 57 and 58 are text, written only when there is a code; 58 is read
# only beside a result (`result_fields`).
#
# - A layer is its kind (one byte: 0 a host path, 1 an image, 2 a provider) and
#   its text. The text of a provider is its name, a NUL byte and its ref (a name
#   has no NUL, so the first one splits them). It is text and not a list of two
#   items so that a build from before kind 2 reads it as a kind it does not
#   know: that build checks a kind's text for UTF-8 before it looks at the kind.
# - A mount is a list of its parts: its source (a kind byte, 0 a host path or 2 a
#   provider, and its text, as a layer's), its target, its mode (one byte: 0
#   read-only, 1 read-write, 2 copy-on-write), its `sub_path` (empty when
#   absent, else 1 and the text), `no_exec` (0 or 1) and its propagation (one
#   byte: 0 private).
# - A host port is five bytes: the host port and the job port (`u16` each, the
#   job port 0 when absent) and the protocol (one byte: 0 TCP).
#
# Additive (B8): a kind or enum value this build does not know is
# `DecodeError.newer()`, as is a mount with more parts or a host port with more
# bytes than this build reads.
#
# A job without an image: the row of a job without an image is written with the
# format byte `FORMAT_NO_IMAGE`, which a build from before these fields reads as
# a later build's row and leaves out. This build reads both format bytes for
# every row; only a job row without an image is written with the second.
#
# Differences from the Rust code:
# - The tags of Rust's `job_rootfs_tag` are public constants prefixed
#   `JOB_ROOTFS_` (`JOB_ROOTFS_LAYERS`, ..., `JOB_ROOTFS_RESULT_INPUT_FAILURE`).
# - A js_wire `MountSource` of the provider kind is 1 in `MountSource.kind`; the
#   byte of a row is 2 (`PROVIDER`, as in a layer). The two are mapped here.
# - Rust's `fn`-pointer reader of `each` is three explicit loops; the three
#   readers (`_layer_of`, `_mount_of`, `_host_port_of`) keep Rust's names.
# - `take_spec` answers a `RootfsParts` struct where Rust answers a tuple.
# =============================================================================

from js_types import ImageDigestRef
from js_wire import (
    HostPort,
    JobMount,
    Layer,
    MountMode,
    MountSource,
    PortProtocol,
    Propagation,
)

from .core import (
    FORMAT,
    Fields,
    Writer,
    be_u16,
    byte_of,
    items_of,
    list_value,
    text_bytes,
    text_of,
)
from .error import DecodeError
from .tags import JOB_IMAGE

# The format byte of the row of a job without an image: format 1 otherwise,
# under a byte a build before it reads as a later build's.
comptime FORMAT_NO_IMAGE: UInt8 = 2

# The layers (a list of layers).
comptime JOB_ROOTFS_LAYERS: UInt16 = 54
# The mounts (a list of mounts).
comptime JOB_ROOTFS_MOUNTS: UInt16 = 55
# The host ports (a list of five-byte host ports).
comptime JOB_ROOTFS_HOST_PORTS: UInt16 = 56
# The agent's code of a start it refused (text).
comptime JOB_ROOTFS_START_FAILURE_DETAIL: UInt16 = 57
# With a result whose reason is an input failure, the agent's code of the input (text).
comptime JOB_ROOTFS_RESULT_INPUT_FAILURE: UInt16 = 58

# The kind byte of a host path, as a layer's or a mount's source.
comptime _HOST_PATH: UInt8 = 0
# The kind byte of an image layer.
comptime _IMAGE: UInt8 = 1
# The kind byte of a provider, as a layer's or a mount's source.
comptime _PROVIDER: UInt8 = 2
# The byte between a provider's name and its ref.
comptime _PROVIDER_SEPARATOR: UInt8 = 0
# The parts of a mount this build reads.
comptime _MOUNT_PARTS: Int = 6
# The bytes of a host port this build reads.
comptime _HOST_PORT_LEN: Int = 5


struct RootfsParts(Copyable, Movable):
    """A job's layers, mounts and host ports, as `take_spec` reads them."""

    # The layers, empty when the row has none.
    var layers: List[Layer]
    # The mounts, empty when the row has none.
    var mounts: List[JobMount]
    # The host ports, empty when the row has none.
    var host_ports: List[HostPort]

    def __init__(
        out self,
        var layers: List[Layer],
        var mounts: List[JobMount],
        var host_ports: List[HostPort],
    ):
        self.layers = layers^
        self.mounts = mounts^
        self.host_ports = host_ports^


def format_of(image: Optional[ImageDigestRef]) -> UInt8:
    """The format byte of the row of a job whose image is `image`."""
    if image:
        return FORMAT
    return FORMAT_NO_IMAGE


def put_image(mut row: Writer, image: Optional[ImageDigestRef]):
    """Puts the image, when the job has one, in `row`."""
    if image:
        row.put_text(JOB_IMAGE, image.value().name() + "@" + image.value().digest())


def take_image(mut fields: Fields) raises DecodeError -> Optional[ImageDigestRef]:
    """The image of a row: a row of format 1 holds one (`Missing` when it does
    not), a row of `FORMAT_NO_IMAGE` may not. A text that is no image reference
    is `BadValue`."""
    var raw = fields.take_raw(JOB_IMAGE)
    if not raw:
        if fields.format == FORMAT:
            raise DecodeError.missing(JOB_IMAGE)
        return None
    var text = text_of(JOB_IMAGE, raw.value())
    try:
        return Optional[ImageDigestRef](ImageDigestRef.parse(text))
    except:
        raise DecodeError.bad_value(JOB_IMAGE)


def put_spec(
    mut row: Writer,
    layers: List[Layer],
    mounts: List[JobMount],
    host_ports: List[HostPort],
):
    """Puts the layers, mounts and host ports in `row`, each only when it holds
    an item."""
    var layer_items = List[List[UInt8]]()
    for i in range(len(layers)):
        layer_items.append(_layer(layers[i]))
    var mount_items = List[List[UInt8]]()
    for i in range(len(mounts)):
        mount_items.append(_mount(mounts[i]))
    var port_items = List[List[UInt8]]()
    for i in range(len(host_ports)):
        port_items.append(_host_port(host_ports[i]))
    if len(layer_items) > 0:
        row.put_list(JOB_ROOTFS_LAYERS, layer_items)
    if len(mount_items) > 0:
        row.put_list(JOB_ROOTFS_MOUNTS, mount_items)
    if len(port_items) > 0:
        row.put_list(JOB_ROOTFS_HOST_PORTS, port_items)


def take_spec(mut fields: Fields) raises DecodeError -> RootfsParts:
    """The layers, mounts and host ports of a row, each empty when the row lacks
    it, read in that order."""
    var layers = List[Layer]()
    var layers_raw = fields.take_raw(JOB_ROOTFS_LAYERS)
    if layers_raw:
        var items = items_of(JOB_ROOTFS_LAYERS, layers_raw.value())
        for i in range(len(items)):
            layers.append(_layer_of(JOB_ROOTFS_LAYERS, items[i]))
    var mounts = List[JobMount]()
    var mounts_raw = fields.take_raw(JOB_ROOTFS_MOUNTS)
    if mounts_raw:
        var items = items_of(JOB_ROOTFS_MOUNTS, mounts_raw.value())
        for i in range(len(items)):
            mounts.append(_mount_of(JOB_ROOTFS_MOUNTS, items[i]))
    var ports = List[HostPort]()
    var ports_raw = fields.take_raw(JOB_ROOTFS_HOST_PORTS)
    if ports_raw:
        var items = items_of(JOB_ROOTFS_HOST_PORTS, ports_raw.value())
        for i in range(len(items)):
            ports.append(_host_port_of(JOB_ROOTFS_HOST_PORTS, items[i]))
    return RootfsParts(layers^, mounts^, ports^)


def put_detail(mut row: Writer, detail: Optional[String]):
    """Puts the agent's code of a refused start, when there is one, in `row`."""
    row.put_opt_text(JOB_ROOTFS_START_FAILURE_DETAIL, detail)


def take_detail(mut fields: Fields) raises DecodeError -> Optional[String]:
    """The agent's code of a refused start, when the row holds one."""
    return fields.opt_text(JOB_ROOTFS_START_FAILURE_DETAIL)


# ---- kinds and texts ---------------------------------------------------------


def _kinded(kind: UInt8, value: String) -> List[UInt8]:
    """A kind byte and its text."""
    var out = List[UInt8]()
    out.append(kind)
    out.extend(Span(value.as_bytes()))
    return out^


@fieldwise_init
struct _Kinded(Copyable, Movable):
    """The kind byte of an item and its text."""

    var kind: UInt8
    var text: String


def _kind_of(tag: UInt16, item: List[UInt8]) raises DecodeError -> _Kinded:
    """The kind byte and the text of `item`: `BadValue` for an empty item,
    `NotUtf8` for a text that is not UTF-8 (judged before the kind)."""
    if len(item) == 0:
        raise DecodeError.bad_value(tag)
    return _Kinded(item[0], text_of(tag, List[UInt8](item[1:])))


def _provided(provider: String, reference: String) -> List[UInt8]:
    """The kind byte of a provider and its name and ref as one text."""
    var out = List[UInt8]()
    out.append(_PROVIDER)
    out.extend(Span(provider.as_bytes()))
    out.append(_PROVIDER_SEPARATOR)
    out.extend(Span(reference.as_bytes()))
    return out^


@fieldwise_init
struct _Provided(Copyable, Movable):
    """A provider's name and ref."""

    var provider: String
    var reference: String


def _provider_of(tag: UInt16, text: String) raises DecodeError -> _Provided:
    """The name and the ref of the text of a provider kind: the first NUL splits
    them, and `BadValue` when there is none."""
    var bytes = text_bytes(text)
    for i in range(len(bytes)):
        if bytes[i] == _PROVIDER_SEPARATOR:
            return _Provided(text_of(tag, List[UInt8](bytes[0:i])), text_of(tag, List[UInt8](bytes[i + 1 :])))
    raise DecodeError.bad_value(tag)


# ---- layers ------------------------------------------------------------------


def _layer(layer: Layer) -> List[UInt8]:
    if layer.kind == Layer.HOST_PATH:
        return _kinded(_HOST_PATH, layer.path)
    if layer.kind == Layer.IMAGE:
        return _kinded(_IMAGE, layer.image)
    return _provided(layer.provider, layer.reference)


def _layer_of(tag: UInt16, item: List[UInt8]) raises DecodeError -> Layer:
    var read = _kind_of(tag, item)
    if read.kind == _HOST_PATH:
        return Layer.from_host_path(read.text)
    if read.kind == _IMAGE:
        return Layer.from_image(read.text)
    if read.kind == _PROVIDER:
        var split = _provider_of(tag, read.text)
        return Layer.from_provider(split.provider, split.reference)
    raise DecodeError.newer()


# ---- mounts ------------------------------------------------------------------


def _mount(mount: JobMount) -> List[UInt8]:
    var source: List[UInt8]
    if mount.source.kind == MountSource.HOST_PATH:
        source = _kinded(_HOST_PATH, mount.source.path)
    else:
        source = _provided(mount.source.provider, mount.source.reference)
    var sub_path = List[UInt8]()
    if mount.sub_path:
        sub_path = _kinded(1, mount.sub_path.value())
    var mode = UInt8(0)
    if mount.mode == MountMode.ReadWrite:
        mode = 1
    elif mount.mode == MountMode.CopyOnWrite:
        mode = 2
    var parts = List[List[UInt8]]()
    parts.append(source^)
    parts.append(text_bytes(mount.target))
    var mode_part = List[UInt8]()
    mode_part.append(mode)
    parts.append(mode_part^)
    parts.append(sub_path^)
    var no_exec = List[UInt8]()
    no_exec.append(UInt8(1) if mount.no_exec else UInt8(0))
    parts.append(no_exec^)
    var propagation = List[UInt8]()
    propagation.append(0)
    parts.append(propagation^)
    return list_value(parts)


def _mount_of(tag: UInt16, item: List[UInt8]) raises DecodeError -> JobMount:
    var parts = items_of(tag, item)
    if len(parts) != _MOUNT_PARTS:
        if len(parts) > _MOUNT_PARTS:
            raise DecodeError.newer()
        raise DecodeError.bad_value(tag)
    var source_part = _kind_of(tag, parts[0])
    var source: MountSource
    if source_part.kind == _HOST_PATH:
        source = MountSource.from_host_path(source_part.text)
    elif source_part.kind == _PROVIDER:
        var split = _provider_of(tag, source_part.text)
        source = MountSource.from_provider(split.provider, split.reference)
    else:
        raise DecodeError.newer()
    var mode_byte = byte_of(tag, parts[2])
    var mode: MountMode
    if mode_byte == 0:
        mode = MountMode.ReadOnly
    elif mode_byte == 1:
        mode = MountMode.ReadWrite
    elif mode_byte == 2:
        mode = MountMode.CopyOnWrite
    else:
        raise DecodeError.newer()
    var sub_path: Optional[String] = None
    if len(parts[3]) != 0:
        var sub = _kind_of(tag, parts[3])
        if sub.kind != 1:
            raise DecodeError.bad_value(tag)
        sub_path = Optional[String](sub.text.copy())
    var no_exec_byte = byte_of(tag, parts[4])
    if no_exec_byte > 1:
        raise DecodeError.bad_value(tag)
    if byte_of(tag, parts[5]) != 0:
        raise DecodeError.newer()
    return JobMount(
        source=source^,
        target=text_of(tag, parts[1]),
        mode=mode,
        sub_path=sub_path^,
        no_exec=no_exec_byte == 1,
        propagation=Propagation.Private,
    )


# ---- host ports ----------------------------------------------------------------


def _host_port(port: HostPort) -> List[UInt8]:
    var out = be_u16(port.host_port)
    var container = UInt16(0)
    if port.container_port:
        container = port.container_port.value()
    out.extend(Span(be_u16(container)))
    out.append(0)
    return out^


def _host_port_of(tag: UInt16, item: List[UInt8]) raises DecodeError -> HostPort:
    if len(item) > _HOST_PORT_LEN:
        raise DecodeError.newer()
    if len(item) != _HOST_PORT_LEN:
        raise DecodeError.bad_length(tag)
    if item[4] != 0:
        raise DecodeError.newer()
    var container = (UInt16(item[2]) << 8) | UInt16(item[3])
    var container_port: Optional[UInt16] = None
    if container != 0:
        container_port = Optional[UInt16](container)
    return HostPort(
        host_port=(UInt16(item[0]) << 8) | UInt16(item[1]),
        container_port=container_port,
        protocol=PortProtocol.Tcp,
    )
