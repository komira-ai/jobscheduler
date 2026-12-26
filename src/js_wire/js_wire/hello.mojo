# =============================================================================
# hello.mojo: opening a session: `Hello`, its answer `HelloReply` (a
# `Welcome` or a `Refused`) and the parts they share (`InstanceIdentity`).
#
# The port of crates/js-agent-wire/src/hello.rs, except what other modules
# hold: `Phase` is in vocab.mojo; `WireShape`, `WireAccelerator`, `GpuDevice`
# and the checks of the accelerator and of the GPU devices are in shape.mojo;
# `HeldRun` and `check_held` are in held.mojo; `SignedIdentity` and its
# check are in identity.mojo; `check_host_id` is `check.host_id`.
#
# Differences from the Rust code:
#
#   - `HelloReply` is a struct with a tag (`kind`, `HelloReply.WELCOME` or
#     `HelloReply.REFUSED`) and both payloads as `Optional`s, the one that
#     `kind` names present. On the wire it is serde's internally tagged enum:
#     the member `type` (`welcome` or `refused`) and the payload's own members
#     in one object.
#   - `Welcome.write_to` writes the Rust `{:?}` text of a welcome with the
#     session redacted to `".."`.
#   - `Hello` and `HelloReply` are not `Equatable`: no Rust logic compares
#     them.
# =============================================================================

from js_types.accel_vocab import same_optional
from js_types import ProviderId, Shape, TextMap, TypeError, Accelerator, accel_keys
from js_types import COMPRESSOR_KEY, SWAP_BYTES_KEY, ZSWAP_KEY
from json import JsonValue

from .check import (
    At,
    count,
    host_id,
    ident,
    ident_byte,
    in_range,
    labels,
    session,
    text,
    token,
)
from .codec import (
    DecodeError,
    begin_array,
    Sep,
    begin_object,
    def_bool,
    def_items,
    def_string,
    def_text_map,
    def_value,
    end_array,
    end_object,
    expect_object,
    item,
    member,
    opt_bool,
    opt_string,
    opt_u64,
    opt_value,
    put_bool,
    put_opt_bool,
    put_opt_string,
    put_opt_u64,
    put_string,
    put_text_map,
    put_u64,
    req_string,
    req_u64,
    req_value,
    text_of,
    unknown_variant,
    parse_document,
    def_u32,
)
from .defaults import grace_covers_heartbeats
from .error import Rule, ValidationError
from .held import HeldRun, check_held
from .identity import SignedIdentity, check_identity, opt_identity, put_opt_identity
from .limits import (
    MAX_CAPABILITIES,
    MAX_CAPABILITY_KEY_LEN,
    MAX_CODE_LEN,
    MAX_GRACE_MS,
    MAX_HEARTBEAT_INTERVAL_MS,
    MAX_MEMORY_BYTES,
    MAX_SILENCE_LIMIT_MS,
    MAX_VERSION_LEN,
    MIN_HEARTBEAT_INTERVAL_MS,
    MIN_SILENCE_LIMIT_MS,
    capability_value_max,
)
from .network import EGRESS_CAPABILITY, EGRESS_PORTS_CAPABILITY, NetworkCeiling
from .protocol import ProtocolRange
from .refusal import INVALID_HELLO, INVALID_WELCOME, UNSUPPORTED_PROTOCOL
from .shape import GpuDevice, WireShape, check_accelerator, check_gpu_devices
from .vocab import Phase


@fieldwise_init
struct InstanceIdentity(Copyable, Movable, Equatable):
    """Where a launched instance says it runs: the provider's id and the
    instance id the provider gave it. The server matches the two against the
    instance it launched. The cloud's proof of the machine, when the agent
    reads one, is `Hello.identity`."""

    # The provider's id, as in `js-types` provider ids.
    var provider: String
    # The provider's id for the instance, such as an instance id.
    var instance_id: String

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads `provider` and `instance_id`, both required."""
        expect_object(v, "InstanceIdentity")
        return Self(req_string(v, "provider"), req_string(v, "instance_id"))

    def write_json(self, mut buf: List[UInt8]):
        """Writes `{"provider":..,"instance_id":..}`."""
        var sep = begin_object(buf)
        put_string(buf, sep, "provider", self.provider)
        put_string(buf, sep, "instance_id", self.instance_id)
        end_object(buf)

    def validate(self) raises ValidationError:
        """Checks the identity by the rules a hello applies to its `instance`:
        the provider is a provider id and the instance id is an id of the id
        alphabet. A server that names an instance (to check a hello's claim
        against it) uses this, so that it never binds to an identity no hello
        could carry."""
        self.check(At("hello", INVALID_HELLO))

    def check(self, at: At) raises ValidationError:
        """`validate` under the `At` of the message that carries the
        identity."""
        var provider = at.at("instance.provider")
        ident(provider, self.provider)
        try:
            _ = ProviderId.new(self.provider)
        except:
            raise provider.fail(Rule.BadChars)
        ident(at.at("instance.instance_id"), self.instance_id)

    def __eq__(self, other: Self) -> Bool:
        return self.provider == other.provider and self.instance_id == other.instance_id

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _swap_fact(key: String) -> Bool:
    """Whether `key` is a capability `Hello.to_shape` derives from a field of
    the hello."""
    return key == SWAP_BYTES_KEY or key == ZSWAP_KEY or key == COMPRESSOR_KEY


def _is_accel_key(key: String) -> Bool:
    for known in accel_keys():
        if known == key:
            return True
    return False


@fieldwise_init
struct Hello(Copyable, Movable):
    """The first message of a session, agent to server (design 5.2). Proof of
    admission (the host certificate) is not a field: it is what the
    transport's TLS handshake verified. The cloud's signed identity of the
    machine, which is public data, is `Hello.identity`.

    The field name `accepts_host_credential` is retired: an older agent still
    sends it and a receiver ignores it, and the name must not be reused for
    another meaning."""

    # The majors the agent speaks (see `protocol`). Absent means major 1.
    var protocol: ProtocolRange
    # The host's id.
    var host_id: String
    # The pool the host asks to join.
    var pool: String
    # The agent's version text.
    var agent_version: String
    # The provider identity of a launched instance; absent for a machine that
    # has none.
    var instance: Optional[InstanceIdentity]
    # What the host offers.
    var shape: WireShape
    # Typed facts the host reports, such as `os`.
    var capabilities: TextMap
    # The GPU devices behind `shape.gpus`; when listed, as many as
    # `shape.gpus`.
    var gpu_devices: List[GpuDevice]
    # Labels the operator set on the host; none may use the reserved prefix.
    var labels: TextMap
    # The host's phase.
    var phase: Phase
    # The runs the agent already holds. It stays on the wire because every
    # previous release sends and reads it; an agent of this release always
    # sends it empty.
    var held: List[HeldRun]
    # The cloud's signed identity of the machine, as its metadata service
    # served it to the agent: on EC2 the instance identity document and its
    # signature, on Compute Engine the identity token as the `document` and
    # an empty `signature`. Absent when the agent reads none. On the wire it
    # is `{"document": .., "signature": ..}`, both strings.
    var identity: Optional[SignedIdentity]
    # The agent process that sends the hello: an id the agent draws when it
    # starts, unless it takes over the one the process before it on the host
    # left as it stopped, within that session's grace; it sends the id in
    # every hello of that process. An id of `MAX_ID_LEN` bytes of
    # `[A-Za-z0-9._-]`, leading alphanumeric. A server that holds the host
    # live in a session whose hello named the same process takes the hello at
    # once instead of refusing it `host-live`. Absent from an agent that
    # predates the field.
    var agent_process: Optional[String]
    # The host's swap size, in bytes, as the agent read it when it started:
    # `SwapTotal` of `/proc/meminfo`, 0 for a host with no swap. At most
    # `MAX_MEMORY_BYTES`. Swap is never room: nothing books it. Absent from an
    # agent that predates the field, from one that could not read the figure,
    # and from a Mac's agent.
    var swap_bytes: Optional[UInt64]
    # Whether zswap is on, as the agent read it when it started: zswap's
    # `enabled` parameter reads `Y` (true) or `N` (false). Absent from an
    # agent that predates the field, from one that could not read it, and from
    # a Mac's agent.
    var zswap: Optional[Bool]
    # Whether macOS's memory compressor and its swap are active, as the agent
    # read them when it started: both read 1 (true); both read and either is 0
    # (false). Absent from a Linux agent, from an agent that predates the
    # field, and from one that could not read them.
    var compressor: Optional[Bool]
    # When the agent program that sends the hello started, in whole seconds
    # since the Unix epoch: the wall clock as the program read it once at its
    # start. Not checked: the server keeps and shows it as given. Absent from
    # an agent that predates the field and from one whose clock reads before
    # the epoch.
    var agent_start_secs: Optional[UInt64]

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads the members by serde's rules: `host_id`, `pool`,
        `agent_version`, `shape` and `phase` are required; `protocol` reads
        as major 1 and `capabilities`, `gpu_devices`, `labels` and `held` as
        empty when absent; the rest read as none when absent or `null`."""
        expect_object(v, "Hello")
        var protocol = ProtocolRange.first_major()
        var stated = def_value(v, "protocol")
        if stated:
            protocol = ProtocolRange.from_json(stated.value())
        var instance = Optional[InstanceIdentity]()
        var named = opt_value(v, "instance")
        if named:
            instance = Optional[InstanceIdentity](InstanceIdentity.from_json(named.value()))
        var devices = List[GpuDevice]()
        for x in def_items(v, "gpu_devices"):
            devices.append(GpuDevice.from_json(x))
        var held = List[HeldRun]()
        for x in def_items(v, "held"):
            held.append(HeldRun.from_json(x))
        return Self(
            protocol,
            req_string(v, "host_id"),
            req_string(v, "pool"),
            req_string(v, "agent_version"),
            instance^,
            WireShape.from_json(req_value(v, "shape")),
            def_text_map(v, "capabilities"),
            devices^,
            def_text_map(v, "labels"),
            Phase.from_json(req_value(v, "phase")),
            held^,
            opt_identity(v, "identity"),
            opt_string(v, "agent_process"),
            opt_u64(v, "swap_bytes"),
            opt_bool(v, "zswap"),
            opt_bool(v, "compressor"),
            opt_u64(v, "agent_start_secs"),
        )

    @staticmethod
    def decode(text: String) raises DecodeError -> Self:
        """The hello of the JSON `text`."""
        return Self.from_json(parse_document(text))

    def write_json(self, mut buf: List[UInt8]):
        """Writes the members in declaration order, leaving out an `instance`,
        `identity`, `agent_process`, `swap_bytes`, `zswap`, `compressor` and
        `agent_start_secs` that are none."""
        var sep = begin_object(buf)
        member(buf, sep, "protocol")
        self.protocol.write_json(buf)
        put_string(buf, sep, "host_id", self.host_id)
        put_string(buf, sep, "pool", self.pool)
        put_string(buf, sep, "agent_version", self.agent_version)
        if self.instance:
            member(buf, sep, "instance")
            self.instance.value().write_json(buf)
        member(buf, sep, "shape")
        self.shape.write_json(buf)
        put_text_map(buf, sep, "capabilities", self.capabilities)
        member(buf, sep, "gpu_devices")
        var devices = begin_array(buf)
        for device in self.gpu_devices:
            item(buf, devices)
            device.write_json(buf)
        end_array(buf)
        put_text_map(buf, sep, "labels", self.labels)
        member(buf, sep, "phase")
        self.phase.write_json(buf)
        member(buf, sep, "held")
        var runs = begin_array(buf)
        for run in self.held:
            item(buf, runs)
            run.write_json(buf)
        end_array(buf)
        put_opt_identity(buf, sep, "identity", self.identity)
        put_opt_string(buf, sep, "agent_process", self.agent_process)
        put_opt_u64(buf, sep, "swap_bytes", self.swap_bytes)
        put_opt_bool(buf, sep, "zswap", self.zswap)
        put_opt_bool(buf, sep, "compressor", self.compressor)
        put_opt_u64(buf, sep, "agent_start_secs", self.agent_start_secs)
        end_object(buf)

    def encode(self) -> String:
        """The hello as compact JSON text."""
        var buf = List[UInt8]()
        self.write_json(buf)
        return text_of(buf)

    def to_shape(self) raises TypeError -> Shape:
        """The shape the host offers: its resource vector and its
        capabilities. The `accelerator.*` capabilities the host sent are
        dropped and replaced by the facts of `Hello.accelerator`, so a host
        cannot report an accelerator its class, count and devices do not
        state. The `swap-bytes`, `zswap` and `compressor` capabilities the
        host sent are dropped the same way and replaced by `swap_bytes` (its
        value in bytes, when sent), `zswap` (`true`, only when sent as true)
        and `compressor` (`true` or `false`, whichever was sent: a Mac that
        reported its compressor off is told from one that reported nothing),
        so a host cannot claim swap facts its fields do not state."""
        var resources = self.shape.to_resources()
        var capabilities = TextMap()
        var keys = self.capabilities.keys()
        var values = self.capabilities.values()
        for i in range(len(keys)):
            if not _is_accel_key(keys[i]) and not _swap_fact(keys[i]):
                _ = capabilities.insert(keys[i].copy(), values[i].copy())
        var found = self.accelerator()
        if found:
            for entry in found.value().to_capabilities():
                _ = capabilities.insert(entry.key.copy(), entry.value.copy())
        if self.swap_bytes:
            _ = capabilities.insert(String(SWAP_BYTES_KEY), String(self.swap_bytes.value()))
        if self.zswap:
            if self.zswap.value():
                _ = capabilities.insert(String(ZSWAP_KEY), String("true"))
        if self.compressor:
            _ = capabilities.insert(
                String(COMPRESSOR_KEY), String("true") if self.compressor.value() else String("false")
            )
        return Shape.new(resources^, capabilities^)

    def accelerator(self) -> Optional[Accelerator]:
        """The accelerator of the host: what `shape.gpu_class`, `shape.gpus`
        and the least device memory of `gpu_devices` state, through the alias
        table. A hello from an agent that predates `shape.accelerator` has the
        same answer as one that sends it. None when the host has no GPU
        class."""
        return self.shape.derived_accelerator(self.gpu_devices)

    def negotiate(self) raises ValidationError -> UInt32:
        """The protocol major to answer with: the newest both sides speak. A
        range that is empty, or shares no major with this package's, is
        refused; the second reports `UNSUPPORTED_PROTOCOL` so the agent can
        tell it from a malformed hello."""
        self.protocol.check("protocol", INVALID_HELLO)
        var newest = self.protocol.negotiate(ProtocolRange.this())
        if not newest:
            raise ValidationError("protocol", Rule.UnsupportedProtocol, UNSUPPORTED_PROTOCOL)
        return newest.value()

    def validate(self) raises ValidationError:
        """Checks the hello against every bound of `limits`: the protocol
        range, the ids, the shape, GPU facts, labels and capabilities (the
        network ceiling among them, as `NetworkCeiling.from_capabilities`
        reads it), the held runs (no run id twice), the swap size and the size
        of the signed identity (its signature is the provider's to check). The
        server calls it on every hello before it looks at the pool or the
        credential; `validate` reads no state."""
        _ = self.negotiate()
        var at = At("hello", INVALID_HELLO)
        host_id(at.at("host_id"), self.host_id)
        ident(at.at("pool"), self.pool)
        text(at.at("agent_version"), self.agent_version, MAX_VERSION_LEN)
        if self.instance:
            self.instance.value().check(at)
        self.shape.check(at)
        self._check_capabilities(at.at("capabilities"))
        _ = NetworkCeiling.from_capabilities(self.capabilities)
        check_gpu_devices(at.at("gpu_devices"), self.shape, self.gpu_devices)
        check_accelerator(at, self.shape, self.gpu_devices)
        labels(at.at("labels"), self.labels)
        check_held(at.at("held"), self.held)
        if self.agent_process:
            ident(at.at("agent_process"), self.agent_process.value())
        if self.swap_bytes:
            in_range(at.at("swap_bytes"), self.swap_bytes.value(), 0, MAX_MEMORY_BYTES)
        if self.identity:
            check_identity(at, self.identity.value())

    def _check_capabilities(self, at: At) raises ValidationError:
        count(at, len(self.capabilities), MAX_CAPABILITIES)
        var keys = self.capabilities.keys()
        var values = self.capabilities.values()
        for i in range(len(keys)):
            token(at, keys[i], MAX_CAPABILITY_KEY_LEN)
            # The network ceiling's values are named by their key, as the
            # parser names them.
            var named = at
            if keys[i] == EGRESS_CAPABILITY:
                named = at.at("capabilities.egress")
            elif keys[i] == EGRESS_PORTS_CAPABILITY:
                named = at.at("capabilities.egress-ports")
            text(named, values[i], capability_value_max(keys[i]))


@fieldwise_init
struct Welcome(Copyable, Movable, Equatable, Writable):
    """The server's answer to an accepted `Hello`.

    The field name `host_credential` is retired: an older server may still
    send it and a receiver ignores it, and the name must not be reused for
    another meaning."""

    # The protocol major both sides speak from here on. Absent means major 1.
    var protocol: UInt32
    # The session. Every heartbeat names it; a heartbeat for another epoch is
    # stale.
    var epoch: UInt64
    # How often the agent heartbeats, in milliseconds: at least
    # `MIN_HEARTBEAT_INTERVAL_MS`, at most `MAX_HEARTBEAT_INTERVAL_MS`.
    var heartbeat_interval_ms: UInt64
    # How long the server waits in silence before it treats the host as lost,
    # in milliseconds. It exceeds two heartbeat intervals
    # (`grace_covers_heartbeats`) and is at most `MAX_GRACE_MS`.
    var grace_ms: UInt64
    # The pool the host was admitted to.
    var pool: String
    # The session secret: an opaque token of at most `MAX_SESSION_LEN` bytes of
    # `[A-Za-z0-9._-]`. The server issues a fresh one at every admitted hello,
    # and every heartbeat of the session must carry it; a later hello replaces
    # it, with the new epoch, so the old one stops working. It is a secret the
    # agent keeps in memory and never logs. A welcome without one (a server of
    # the first version) decodes as an empty text, which `validate` refuses.
    var session: String
    # Whether this server hands the host's starts and stops out by the dispatch
    # poll and leaves them out of its heartbeats' replies: said only to an
    # agent whose hello reported the dispatch capability, by a server that
    # serves the poll. Absent (a server from before the poll) means `False`.
    var dispatch_poll: Bool
    # The silence limit of this session, in milliseconds: the server ends every
    # job of the host as lost once it has applied no hello or heartbeat of the
    # host for this long. At least `MIN_SILENCE_LIMIT_MS`, at most
    # `MAX_SILENCE_LIMIT_MS`. Absent means the server ends none, and the agent
    # stops no running job for a silence.
    var silence_limit_ms: Optional[UInt64]

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads `epoch`, `heartbeat_interval_ms`, `grace_ms` and `pool`
        (required), `protocol` (1 when absent), `session` (empty when absent),
        `dispatch_poll` (`False` when absent) and `silence_limit_ms` (none
        when absent or `null`)."""
        expect_object(v, "Welcome")
        return Self(
            def_u32(v, "protocol", 1),
            req_u64(v, "epoch"),
            req_u64(v, "heartbeat_interval_ms"),
            req_u64(v, "grace_ms"),
            req_string(v, "pool"),
            def_string(v, "session"),
            def_bool(v, "dispatch_poll"),
            opt_u64(v, "silence_limit_ms"),
        )

    @staticmethod
    def decode(text: String) raises DecodeError -> Self:
        """The welcome of the JSON `text`."""
        return Self.from_json(parse_document(text))

    def _write_members(self, mut buf: List[UInt8], mut sep: Sep):
        put_u64(buf, sep, "protocol", UInt64(self.protocol))
        put_u64(buf, sep, "epoch", self.epoch)
        put_u64(buf, sep, "heartbeat_interval_ms", self.heartbeat_interval_ms)
        put_u64(buf, sep, "grace_ms", self.grace_ms)
        put_string(buf, sep, "pool", self.pool)
        put_string(buf, sep, "session", self.session)
        if self.dispatch_poll:
            put_bool(buf, sep, "dispatch_poll", True)
        put_opt_u64(buf, sep, "silence_limit_ms", self.silence_limit_ms)

    def write_json(self, mut buf: List[UInt8]):
        """Writes the members in declaration order, leaving out a
        `dispatch_poll` that is `False` and a `silence_limit_ms` that is
        none."""
        var sep = begin_object(buf)
        self._write_members(buf, sep)
        end_object(buf)

    def encode(self) -> String:
        """The welcome as compact JSON text."""
        var buf = List[UInt8]()
        self.write_json(buf)
        return text_of(buf)

    def validate(self) raises ValidationError:
        """Checks the welcome the way the agent must before it acts on it: a
        server (or whoever answers in its place) is not trusted to send a zero
        interval that would make the agent spin, a grace shorter than the
        interval, a silence limit out of its range, or a protocol the agent
        does not speak."""
        var at = At("welcome", INVALID_WELCOME)
        var speaks = ProtocolRange.this()
        in_range(at.at("protocol"), UInt64(self.protocol), UInt64(speaks.min), UInt64(speaks.max))
        in_range(
            at.at("heartbeat_interval_ms"),
            self.heartbeat_interval_ms,
            MIN_HEARTBEAT_INTERVAL_MS,
            MAX_HEARTBEAT_INTERVAL_MS,
        )
        var grace = at.at("grace_ms")
        in_range(grace, self.grace_ms, 1, MAX_GRACE_MS)
        if not grace_covers_heartbeats(self.heartbeat_interval_ms, self.grace_ms):
            raise grace.fail(Rule.Inconsistent)
        ident(at.at("pool"), self.pool)
        if self.silence_limit_ms:
            in_range(
                at.at("silence_limit_ms"),
                self.silence_limit_ms.value(),
                MIN_SILENCE_LIMIT_MS,
                MAX_SILENCE_LIMIT_MS,
            )
        session(at.at("session"), self.session)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.protocol == other.protocol
            and self.epoch == other.epoch
            and self.heartbeat_interval_ms == other.heartbeat_interval_ms
            and self.grace_ms == other.grace_ms
            and self.pool == other.pool
            and self.session == other.session
            and self.dispatch_poll == other.dispatch_poll
            and self.silence_limit_ms == other.silence_limit_ms
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes every field but `session`, which prints as `".."`: the
        secret never reaches a log or a panic message, also through a type
        that holds a welcome (`HelloReply`). The text is Rust's `{:?}` of the
        welcome."""
        writer.write("Welcome { protocol: ", self.protocol)
        writer.write(", epoch: ", self.epoch)
        writer.write(", heartbeat_interval_ms: ", self.heartbeat_interval_ms)
        writer.write(", grace_ms: ", self.grace_ms)
        writer.write(", pool: ", _debug_text(self.pool))
        writer.write(", session: \"..\"")
        writer.write(", dispatch_poll: ", "true" if self.dispatch_poll else "false")
        if self.silence_limit_ms:
            writer.write(", silence_limit_ms: Some(", self.silence_limit_ms.value(), ") }")
        else:
            writer.write(", silence_limit_ms: None }")


def _hex_digit(n: Int) -> String:
    var digits = "0123456789abcdef"
    return String(digits[byte = n : n + 1])


def _debug_text(value: String) -> String:
    """`value` as Rust's `{:?}` writes a string: in quotes, with `"`, `\\`,
    newline, carriage return and tab escaped and any other control character
    as `\\u{..}`."""
    var out = String("\"")
    for c in value.codepoints():
        var n = Int(c.to_u32())
        if n == 0x22:
            out += "\\\""
        elif n == 0x5C:
            out += "\\\\"
        elif n == 0x0A:
            out += "\\n"
        elif n == 0x0D:
            out += "\\r"
        elif n == 0x09:
            out += "\\t"
        elif n < 0x20 or n == 0x7F:
            var digits = _hex_digit(n // 16) + _hex_digit(n % 16) if n >= 16 else _hex_digit(n)
            out += "\\u{" + digits + "}"
        else:
            out += String(c)
    out += "\""
    return out^


@fieldwise_init
struct Refused(Copyable, Movable, Equatable):
    """A refusal of a hello: the constant code of `refusal` and no host is
    created."""

    # Why the hello was refused. A code this version does not know is still a
    # refusal.
    var code: String
    # For `UNSUPPORTED_PROTOCOL`: the majors the server speaks.
    var supported: Optional[ProtocolRange]
    # For `HOST_CONTRACT` and `EXECUTION_MISMATCH`: the capability at fault
    # (`runtime`, `gpu-toolkit` or `exec`). A peer that predates the field
    # ignores it and reads the code.
    var field: Optional[String]
    # For `SHAPE_NOT_ACCEPTED`: which condition failed (one of
    # `SHAPE_BELOW_FLOOR`, `SHAPE_QUOTA_DEFAULT`, `SHAPE_QUOTA_WITHOUT_DISK`).
    # A peer that predates the field ignores it and reads the code.
    var reason: Optional[String]

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads `code` (required) and `supported`, `field` and `reason`
        (none when absent or `null`)."""
        expect_object(v, "Refused")
        var supported = Optional[ProtocolRange]()
        var stated = opt_value(v, "supported")
        if stated:
            supported = Optional[ProtocolRange](ProtocolRange.from_json(stated.value()))
        return Self(req_string(v, "code"), supported, opt_string(v, "field"), opt_string(v, "reason"))

    @staticmethod
    def decode(text: String) raises DecodeError -> Self:
        """The refusal of the JSON `text`."""
        return Self.from_json(parse_document(text))

    def _write_members(self, mut buf: List[UInt8], mut sep: Sep):
        put_string(buf, sep, "code", self.code)
        if self.supported:
            member(buf, sep, "supported")
            self.supported.value().write_json(buf)
        put_opt_string(buf, sep, "field", self.field)
        put_opt_string(buf, sep, "reason", self.reason)

    def write_json(self, mut buf: List[UInt8]):
        """Writes the members in declaration order, leaving out those that
        are none."""
        var sep = begin_object(buf)
        self._write_members(buf, sep)
        end_object(buf)

    def encode(self) -> String:
        """The refusal as compact JSON text."""
        var buf = List[UInt8]()
        self.write_json(buf)
        return text_of(buf)

    def validate(self) raises ValidationError:
        """Checks the refusal: a short code and a sane range."""
        var at = At("refused", INVALID_WELCOME)
        token(at.at("code"), self.code, MAX_CODE_LEN)
        if self.field:
            token(at.at("field"), self.field.value(), MAX_CAPABILITY_KEY_LEN)
        if self.reason:
            token(at.at("reason"), self.reason.value(), MAX_CODE_LEN)
        if self.supported:
            self.supported.value().check("supported", INVALID_WELCOME)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.code == other.code
            and same_optional(self.supported, other.supported)
            and same_optional(self.field, other.field)
            and same_optional(self.reason, other.reason)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct HelloReply(Copyable, Movable, Writable):
    """What a hello is answered with, as one value: a welcome, or a refusal.
    This is the transport-neutral form. Over HTTP the lease server sends the
    welcome bare (status 200, the fields of `Welcome`) and a refusal as the
    error body every route of the API uses: a 4xx or 5xx status and
    `{"error": "<code>"}`, with `"supported"` (a `ProtocolRange`) beside it
    for `UNSUPPORTED_PROTOCOL` and `"field"` (the capability at fault) for
    `HOST_CONTRACT` and `EXECUTION_MISMATCH`. `Refused.code` is that `error`.
    The agent reads that HTTP shape, not this tagged one.

    On the wire it is one object tagged by `type`: `welcome` with the members
    of a `Welcome`, or `refused` with the members of a `Refused`."""

    # `kind` of a reply that carries a welcome: the host is admitted.
    comptime WELCOME: UInt8 = 0
    # `kind` of a reply that carries a refusal: the host is not admitted.
    comptime REFUSED: UInt8 = 1

    # `WELCOME` or `REFUSED`.
    var kind: UInt8
    # The welcome, present when `kind` is `WELCOME`.
    var welcome: Optional[Welcome]
    # The refusal, present when `kind` is `REFUSED`.
    var refused: Optional[Refused]

    def __init__(out self, kind: UInt8, var welcome: Optional[Welcome], var refused: Optional[Refused]):
        self.kind = kind
        self.welcome = welcome^
        self.refused = refused^

    @staticmethod
    def of_welcome(var welcome: Welcome) -> Self:
        """The reply that admits the host."""
        return Self(Self.WELCOME, Optional[Welcome](welcome^), Optional[Refused]())

    @staticmethod
    def of_refused(var refused: Refused) -> Self:
        """The reply that does not admit the host."""
        return Self(Self.REFUSED, Optional[Welcome](), Optional[Refused](refused^))

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads the member `type` (required: `welcome` or `refused`) and the
        payload it names from the same object."""
        expect_object(v, "HelloReply")
        var tag = req_string(v, "type")
        if tag == "welcome":
            return Self.of_welcome(Welcome.from_json(v))
        if tag == "refused":
            return Self.of_refused(Refused.from_json(v))
        raise unknown_variant("HelloReply", tag)

    @staticmethod
    def decode(text: String) raises DecodeError -> Self:
        """The reply of the JSON `text`."""
        return Self.from_json(parse_document(text))

    def write_json(self, mut buf: List[UInt8]):
        """Writes `type` and then the payload's members."""
        var sep = begin_object(buf)
        if self.kind == Self.WELCOME:
            put_string(buf, sep, "type", "welcome")
            self.welcome.value()._write_members(buf, sep)
        else:
            put_string(buf, sep, "type", "refused")
            self.refused.value()._write_members(buf, sep)
        end_object(buf)

    def encode(self) -> String:
        """The reply as compact JSON text."""
        var buf = List[UInt8]()
        self.write_json(buf)
        return text_of(buf)

    def validate(self) raises ValidationError:
        """Checks whichever answer this is."""
        if self.kind == Self.WELCOME:
            self.welcome.value().validate()
        else:
            self.refused.value().validate()

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust `{:?}` text: `Welcome(..)` or `Refused(..)` around
        the payload's own text (the welcome's session redacted)."""
        if self.kind == Self.WELCOME:
            writer.write("Welcome(", self.welcome.value(), ")")
        else:
            var r = self.refused.value().copy()
            writer.write("Refused(Refused { code: ", _debug_text(r.code))
            writer.write(", supported: ", _debug_range(r.supported))
            writer.write(", field: ", _debug_opt_text(r.field))
            writer.write(", reason: ", _debug_opt_text(r.reason), " })")


def _debug_opt_text(value: Optional[String]) -> String:
    if value:
        return String("Some(") + _debug_text(value.value()) + ")"
    return String("None")


def _debug_range(value: Optional[ProtocolRange]) -> String:
    if value:
        return String("Some(ProtocolRange { min: ") + String(value.value().min) + ", max: " + String(value.value().max) + " })"
    return String("None")
