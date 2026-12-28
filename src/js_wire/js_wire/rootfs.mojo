# =============================================================================
# rootfs.mojo: a job's file system beyond its image: the read-only `Layer`s of
# its root, the trees it sees at paths of its own (`JobMount`, each from a
# `MountSource` with a `MountMode`, a `Propagation` and its options) and the
# ports of the host's loopback it may reach (`HostPort`, with a
# `PortProtocol`).
#
# The port of crates/js-agent-wire/src/rootfs.rs.
#
# No enum here has a catch-all value: a kind of layer or mount source, a mode,
# a propagation or a protocol this version does not know is a decode error.
#
# Differs from Rust:
#
#   - `Layer` and `MountSource` are Rust enums with data. Here each is a
#     struct with a `kind` (`Layer.HOST_PATH`, `Layer.IMAGE`,
#     `Layer.PROVIDER`; `MountSource.HOST_PATH`, `MountSource.PROVIDER`) and
#     the fields of every variant (`path`, `image`, `provider`, `reference`),
#     of which only the variant's own are meaningful (the others are empty).
#     Build one with `Layer.from_host_path`, `Layer.from_image`,
#     `Layer.from_provider`, `MountSource.from_host_path` or
#     `MountSource.from_provider`.
#   - `check_host_ports` finds a repeated job port with a pair of loops, as
#     the protocol has the one value `Tcp`.
# =============================================================================

from js_types import PortMap
from js_types.path import (
    absolute as path_absolute,
    distinct as path_distinct,
    relative as path_relative,
    target as path_target,
)
from json import JsonValue

from .check import At, count, path_rule, text
from .codec import (
    DecodeError,
    begin_object,
    def_bool,
    def_value,
    end_object,
    expect_object,
    member,
    opt_string,
    opt_u16,
    put_bool,
    put_opt_string,
    put_string,
    put_u64,
    read_string,
    req_string,
    req_u16,
    req_value,
    unknown_variant,
    write_string,
)
from .error import Rule, ValidationError
from .image import image as check_image, pinned as check_pinned
from .limits import MAX_LAYERS, MAX_MOUNTS, MAX_PORTS, MAX_PROVIDER_NAME_LEN, MAX_PROVIDER_REF_LEN
from .refusal import IMAGE_DIGEST_REQUIRED, INVALID_IMAGE, INVALID_JOB, INVALID_MOUNT


def is_provider_name(name: String) -> Bool:
    """Whether `name` is a provider's name: 1 to `MAX_PROVIDER_NAME_LEN` bytes
    of `[a-z0-9-]`, the first a letter. The server, the agent's flags and the
    wire hold a name to this one rule."""
    var bytes = name.as_bytes()
    var n = len(bytes)
    if n == 0 or n > MAX_PROVIDER_NAME_LEN:
        return False
    if not (bytes[0] >= 0x61 and bytes[0] <= 0x7A):
        return False
    for b in bytes:
        var ok = (b >= 0x61 and b <= 0x7A) or (b >= 0x30 and b <= 0x39) or b == 0x2D
        if not ok:
            return False
    return True


def _check_provider(name: At, reference: At, provider: String, ref_text: String) raises ValidationError:
    """A provider source's name (`name`, as `is_provider_name` has it, else
    `BadChars`) and ref (`reference`, as `text` has it up to
    `MAX_PROVIDER_REF_LEN`), each under its own field."""
    if not is_provider_name(provider):
        raise name.fail(Rule.BadChars)
    text(reference, ref_text, MAX_PROVIDER_REF_LEN)


def _absolute(at: At, value: String) raises ValidationError:
    try:
        path_absolute(value)
    except fault:
        raise at.fail(path_rule(fault))


def _target(at: At, value: String) raises ValidationError:
    try:
        path_target(value)
    except fault:
        raise at.fail(path_rule(fault))


def _relative(at: At, value: String) raises ValidationError:
    try:
        path_relative(value, True)
    except fault:
        raise at.fail(path_rule(fault))


def _object(v: JsonValue, what: StringSlice) raises DecodeError:
    expect_object(v, what)


@fieldwise_init
struct Layer(Copyable, Movable):
    """One read-only layer of a job's root, stacked above the layers before
    it. Tagged by `type` on the wire: `host_path`, `image` or `provider`."""

    comptime HOST_PATH: UInt8 = 0
    comptime IMAGE: UInt8 = 1
    comptime PROVIDER: UInt8 = 2

    # Which variant: `HOST_PATH`, `IMAGE` or `PROVIDER`.
    var kind: UInt8
    # HOST_PATH: the directory's path on the host, absolute, in normal form,
    # at most `MAX_PATH_LEN` bytes, no control or format character.
    var path: String
    # IMAGE: the image reference, `name[:tag]@sha256:<64 hex>`; its own layers
    # are flattened into one tree and its configuration is not used.
    var image: String
    # PROVIDER: the node-local provider's name, as `is_provider_name` has it.
    var provider: String
    # PROVIDER: what the provider is asked for, untouched: 1 to
    # `MAX_PROVIDER_REF_LEN` bytes with no control or format character. `ref`
    # in the text.
    var reference: String

    @staticmethod
    def from_host_path(path: String) -> Self:
        """A directory on the host, by absolute path."""
        return Self(Self.HOST_PATH, path.copy(), String(), String(), String())

    @staticmethod
    def from_image(image: String) -> Self:
        """An image pinned by digest."""
        return Self(Self.IMAGE, String(), image.copy(), String(), String())

    @staticmethod
    def from_provider(provider: String, reference: String) -> Self:
        """A tree the node-local provider `provider` makes for `reference`."""
        return Self(Self.PROVIDER, String(), String(), provider.copy(), reference.copy())

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads the object tagged by `type`; any other tag is refused."""
        _object(v, "Layer")
        var tag = req_string(v, "type")
        if tag == "host_path":
            return Self.from_host_path(req_string(v, "path"))
        if tag == "image":
            return Self.from_image(req_string(v, "image"))
        if tag == "provider":
            return Self.from_provider(req_string(v, "provider"), req_string(v, "ref"))
        raise unknown_variant("Layer", tag)

    def write_json(self, mut buf: List[UInt8]):
        """Writes the object, `type` first."""
        var sep = begin_object(buf)
        if self.kind == Self.HOST_PATH:
            put_string(buf, sep, "type", "host_path")
            put_string(buf, sep, "path", self.path)
        elif self.kind == Self.IMAGE:
            put_string(buf, sep, "type", "image")
            put_string(buf, sep, "image", self.image)
        else:
            put_string(buf, sep, "type", "provider")
            put_string(buf, sep, "provider", self.provider)
            put_string(buf, sep, "ref", self.reference)
        end_object(buf)


@fieldwise_init
struct MountMode(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """How a host directory appears in the job. Read-only is the default,
    left out of the text."""

    var _v: UInt8

    # The job reads the directory and cannot write it.
    comptime ReadOnly = MountMode(_v=0)
    # The job's writes reach the host directory.
    comptime ReadWrite = MountMode(_v=1)
    # The job may change the directory; its changes are its own and never
    # reach the host directory.
    comptime CopyOnWrite = MountMode(_v=2)

    def name(self) -> StaticString:
        """The wire text: `read_only`, `read_write` or `copy_on_write`."""
        if self._v == 0:
            return "read_only"
        elif self._v == 1:
            return "read_write"
        return "copy_on_write"

    def is_read_only(self) -> Bool:
        """Whether this is `ReadOnly`, the value a mount leaves out."""
        return self._v == 0

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """The mode its text names; any other text is refused."""
        var t = read_string(v, "MountMode")
        if t == "read_only":
            return Self.ReadOnly
        if t == "read_write":
            return Self.ReadWrite
        if t == "copy_on_write":
            return Self.CopyOnWrite
        raise unknown_variant("MountMode", t)

    def write_json(self, mut buf: List[UInt8]):
        """Writes the wire text as a JSON string."""
        write_string(buf, String(self.name()))

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the wire text."""
        writer.write(self.name())


@fieldwise_init
struct Propagation(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """How mounts made below a mount's source reach the job. No catch-all
    value: a later one is added with its build item."""

    var _v: UInt8

    # Nothing the host mounts below the source after the start reaches the
    # job, and nothing the job mounts reaches the host.
    comptime Private = Propagation(_v=0)

    def name(self) -> StaticString:
        """The wire text: `private`."""
        return "private"

    def is_private(self) -> Bool:
        """Whether this is `Private`, the value a mount leaves out."""
        return self._v == 0

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """`private`; any other text is refused."""
        var t = read_string(v, "Propagation")
        if t == "private":
            return Self.Private
        raise unknown_variant("Propagation", t)

    def write_json(self, mut buf: List[UInt8]):
        """Writes the wire text as a JSON string."""
        write_string(buf, String(self.name()))

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the wire text."""
        writer.write(self.name())


@fieldwise_init
struct MountSource(Copyable, Movable):
    """What a mount shows. Tagged by `type` on the wire: `host_path` or
    `provider`."""

    comptime HOST_PATH: UInt8 = 0
    comptime PROVIDER: UInt8 = 1

    # Which variant: `HOST_PATH` or `PROVIDER`.
    var kind: UInt8
    # HOST_PATH: a directory on the host, held to the rules of a host-path
    # layer.
    var path: String
    # PROVIDER: the provider's name, as `is_provider_name` has it.
    var provider: String
    # PROVIDER: what the provider is asked for, untouched. `ref` in the text.
    var reference: String

    @staticmethod
    def from_host_path(path: String) -> Self:
        """A directory on the host, by absolute path."""
        return Self(Self.HOST_PATH, path.copy(), String(), String())

    @staticmethod
    def from_provider(provider: String, reference: String) -> Self:
        """A tree the node-local provider `provider` makes for `reference`."""
        return Self(Self.PROVIDER, String(), provider.copy(), reference.copy())

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads the object tagged by `type`; any other tag is refused."""
        _object(v, "MountSource")
        var tag = req_string(v, "type")
        if tag == "host_path":
            return Self.from_host_path(req_string(v, "path"))
        if tag == "provider":
            return Self.from_provider(req_string(v, "provider"), req_string(v, "ref"))
        raise unknown_variant("MountSource", tag)

    def write_json(self, mut buf: List[UInt8]):
        """Writes the object, `type` first."""
        var sep = begin_object(buf)
        if self.kind == Self.HOST_PATH:
            put_string(buf, sep, "type", "host_path")
            put_string(buf, sep, "path", self.path)
        else:
            put_string(buf, sep, "type", "provider")
            put_string(buf, sep, "provider", self.provider)
            put_string(buf, sep, "ref", self.reference)
        end_object(buf)


@fieldwise_init
struct JobMount(Copyable, Movable):
    """A tree at a path in the job's file system: where it comes from, where
    it appears, how the job may change it, and the options every source
    shares. Not `Mount`, which names one of the agent's roots and a path below
    it. Every option is left out of the text when it holds its default."""

    # Where the tree comes from.
    var source: MountSource
    # Where it appears: an absolute path in the job's file system, at most
    # `MAX_PATH_LEN` bytes with its leading `/`, ASCII, in normal form, not
    # `/`, with no `:`, `,` or `\`, and outside the places the runtime keeps
    # for itself. A target may lie below another mount's; two may not be
    # equal, compared in lower case.
    var target: String
    # Read-only (the default, left out), read-write or copy-on-write.
    var mode: MountMode
    # A directory of the source to mount instead of its root, as a relative
    # path; empty is the root. Absent (left out): the source's root.
    var sub_path: Optional[String]
    # Nothing in the mount may be run or mapped executable. Left out when
    # false.
    var no_exec: Bool
    # How mounts below the source reach the job: private (the default, left
    # out).
    var propagation: Propagation

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads the object: `source` and `target` are required, the rest
        take their defaults when absent."""
        _object(v, "JobMount")
        var source = MountSource.from_json(req_value(v, "source"))
        var target = req_string(v, "target")
        var mode = MountMode.ReadOnly
        var m = def_value(v, "mode")
        if m:
            mode = MountMode.from_json(m.value())
        var sub_path = opt_string(v, "sub_path")
        var no_exec = def_bool(v, "no_exec")
        var propagation = Propagation.Private
        var p = def_value(v, "propagation")
        if p:
            propagation = Propagation.from_json(p.value())
        return Self(source^, target^, mode, sub_path^, no_exec, propagation)

    def write_json(self, mut buf: List[UInt8]):
        """Writes the members in declaration order, each at its default left
        out."""
        var sep = begin_object(buf)
        member(buf, sep, "source")
        self.source.write_json(buf)
        put_string(buf, sep, "target", self.target)
        if not self.mode.is_read_only():
            member(buf, sep, "mode")
            self.mode.write_json(buf)
        put_opt_string(buf, sep, "sub_path", self.sub_path)
        if self.no_exec:
            put_bool(buf, sep, "no_exec", True)
        if not self.propagation.is_private():
            member(buf, sep, "propagation")
            self.propagation.write_json(buf)
        end_object(buf)


@fieldwise_init
struct PortProtocol(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """The protocol of a host port. No catch-all value: a later one is added
    with its build item."""

    var _v: UInt8

    # A TCP connection to the host port, through a listener on the job's port.
    comptime Tcp = PortProtocol(_v=0)

    def name(self) -> StaticString:
        """The wire text: `tcp`."""
        return "tcp"

    def is_tcp(self) -> Bool:
        """Whether this is `Tcp`, the value a host port leaves out."""
        return self._v == 0

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """`tcp`; any other text is refused."""
        var t = read_string(v, "PortProtocol")
        if t == "tcp":
            return Self.Tcp
        raise unknown_variant("PortProtocol", t)

    def write_json(self, mut buf: List[UInt8]):
        """Writes the wire text as a JSON string."""
        write_string(buf, String(self.name()))

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the wire text."""
        writer.write(self.name())


@fieldwise_init
struct HostPort(Copyable, Movable):
    """A port on the host's loopback that the job reaches at a port of its own
    loopback. Its options are left out of the text at their defaults."""

    # The port on the host's loopback, from 1 to 65535.
    var host_port: UInt16
    # The port on the job's loopback, from 1 to 65535. Absent (left out):
    # `host_port`.
    var container_port: Optional[UInt16]
    # TCP (the default, left out).
    var protocol: PortProtocol

    def job_port(self) -> UInt16:
        """The port the job connects to: `container_port`, or `host_port` when
        it is absent."""
        if self.container_port:
            return self.container_port.value()
        return self.host_port

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads the object: `host_port` is required (a number from 0 to
        65535), the rest take their defaults when absent."""
        _object(v, "HostPort")
        var host_port = req_u16(v, "host_port")
        var container_port = opt_u16(v, "container_port")
        var protocol = PortProtocol.Tcp
        var p = def_value(v, "protocol")
        if p:
            protocol = PortProtocol.from_json(p.value())
        return Self(host_port, container_port, protocol)

    def write_json(self, mut buf: List[UInt8]):
        """Writes the members in declaration order, each at its default left
        out."""
        var sep = begin_object(buf)
        put_u64(buf, sep, "host_port", UInt64(self.host_port))
        if self.container_port:
            put_u64(buf, sep, "container_port", UInt64(self.container_port.value()))
        if not self.protocol.is_tcp():
            member(buf, sep, "protocol")
            self.protocol.write_json(buf)
        end_object(buf)


def check_layers(layers: List[Layer]) raises ValidationError:
    """The layers of a start: at most `MAX_LAYERS` (`layers`, `invalid-job`);
    a host path as `path.absolute` has it (`layers.path`, `invalid-job`); an
    image in the image grammar (`layers.image`, `invalid-image`); a
    provider's name and ref as `_check_provider` has them (`layers.provider`,
    `layers.ref`, `invalid-job`). An image's digest is checked by
    `pin_layers`."""
    var at = At("layers", INVALID_JOB)
    count(at, len(layers), MAX_LAYERS)
    for layer in layers:
        if layer.kind == Layer.HOST_PATH:
            _absolute(at.at("layers.path"), layer.path)
        elif layer.kind == Layer.IMAGE:
            check_image(At("layers.image", INVALID_IMAGE), layer.image)
        else:
            _check_provider(at.at("layers.provider"), at.at("layers.ref"), layer.provider, layer.reference)


def pin_layers(layers: List[Layer]) raises ValidationError:
    """Every image layer pinned by a `sha256:` digest (`layers.image`,
    `image-digest-required`), after `check_layers` has passed."""
    var at = At("layers.image", IMAGE_DIGEST_REQUIRED)
    for layer in layers:
        if layer.kind == Layer.IMAGE:
            check_pinned(at, layer.image)


def check_mounts(mounts: List[JobMount]) raises ValidationError:
    """The mounts of a start, refused `invalid-mount`: at most `MAX_MOUNTS`
    (`mounts`); each host-path source as `path.absolute` has it
    (`mounts.source.path`), each provider source's name and ref as
    `_check_provider` has them (`mounts.source.provider`,
    `mounts.source.ref`), each target as `path.target` has it
    (`mounts.target`), each `sub_path` as `path.relative` has it, empty
    allowed (`mounts.sub_path`); and no two targets equal in lower case
    (`path.distinct`, `mounts.target`)."""
    var at = At("mounts", INVALID_MOUNT)
    count(at, len(mounts), MAX_MOUNTS)
    var source = at.at("mounts.source.path")
    var target = at.at("mounts.target")
    var sub_path = at.at("mounts.sub_path")
    var provider = at.at("mounts.source.provider")
    var reference = at.at("mounts.source.ref")
    var targets = List[String]()
    for mount in mounts:
        if mount.source.kind == MountSource.HOST_PATH:
            _absolute(source, mount.source.path)
        else:
            _check_provider(provider, reference, mount.source.provider, mount.source.reference)
        _target(target, mount.target)
        if mount.sub_path:
            _relative(sub_path, mount.sub_path.value())
        targets.append(mount.target.copy())
    try:
        path_distinct(targets)
    except fault:
        raise target.fail(path_rule(fault))


def check_host_ports(ports: List[HostPort], declared: List[PortMap]) raises ValidationError:
    """The host ports of a start, refused `invalid-job`: at most `MAX_PORTS`
    (`host_ports`); each `host_port` from 1 to 65535 (`host_ports.host_port`)
    and each `container_port`, when given, too (`host_ports.container_port`);
    no two of one protocol at one job port (`HostPort.job_port`), and no job
    port that is the `container` port of one of the start's declared `ports`,
    which is the job's own listener's (`host_ports.container_port`). Two job
    ports of one host port are allowed."""
    var at = At("host_ports", INVALID_JOB)
    count(at, len(ports), MAX_PORTS)
    var job_port = at.at("host_ports.container_port")
    for port in ports:
        if port.host_port == 0:
            raise at.at("host_ports.host_port").fail(Rule.OutOfRange)
        if port.container_port and port.container_port.value() == 0:
            raise job_port.fail(Rule.OutOfRange)
        for map in declared:
            if map.container == port.job_port():
                raise job_port.fail(Rule.Inconsistent)
    for i in range(len(ports)):
        for j in range(i):
            if ports[i].protocol == ports[j].protocol and ports[i].job_port() == ports[j].job_port():
                raise job_port.fail(Rule.Duplicate)
