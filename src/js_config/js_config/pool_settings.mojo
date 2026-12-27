# =============================================================================
# pool_settings.mojo: what a pool of self-registering hosts is, as plain data,
# and the checks the registry's own types make of it.
#
# The port of `js_registry::PoolConfig` (crates/js-registry/src/config.rs), of
# `js_whole::WholeNodeConfig` (crates/js-whole/src/config.rs), of the wire's
# `Welcome::validate` (crates/js-agent-wire/src/hello.rs) as `with_timing`
# runs it, and of the helpers of crates/js-lease-server/src/agent_pool.rs the
# pool file and the joined pool share (`capabilities_fit`, `share_class`,
# `shipped_class`, `MAX_MACHINES`), until js_registry itself is ported. Each
# check that can refuse raises a `BadValue` whose reason is the Rust error's
# text; the caller names the flag or key.
# =============================================================================

from js_types import (
    Admission,
    ClassId,
    Dims,
    ExecMode,
    MemoryPercent,
    ProviderId,
    ResourceClass,
    Shape,
    TextMap,
)

from js_config.refusal import BadValue
from js_config.text import quoted

# --- the caps of the wire (crates/js-agent-wire/src/limits.rs) --------------

comptime MAX_MACHINES = UInt64(1) << 18
"""The most machines a pool may allow: the count at which the sums of the
wire's CPU and memory caps over all hosts still fit a `u64`."""

comptime MAX_CPU_MILLIS = UInt64(1) << 32
"""Most thousandths of a core a host or job may name."""

comptime MAX_MEMORY_BYTES = UInt64(1) << 45
"""Most bytes of memory a host or job may name (32 TiB)."""

comptime MAX_GPUS = UInt64(256)
"""Most GPUs one host may report."""

comptime MAX_DISK_BYTES = (UInt64(1) << 46) - 1
"""Most bytes of scratch disk a host or job may name: one byte short of 64
TiB."""

comptime MAX_CAPABILITIES = 64
"""Most capabilities a hello may report."""

comptime MAX_CAPABILITY_KEY_LEN = 64
"""Longest capability key, in bytes."""

comptime MAX_CAPABILITY_VALUE_LEN = 128
"""Longest capability value, in bytes, except `bundle` and `egress-ports`."""

comptime MAX_BUNDLE_CAPABILITY_VALUE_LEN = 16 * 72 - 1
"""Longest value of the capability `bundle`, in bytes."""

comptime MAX_EGRESS_PORTS_CAPABILITY_VALUE_LEN = 16 * 12 - 1
"""Longest value of the capability `egress-ports`, in bytes."""

comptime MIN_HEARTBEAT_INTERVAL_MS = UInt64(250)
"""Shortest heartbeat interval a welcome may set, in milliseconds."""

comptime MAX_HEARTBEAT_INTERVAL_MS = UInt64(3600000)
"""Longest heartbeat interval a welcome may set, in milliseconds (one hour)."""

comptime MAX_GRACE_MS = UInt64(86400000)
"""Longest grace a welcome may set, in milliseconds (one day)."""

comptime MAX_ID_LEN = 128
"""Longest id the wire takes, in bytes."""

comptime DEFAULT_HEARTBEAT_INTERVAL_MS = UInt64(5000)
"""The heartbeat interval a pool asks of its hosts unless told otherwise."""

comptime DEFAULT_GRACE_MS = UInt64(15000)
"""The silence after which a host is lost unless told otherwise."""

# --- the registry's pool defaults (crates/js-registry/src/config.rs) --------

comptime DEFAULT_LOST_RETENTION_MS = UInt64(86400000)
"""How long a lost host that holds no booking is kept: one day."""

comptime MIN_LOST_RETENTION_MS = UInt64(60000)
"""The shortest lost-host retention a pool accepts: one minute."""

comptime MAX_LOST_RETENTION_MS = UInt64(30) * 86400000
"""The longest lost-host retention a pool accepts: thirty days."""

comptime CAPABILITIES_TOO_LONG = "capabilities hold more or longer entries than the wire allows"
"""The reason `capabilities_fit` stands for when it is false."""

comptime SCRATCH_QUOTA_KEY = "scratch-quota"
"""The capability that says a host holds each run to a disk quota."""

comptime QUOTA_WITHOUT_DISK = "a pool that names scratch-quota must set a disk_bytes above zero"
"""Why a pool of a disk quota and no disk is refused."""

comptime LOST_RETENTION_RANGE = "the lost-host retention must be between one minute and thirty days"
"""Why a lost-host retention outside its range is refused."""

comptime WHOLE_NODE_CLASS = "whole-node settings need a class that offers the whole-node lease"
"""Why whole-node settings on a class that books all, without the whole-node
lease, are refused."""

comptime DEDICATED_KEEP = "keep_for_ordinary is for mixed pools; a dedicated pool keeps none"
"""Why a dedicated pool that keeps a host for ordinary work is refused."""

comptime WHOLE_CEILING = "max_whole_node plus keep_for_ordinary must not exceed max_machines"
"""Why a mixed pool whose whole-node hosts and floor exceed its size is
refused."""

comptime WHOLE_ABOVE_MACHINES = "max_whole_node must not exceed max_machines"
"""Why a dedicated pool that allows more whole hosts than machines is
refused."""

comptime SHARE_CLASS_MUST = "must name a class that books part of a host, other than the pool's class"
"""Why a share class that books whole hosts, or is the pool's own, is refused."""

# --- the whole-node defaults (crates/js-whole/src/config.rs) ----------------

comptime DEFAULT_RESERVE_BACKOFF_MS = UInt64(300000)
"""How long a host stays excluded for a request after a failed prepare: five
minutes."""

comptime DEFAULT_PREPARE_TIMEOUT_MS = UInt64(600000)
"""The default time a lease may take to become ready: ten minutes."""

comptime DEFAULT_REGAIN_GRACE_MS = UInt64(15000)
"""The default time after a boot in which an unclaimed reservation record is
kept: the wire's heartbeat grace."""


@fieldwise_init
struct WholeNode(Copyable, Movable, Equatable):
    """What an operator decides about the whole-node class of one pool. Times
    are milliseconds. A value is checked when it is put on a pool
    (`PoolSettings.with_whole_node`)."""

    var max_whole_node: Optional[UInt64]
    """Most hosts whole (reserved plus held) at once; none sets no count of its
    own: every capable host of the pool may be whole, as many as are counted
    when a whole-node request is decided."""
    var max_draining: UInt64
    """Most hosts reserved and not yet held at once."""
    var max_whole_node_per_consumer: Optional[UInt64]
    """Most hosts one consumer has whole at once; none is `max_whole_node`."""
    var keep_for_ordinary: UInt64
    """Fewest hosts of a mixed pool left neither reserved nor held."""
    var allow_last_capable: Bool
    """Whether a reservation may start on the last capable host of an older
    ordinary request."""
    var drain_after_ms: UInt64
    """Deprecated and ignored; still parsed so existing pool files load."""
    var drain_deadline_ms: Optional[UInt64]
    """When a reservation's host is expected to be drained at the latest;
    none is the request's wall limit at use time."""
    var reserve_backoff_ms: UInt64
    """How long a host stays excluded for a request after a failed prepare."""
    var max_reserve_attempts: UInt32
    """Deprecated and ignored; still parsed and checked (not zero)."""
    var prepare_timeout_ms: UInt64
    """The time a lease may take to become ready, counted from its commit."""
    var max_replace: UInt32
    """Prepare failures after which a request fails `exclusive-not-ready`."""
    var regain_grace_ms: UInt64
    """How long after a boot an unclaimed reservation record is kept."""

    @staticmethod
    def dedicated(max_machines: Optional[UInt64]) -> WholeNode:
        """The defaults of a dedicated pool of `max_machines` hosts: every
        host may be whole, none is kept for ordinary work. A pool with no
        machine cap (none) sets no `max_whole_node`, so the hosts that joined
        it bound its whole hosts."""
        return WholeNode._with_ceiling(max_machines, 0)

    @staticmethod
    def mixed(max_whole_node: UInt64) -> WholeNode:
        """The defaults of a mixed pool that gives up to `max_whole_node`
        hosts, keeping one for ordinary work."""
        return WholeNode._with_ceiling(Optional[UInt64](max_whole_node), 1)

    @staticmethod
    def _with_ceiling(
        max_whole_node: Optional[UInt64], keep_for_ordinary: UInt64
    ) -> WholeNode:
        return WholeNode(
            max_whole_node=max_whole_node.copy(),
            max_draining=1,
            max_whole_node_per_consumer=Optional[UInt64](),
            keep_for_ordinary=keep_for_ordinary,
            allow_last_capable=False,
            drain_after_ms=0,
            drain_deadline_ms=Optional[UInt64](),
            reserve_backoff_ms=DEFAULT_RESERVE_BACKOFF_MS,
            max_reserve_attempts=2,
            prepare_timeout_ms=DEFAULT_PREPARE_TIMEOUT_MS,
            max_replace=3,
            regain_grace_ms=DEFAULT_REGAIN_GRACE_MS,
        )

    def drain_deadline(self, max_wall_ms: UInt64) -> UInt64:
        """The reservation deadline for a request whose wall limit is
        `max_wall_ms`: `drain_deadline_ms` when set, else `max_wall_ms`."""
        if self.drain_deadline_ms:
            return self.drain_deadline_ms.value()
        return max_wall_ms

    def per_consumer_limit(self) -> Optional[UInt64]:
        """The most hosts one consumer may have whole at once:
        `max_whole_node_per_consumer`, else `max_whole_node`; none when
        neither is set (every capable host)."""
        if self.max_whole_node_per_consumer:
            return self.max_whole_node_per_consumer.copy()
        return self.max_whole_node.copy()

    def zero_key(self) -> Optional[String]:
        """The first setting that is zero where zero is meaningless, by key
        name, in the order the registry checks them. A count that is not set
        is not zero."""
        if self.max_whole_node and self.max_whole_node.value() == 0:
            return Optional[String](String("max_whole_node"))
        if self.max_draining == 0:
            return Optional[String](String("max_draining"))
        var per_consumer = self.per_consumer_limit()
        if per_consumer and per_consumer.value() == 0:
            return Optional[String](String("max_whole_node_per_consumer"))
        if self.max_reserve_attempts == 0:
            return Optional[String](String("max_reserve_attempts"))
        if self.max_replace == 0:
            return Optional[String](String("max_replace"))
        if self.reserve_backoff_ms == 0:
            return Optional[String](String("reserve_backoff"))
        if self.prepare_timeout_ms == 0:
            return Optional[String](String("prepare_timeout"))
        if self.regain_grace_ms == 0:
            return Optional[String](String("regain_grace"))
        if self.drain_deadline(1) == 0:
            return Optional[String](String("drain_deadline"))
        return Optional[String]()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.max_whole_node == other.max_whole_node
            and self.max_draining == other.max_draining
            and self.max_whole_node_per_consumer == other.max_whole_node_per_consumer
            and self.keep_for_ordinary == other.keep_for_ordinary
            and self.allow_last_capable == other.allow_last_capable
            and self.drain_after_ms == other.drain_after_ms
            and self.drain_deadline_ms == other.drain_deadline_ms
            and self.reserve_backoff_ms == other.reserve_backoff_ms
            and self.max_reserve_attempts == other.max_reserve_attempts
            and self.prepare_timeout_ms == other.prepare_timeout_ms
            and self.max_replace == other.max_replace
            and self.regain_grace_ms == other.regain_grace_ms
        )


def _refuse(reason: String) -> BadValue:
    return BadValue(reason.copy())


@fieldwise_init
struct PoolSettings(Copyable, Movable):
    """What an operator decides about a pool of self-registering hosts: the
    port of `js_registry::PoolConfig`. Each `with_*` and `checked` returns the
    pool changed, or raises the registry's refusal."""

    var name: ProviderId
    """The pool's name: what a hello names to join it."""
    var class_: ResourceClass
    """The class of the pool's hosts."""
    var shape: Shape
    """What the pool books of a host that has reported nothing, and the
    capabilities every hello is held to."""
    var max_machines: Optional[UInt64]
    """The most hosts the pool holds; none for a pool with no cap."""
    var memory_percent: MemoryPercent
    """The percent of each host's memory the pool books."""
    var heartbeat_interval_ms: UInt64
    """The heartbeat interval the pool asks of its hosts."""
    var grace_ms: UInt64
    """The silence after which a host is lost."""
    var lost_retention_ms: UInt64
    """How long a lost host that holds no booking is kept."""
    var whole_node: Optional[WholeNode]
    """The whole-node settings, when the pool has them."""
    var exec: Optional[ExecMode]
    """The execution mode the pool's hosts must run jobs in."""
    var share_class: Optional[ResourceClass]
    """The class the pool's hosts are shared with."""
    var places_by_hello: Bool
    """Whether each host is placed by the capabilities its hello reported."""

    @staticmethod
    def new(
        name: ProviderId,
        class_: ResourceClass,
        shape: Shape,
        max_machines: Optional[UInt64],
    ) -> PoolSettings:
        """A pool called `name` of hosts of `class_` with the shape `shape`,
        that holds at most `max_machines` hosts (none: no cap). Timing starts
        at the wire defaults, the memory percent at 100 and a lost host is
        kept for a day."""
        return PoolSettings(
            name=name.copy(),
            class_=class_.copy(),
            shape=shape.copy(),
            max_machines=max_machines.copy(),
            memory_percent=MemoryPercent.FULL,
            heartbeat_interval_ms=DEFAULT_HEARTBEAT_INTERVAL_MS,
            grace_ms=DEFAULT_GRACE_MS,
            lost_retention_ms=DEFAULT_LOST_RETENTION_MS,
            whole_node=Optional[WholeNode](),
            exec=Optional[ExecMode](),
            share_class=Optional[ResourceClass](),
            places_by_hello=False,
        )

    def checked(self) raises BadValue -> PoolSettings:
        """The pool, or the refusal of a disk setting that says two things at
        once: a pool whose capabilities name `scratch-quota` must book a disk
        above zero."""
        var quota = self.shape.capabilities().contains(String(SCRATCH_QUOTA_KEY))
        if quota and self.shape.resources().disk_bytes() == 0:
            raise _refuse(String(QUOTA_WITHOUT_DISK))
        return self.copy()

    def with_timing(
        self, heartbeat_interval_ms: UInt64, grace_ms: UInt64
    ) raises BadValue -> PoolSettings:
        """The pool asking hosts to heartbeat every `heartbeat_interval_ms`
        and treating one as lost after `grace_ms` of silence, refused by the
        wire's own rules for a welcome (`{field} {rule}`): the interval is 250
        ms to an hour, the grace 1 ms to a day and more than two intervals,
        and the pool's name is an id of the wire."""
        if (
            heartbeat_interval_ms < MIN_HEARTBEAT_INTERVAL_MS
            or heartbeat_interval_ms > MAX_HEARTBEAT_INTERVAL_MS
        ):
            raise _refuse(String("heartbeat_interval_ms is outside its range"))
        if grace_ms < 1 or grace_ms > MAX_GRACE_MS:
            raise _refuse(String("grace_ms is outside its range"))
        if grace_ms <= heartbeat_interval_ms * 2:
            raise _refuse(String("grace_ms contradicts another field"))
        var text = self.name.as_str()
        var bytes = text.as_bytes()
        if len(bytes) == 0:
            raise _refuse(String("pool must not be empty"))
        if len(bytes) > MAX_ID_LEN:
            raise _refuse(String("pool is longer than the cap"))
        if not _alphanumeric(bytes[0]):
            raise _refuse(String("pool holds a character that is not allowed"))
        var out = self.copy()
        out.heartbeat_interval_ms = heartbeat_interval_ms
        out.grace_ms = grace_ms
        return out^

    def with_lost_retention(self, retention_ms: UInt64) raises BadValue -> PoolSettings:
        """The pool keeping a lost host that holds no booking for
        `retention_ms`: refused outside one minute to thirty days."""
        if retention_ms < MIN_LOST_RETENTION_MS or retention_ms > MAX_LOST_RETENTION_MS:
            raise _refuse(String(LOST_RETENTION_RANGE))
        var out = self.copy()
        out.lost_retention_ms = retention_ms
        return out^

    def with_exec(self, exec: ExecMode) -> PoolSettings:
        """The pool requiring the host contract of `exec`."""
        var out = self.copy()
        out.exec = Optional[ExecMode](exec)
        return out^

    def with_memory_percent(self, percent: MemoryPercent) -> PoolSettings:
        """The pool booking `percent` of the memory each host reports."""
        var out = self.copy()
        out.memory_percent = percent
        return out^

    def placing_by_hello(self) -> PoolSettings:
        """The pool whose hosts are each placed by the capabilities their
        hello reported (an elastic pool)."""
        var out = self.copy()
        out.places_by_hello = True
        return out^

    def with_whole_node(self, whole: WholeNode) raises BadValue -> PoolSettings:
        """The pool with the whole-node settings `whole`, checked against it,
        in the registry's order: its class must be `Whole` (a dedicated pool)
        or `Book` (a mixed one); every maximum, count and time that is set,
        except `drain_after_ms`, is at least 1; a dedicated pool keeps no host
        for ordinary work. Against a machine cap, when the pool has one and
        `max_whole_node` is set: a dedicated pool has `max_whole_node <=
        max_machines`, and a mixed pool `max_whole_node + keep_for_ordinary <=
        max_machines`. A pool with no machine cap has no count to check them
        against: the hosts that joined it bound its whole hosts."""
        var admission = self.class_.admission()
        var mixed = False
        if admission.is_whole():
            mixed = False
        elif admission.is_book():
            mixed = True
        else:
            raise _refuse(String(WHOLE_NODE_CLASS))
        var zero = whole.zero_key()
        if zero:
            raise _refuse(zero.value() + " must be at least 1")
        if not mixed and whole.keep_for_ordinary > 0:
            raise _refuse(String(DEDICATED_KEEP))
        if self.max_machines and whole.max_whole_node:
            var machines = self.max_machines.value()
            var asked = whole.max_whole_node.value()
            if mixed:
                var keep = whole.keep_for_ordinary
                asked = UInt64.MAX if asked > UInt64.MAX - keep else asked + keep
                if asked > machines:
                    raise _refuse(String(WHOLE_CEILING))
            elif asked > machines:
                raise _refuse(String(WHOLE_ABOVE_MACHINES))
        var out = self.copy()
        out.whole_node = Optional[WholeNode](whole.copy())
        return out^

    def with_share_class(self, class_: ResourceClass) raises BadValue -> PoolSettings:
        """The pool which also names `class_`, a class that books part of a
        host, beside its own; refused when `class_` books whole hosts or has
        the pool's own id."""
        var books_part = class_.admission().is_book()
        if not books_part or class_.id() == self.class_.id():
            raise _refuse(String(SHARE_CLASS_MUST))
        var out = self.copy()
        out.share_class = Optional[ResourceClass](class_.copy())
        return out^

    def whole_surplus(self) -> UInt64:
        """How many hosts of a dedicated pool can never be whole because
        `max_whole_node` is below `max_machines`. Zero for a pool without
        settings, without a machine cap, or whose settings set no
        `max_whole_node`."""
        if self.whole_node and self.max_machines:
            var most = self.whole_node.value().max_whole_node
            var machines = self.max_machines.value()
            if most and machines > most.value():
                return machines - most.value()
        return 0


def _alphanumeric(b: UInt8) -> Bool:
    return (
        (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))
        or (b >= UInt8(ord("a")) and b <= UInt8(ord("z")))
        or (b >= UInt8(ord("A")) and b <= UInt8(ord("Z")))
    )


def capability_value_max(key: String) -> Int:
    """The longest value, in bytes, the capability `key` may have: a held
    bundle list and a list of host ports are longer than the other
    capabilities."""
    if key == "bundle":
        return MAX_BUNDLE_CAPABILITY_VALUE_LEN
    if key == "egress-ports":
        return MAX_EGRESS_PORTS_CAPABILITY_VALUE_LEN
    return MAX_CAPABILITY_VALUE_LEN


def capabilities_fit(caps: TextMap) -> Bool:
    """Whether `caps` is something a hello could report: no more entries than
    the wire allows, and no key or value longer than it allows (the reason
    otherwise is `CAPABILITIES_TOO_LONG`)."""
    if len(caps) > MAX_CAPABILITIES:
        return False
    var keys = caps.keys()
    var values = caps.values()
    for i in range(len(keys)):
        if keys[i].byte_length() > MAX_CAPABILITY_KEY_LEN:
            return False
        if values[i].byte_length() > capability_value_max(keys[i]):
            return False
    return True


def shipped_class(id: ClassId) -> ResourceClass:
    """The class `id` names: a shipped class (`whole-node`, or `gpu-host`),
    else one that books a whole host and asks nothing of the request beyond
    what the pool's shape offers."""
    var whole = ResourceClass.whole_node()
    if whole.id() == id:
        return whole^
    var gpu = ResourceClass.gpu_host()
    if gpu.id() == id:
        return gpu^
    return ResourceClass.new(id.copy(), Admission.BookAll(), 0)


def share_class(name: String) raises BadValue -> ResourceClass:
    """The class a pool's `share_class` names: one that books part of a host,
    gated on no dimension beyond what the host's room holds. A shipped class
    is refused: `{name:?} is a shipped class that books a whole host`."""
    var id: ClassId
    try:
        id = ClassId.new(name)
    except e:
        raise _refuse(String(e))
    if id == ResourceClass.whole_node().id() or id == ResourceClass.gpu_host().id():
        raise _refuse(quoted(name) + " is a shipped class that books a whole host")
    return ResourceClass.new(id^, Admission.Book(Dims()), 0)
