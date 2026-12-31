# =============================================================================
# config.mojo: the settings of one pool of self-registered hosts.
#
# The port of crates/js-registry/src/config.rs, but for `placement_shape` and
# `quota_default`, which are in `config_shape`. A pool names what it promises
# and books of each host (its shape, its class and the percent of memory), how
# many hosts it holds, its timing, and the choices that shape a host's row.
#
# Differences from Rust:
#   - A `PoolConfig` is built by a chain of methods that each take it (`var
#     self`) and answer it, as Rust's `self` methods do; to keep the value
#     built so far, chain from `config.copy()`.
#   - `max_machines` is an `Optional[Int]` (Rust `Option<usize>`) and the crate
#     private accessors are public.
#   - `ACCEL_KEYS` is `js_types.accel_keys()`; `ConfigError` is one struct with
#     a tag and a text payload, built by a static method of the variant's name.
# =============================================================================

from js_caps import FLAG_SET, GPU_TOOLKIT, SCRATCH_QUOTA
from js_hostbook import HostBook
from js_types import (
    EXEC_KEY,
    ExecMode,
    HostId,
    MemoryHeadroom,
    MemoryPercent,
    ProviderId,
    ResourceClass,
    Resources,
    Shape,
    debug_quoted,
)
from js_whole import WholeNodeConfig
from js_wire import DEFAULT_GRACE_MS, DEFAULT_HEARTBEAT_INTERVAL_MS, PROTOCOL_MAJOR, ValidationError, Welcome

from ._eq import opt_eq
from .config_shape import placement_shape

# How long the registry keeps a lost, unbooked host before it forgets it, when
# the operator says nothing: one day.
comptime DEFAULT_LOST_RETENTION_MS: UInt64 = 86_400_000

# The shortest retention a pool may set: one minute.
comptime MIN_LOST_RETENTION_MS: UInt64 = 60_000

# The longest retention a pool may set: thirty days.
comptime MAX_LOST_RETENTION_MS: UInt64 = 30 * 86_400_000

comptime _LOST_RETENTION: UInt8 = 0
comptime _WHOLE_NODE_CLASS: UInt8 = 1
comptime _WHOLE_ZERO: UInt8 = 2
comptime _POOL_NAMED_TWICE: UInt8 = 3
comptime _DEDICATED_KEEP: UInt8 = 4
comptime _WHOLE_CEILING: UInt8 = 5
comptime _WHOLE_ABOVE_MACHINES: UInt8 = 6
comptime _QUOTA_WITHOUT_DISK: UInt8 = 7
comptime _SHARE_CLASS: UInt8 = 8


struct ConfigError(Copyable, Movable, Equatable, Writable):
    """Why a pool's settings are refused."""

    var _tag: UInt8
    # The key of `WholeZero`, the pool name of `PoolNamedTwice`.
    var _text: String

    def __init__(out self, *, _tag: UInt8, var _text: String = String()):
        self._tag = _tag
        self._text = _text^

    @staticmethod
    def LostRetention() -> Self:
        """The lost-host retention is outside one minute to thirty days."""
        return Self(_tag=_LOST_RETENTION)

    @staticmethod
    def WholeNodeClass() -> Self:
        """The pool's class does not offer the whole-node lease."""
        return Self(_tag=_WHOLE_NODE_CLASS)

    @staticmethod
    def WholeZero(var key: String) -> Self:
        """The whole-node setting `key` is zero."""
        return Self(_tag=_WHOLE_ZERO, _text=key^)

    @staticmethod
    def PoolNamedTwice(var name: String) -> Self:
        """Two pools are named `name`."""
        return Self(_tag=_POOL_NAMED_TWICE, _text=name^)

    @staticmethod
    def DedicatedKeep() -> Self:
        """A dedicated pool keeps hosts for ordinary work."""
        return Self(_tag=_DEDICATED_KEEP)

    @staticmethod
    def WholeCeiling() -> Self:
        """The whole-node ceiling and the ordinary keep together exceed
        `max_machines`."""
        return Self(_tag=_WHOLE_CEILING)

    @staticmethod
    def WholeAboveMachines() -> Self:
        """The whole-node ceiling exceeds `max_machines`."""
        return Self(_tag=_WHOLE_ABOVE_MACHINES)

    @staticmethod
    def QuotaWithoutDisk() -> Self:
        """The pool names scratch-quota and books no disk."""
        return Self(_tag=_QUOTA_WITHOUT_DISK)

    @staticmethod
    def ShareClass() -> Self:
        """The share class is not a class that books part of a host, other
        than the pool's."""
        return Self(_tag=_SHARE_CLASS)

    def is_whole_zero(self) -> Bool:
        """Whether this is `WholeZero`."""
        return self._tag == _WHOLE_ZERO

    def key(self) -> String:
        """The key `WholeZero` names, or the name `PoolNamedTwice` names; empty
        for any other."""
        return self._text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._tag == other._tag and self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the error's sentence."""
        var tag = self._tag
        if tag == _LOST_RETENTION:
            writer.write("the lost-host retention must be between one minute and thirty days")
        elif tag == _WHOLE_NODE_CLASS:
            writer.write("whole-node settings need a class that offers the whole-node lease")
        elif tag == _WHOLE_ZERO:
            writer.write(self._text, " must be at least 1")
        elif tag == _POOL_NAMED_TWICE:
            writer.write("two pools are named ", debug_quoted(self._text), ": a hello could not say which it joins")
        elif tag == _DEDICATED_KEEP:
            writer.write("keep_for_ordinary is for mixed pools; a dedicated pool keeps none")
        elif tag == _WHOLE_CEILING:
            writer.write("max_whole_node plus keep_for_ordinary must not exceed max_machines")
        elif tag == _WHOLE_ABOVE_MACHINES:
            writer.write("max_whole_node must not exceed max_machines")
        elif tag == _QUOTA_WITHOUT_DISK:
            writer.write("a pool that names scratch-quota must set a disk_bytes above zero")
        else:
            writer.write("must name a class that books part of a host, other than the pool's class")


def _sat_add(a: UInt64, b: UInt64) -> UInt64:
    if b > UInt64.MAX - a:
        return UInt64.MAX
    return a + b


struct PoolConfig(Copyable, Movable, Equatable):
    """The settings of one pool: what it promises and books, how many hosts it
    holds, its timing and the choices that shape a host's row."""

    var _name: ProviderId
    var _class: ResourceClass
    # What the pool promises of each host: its floor.
    var _shape: Shape
    # What the pool books of a host with no claim: the shape, cut to the
    # memory percent (all of the memory with `booking_whole_memory`).
    var _booked: Shape
    # The shape the listing shows: booked, but with the memory cut even with
    # `booking_whole_memory`.
    var _fit: Shape
    var _memory_percent: MemoryPercent
    var _whole_memory: Bool
    var _max_machines: Optional[Int]
    var _heartbeat_interval_ms: UInt64
    var _grace_ms: UInt64
    var _lost_retention_ms: UInt64
    var _whole_node: Optional[WholeNodeConfig]
    var _exec: Optional[ExecMode]
    var _share_class: Optional[ResourceClass]
    var _by_hello: Bool

    @staticmethod
    def new(var name: ProviderId, var class_: ResourceClass, var shape: Shape, max_machines: Int) -> Self:
        """A pool of up to `max_machines` hosts: `name`, `class_`, and
        `shape` as the floor and the booking of each host."""
        return Self._built(name^, class_^, shape^, Optional[Int](max_machines))

    @staticmethod
    def uncapped(var name: ProviderId, var class_: ResourceClass, var shape: Shape) -> Self:
        """A pool with no limit on its hosts."""
        return Self._built(name^, class_^, shape^, Optional[Int]())

    @staticmethod
    def _built(
        var name: ProviderId,
        var class_: ResourceClass,
        var shape: Shape,
        max_machines: Optional[Int],
    ) -> Self:
        return Self(
            _name=name^,
            _class=class_^,
            _booked=shape.copy(),
            _fit=shape.copy(),
            _shape=shape^,
            _memory_percent=MemoryPercent.FULL,
            _whole_memory=False,
            _max_machines=max_machines,
            _heartbeat_interval_ms=UInt64(DEFAULT_HEARTBEAT_INTERVAL_MS),
            _grace_ms=UInt64(DEFAULT_GRACE_MS),
            _lost_retention_ms=DEFAULT_LOST_RETENTION_MS,
            _whole_node=Optional[WholeNodeConfig](),
            _exec=Optional[ExecMode](),
            _share_class=Optional[ResourceClass](),
            _by_hello=False,
        )

    def __init__(
        out self,
        *,
        var _name: ProviderId,
        var _class: ResourceClass,
        var _shape: Shape,
        var _booked: Shape,
        var _fit: Shape,
        _memory_percent: MemoryPercent,
        _whole_memory: Bool,
        _max_machines: Optional[Int],
        _heartbeat_interval_ms: UInt64,
        _grace_ms: UInt64,
        _lost_retention_ms: UInt64,
        var _whole_node: Optional[WholeNodeConfig],
        _exec: Optional[ExecMode],
        var _share_class: Optional[ResourceClass],
        _by_hello: Bool,
    ):
        self._name = _name^
        self._class = _class^
        self._shape = _shape^
        self._booked = _booked^
        self._fit = _fit^
        self._memory_percent = _memory_percent
        self._whole_memory = _whole_memory
        self._max_machines = _max_machines
        self._heartbeat_interval_ms = _heartbeat_interval_ms
        self._grace_ms = _grace_ms
        self._lost_retention_ms = _lost_retention_ms
        self._whole_node = _whole_node^
        self._exec = _exec
        self._share_class = _share_class^
        self._by_hello = _by_hello

    def checked(var self) raises ConfigError -> Self:
        """This pool, unless it names scratch-quota and books no disk."""
        var quota = self._shape.capabilities().contains(String(SCRATCH_QUOTA))
        if quota and self._shape.resources().disk_bytes() == 0:
            raise ConfigError.QuotaWithoutDisk()
        return self^

    def with_timing(var self, heartbeat_interval_ms: UInt64, grace_ms: UInt64) raises ValidationError -> Self:
        """This pool with the heartbeat interval and the grace, checked by the
        wire's welcome rules, which an agent applies to the welcome it gets."""
        var probe = Welcome(
            PROTOCOL_MAJOR,
            0,
            heartbeat_interval_ms,
            grace_ms,
            self._name.as_str(),
            String("probe"),
            False,
            Optional[UInt64](),
        )
        probe.validate()
        self._heartbeat_interval_ms = heartbeat_interval_ms
        self._grace_ms = grace_ms
        return self^

    def with_lost_retention(var self, retention_ms: UInt64) raises ConfigError -> Self:
        """This pool with the lost-host retention, one minute to thirty days
        (`MIN_LOST_RETENTION_MS` to `MAX_LOST_RETENTION_MS`)."""
        if retention_ms < MIN_LOST_RETENTION_MS or retention_ms > MAX_LOST_RETENTION_MS:
            raise ConfigError.LostRetention()
        self._lost_retention_ms = retention_ms
        return self^

    def with_exec(var self, exec: ExecMode) -> Self:
        """This pool requiring the execution mode `exec` of its hosts."""
        self._exec = Optional[ExecMode](exec)
        self.rebook()
        return self^

    def with_memory_percent(var self, percent: MemoryPercent) -> Self:
        """This pool booking `percent` of each host's memory."""
        self._memory_percent = percent
        self.rebook()
        return self^

    def booking_whole_memory(var self) -> Self:
        """This pool booking all of each host's memory, while the listing
        keeps the cut to the memory percent."""
        self._whole_memory = True
        self.rebook()
        return self^

    def placing_by_hello(var self) -> Self:
        """This pool placing a host by what its hello reports beyond the
        reported keys."""
        self._by_hello = True
        return self^

    def places_by_hello(self) -> Bool:
        """Whether the pool places a host by what its hello reports."""
        return self._by_hello

    def rebook(mut self):
        """Works out the booked and the listed shape from the pool's shape,
        memory percent, execution mode and the choice to book whole memory."""
        var capabilities = self._shape.capabilities()
        if self._exec:
            if not capabilities.contains(String(EXEC_KEY)):
                _ = capabilities.insert(String(EXEC_KEY), self._exec.value().name())
        var resources = self._shape.resources()
        var cut = resources.with_memory_percent(self._memory_percent)
        var percent = self._memory_percent
        if self._whole_memory:
            percent = MemoryPercent.FULL
        var booked = resources.with_memory_percent(percent)
        self._fit = Shape.new(cut^, capabilities.copy())
        self._booked = Shape.new(booked^, capabilities^)

    def memory_percent(self) -> MemoryPercent:
        """The percent of each host's memory the pool books."""
        return self._memory_percent

    def memory_headroom(self) -> MemoryHeadroom:
        """The pool's memory and the percent of it that is booked."""
        var configured = self._shape.resources().memory_bytes()
        return MemoryHeadroom.new(configured, self._memory_percent)

    def headroom_of(self, claim: Optional[Shape]) -> MemoryHeadroom:
        """The memory headroom of a host whose claim is `claim`: the memory it
        reports (the pool's when it claims none) and the memory percent."""
        var configured = self._shape.resources().memory_bytes()
        var reported = configured
        if claim:
            reported = claim.value().resources().memory_bytes()
        return MemoryHeadroom.new(reported, self._memory_percent)

    def booked_from(self, base: Resources, claim: Optional[Shape], percent: MemoryPercent) -> Resources:
        """What a host is booked: `base` when it claims nothing, else its
        claim's resources with the memory cut to `percent`; the GPUs are
        dropped when the pool names an execution mode and the host does not
        report a working GPU toolkit."""
        if not claim:
            return base.copy()
        var reported = claim.value().resources().with_memory_percent(percent)
        var toolkit = claim.value().capabilities().get(String(GPU_TOOLKIT))
        var serves_gpus = not self._exec
        if Bool(toolkit) and toolkit.value() == String(FLAG_SET):
            serves_gpus = True
        if serves_gpus:
            return reported^
        return reported.without_gpus()

    def book_percent(self) -> MemoryPercent:
        """The percent of a host's memory the pool books."""
        if self._whole_memory:
            return MemoryPercent.FULL
        return self._memory_percent

    def exec(self) -> Optional[ExecMode]:
        """The execution mode the pool requires of its hosts."""
        return self._exec

    def with_whole_node(var self, whole: WholeNodeConfig) raises ConfigError -> Self:
        """This pool with the whole-node settings `whole`, refused when the
        class does not offer the whole-node lease, a setting is zero, a
        dedicated pool keeps hosts for ordinary work, or the ceilings exceed
        `max_machines`."""
        var admission = self._class.admission()
        var mixed = False
        if admission.is_whole():
            mixed = False
        elif admission.is_book():
            mixed = True
        else:
            raise ConfigError.WholeNodeClass()
        var zero = whole.zero_key()
        if zero:
            raise ConfigError.WholeZero(zero.value())
        if not mixed and whole.keep_for_ordinary > 0:
            raise ConfigError.DedicatedKeep()
        if Bool(self._max_machines) and Bool(whole.max_whole_node):
            var machines = UInt64(self._max_machines.value())
            var most = whole.max_whole_node.value()
            var asked = most
            if mixed:
                asked = _sat_add(most, whole.keep_for_ordinary)
            if asked > machines:
                if mixed:
                    raise ConfigError.WholeCeiling()
                raise ConfigError.WholeAboveMachines()
        self._whole_node = Optional[WholeNodeConfig](whole.copy())
        return self^

    def with_share_class(var self, class_: ResourceClass) raises ConfigError -> Self:
        """This pool with a second class that shares a host with its own: it
        books part of a host and is not the pool's class."""
        var books_part = class_.admission().is_book()
        if not books_part or class_.id() == self._class.id():
            raise ConfigError.ShareClass()
        self._share_class = Optional[ResourceClass](class_.copy())
        return self^

    def share_class(self) -> Optional[ResourceClass]:
        """The share class, when the pool has one."""
        return self._share_class.copy()

    def whole_node(self) -> Optional[WholeNodeConfig]:
        """The whole-node settings, when the pool has them."""
        return self._whole_node.copy()

    def whole_surplus(self) -> Int:
        """How many hosts the pool may hold beyond its whole-node ceiling."""
        var most = Optional[UInt64]()
        if self._whole_node:
            most = self._whole_node.value().max_whole_node
        if Bool(most) and Bool(self._max_machines):
            var machines = self._max_machines.value()
            var m = most.value()
            if UInt64(machines) <= m:
                return 0
            return machines - Int(m)
        return 0

    def name(self) -> ProviderId:
        """The pool's name."""
        return self._name.copy()

    def shape(self) -> Shape:
        """The shape the pool promises of each host."""
        return self._shape.copy()

    def class_(self) -> ResourceClass:
        """The pool's resource class."""
        return self._class.copy()

    def fit_of(self, claim: Optional[Shape]) -> Shape:
        """The shape the listing shows for a host whose claim is `claim`."""
        var resources = self.booked_from(self._fit.resources(), claim, self._memory_percent)
        return Shape.new(resources^, self._fit.capabilities())

    def row_shape(self, booked: Shape, claim: Optional[Shape]) -> Shape:
        """The shape a host is placed on, given the `booked` shape of its row
        and its claim."""
        var resources = self.booked_from(booked.resources(), claim, self._memory_percent)
        var shaped = Shape.new(resources^, booked.capabilities())
        return placement_shape(shaped^, claim, self._by_hello)

    def list_in(self, mut book: HostBook, var host: HostId):
        """Lists `host` in `book` with the pool's booked shape, as a host with
        no claim."""
        book.insert_host_with(host^, self._booked.copy(), self.memory_headroom())

    def list_claimed(self, mut book: HostBook, host: HostId, claim: Optional[Shape]):
        """Lists `host` in `book` for its claim, in place of the listing it
        had."""
        var shape = self.told_shape(claim)
        _ = book.remove_free(host)
        book.insert_host_with(host.copy(), shape^, self.headroom_of(claim))

    def told_shape(self, claim: Optional[Shape]) -> Shape:
        """The shape a host with `claim` is listed with, and the placer told."""
        var resources = self.booked_from(self._booked.resources(), claim, self.book_percent())
        var booked = Shape.new(resources^, self._booked.capabilities())
        return placement_shape(booked^, claim, self._by_hello)

    def max_machines(self) -> Optional[Int]:
        """The most hosts the pool holds, or none."""
        return self._max_machines

    def heartbeat_interval_ms(self) -> UInt64:
        """How often the pool's hosts heartbeat, in milliseconds."""
        return self._heartbeat_interval_ms

    def grace_ms(self) -> UInt64:
        """How long the pool waits in silence before a host is lost, in
        milliseconds."""
        return self._grace_ms

    def lost_retention_ms(self) -> UInt64:
        """How long the pool keeps a lost, unbooked host, in milliseconds."""
        return self._lost_retention_ms

    def __eq__(self, other: Self) -> Bool:
        return (
            self._name == other._name
            and self._class == other._class
            and self._shape == other._shape
            and self._booked == other._booked
            and self._fit == other._fit
            and self._memory_percent == other._memory_percent
            and self._whole_memory == other._whole_memory
            and opt_eq(self._max_machines, other._max_machines)
            and self._heartbeat_interval_ms == other._heartbeat_interval_ms
            and self._grace_ms == other._grace_ms
            and self._lost_retention_ms == other._lost_retention_ms
            and opt_eq(self._whole_node, other._whole_node)
            and opt_eq(self._exec, other._exec)
            and opt_eq(self._share_class, other._share_class)
            and self._by_hello == other._by_hello
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
