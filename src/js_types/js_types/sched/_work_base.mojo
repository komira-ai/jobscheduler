# =============================================================================
# _work_base.mojo: the first half of `sched/work.mojo`: the ids of operations,
# waiters and workers, the work key, the request vector, fence policies, the
# failures of an attempt and the stored result reference.
#
# Internal to the package (its name starts with an underscore): `work.mojo`
# re-exports every public name of it, and nothing imports it but `work.mojo`.
# The port of the first part of `js_types::sched::work`
# (crates/js-types/src/sched/work.rs); the file is split so that each half
# stays under 1000 lines. `work.mojo`'s header says what the port does
# differently from Rust.
# =============================================================================

from std.hashlib import Hashable, Hasher


# The length of a `ResultRef`'s identity, in bytes.
comptime RESULT_REF_ID_LEN: Int = 32


def _sat_add(a: UInt64, b: UInt64) -> UInt64:
    """`a + b`, stopping at `UInt64.MAX`."""
    var sum = a + b
    if sum < a:
        return UInt64.MAX
    return sum


def _sat_sub(a: UInt64, b: UInt64) -> UInt64:
    """`a - b`, stopping at zero."""
    if a > b:
        return a - b
    return UInt64(0)


def _cmp_u64(a: UInt64, b: UInt64) -> Int:
    """-1, 0 or 1 as `a` is below, equal to or above `b`."""
    if a < b:
        return -1
    if a > b:
        return 1
    return 0


def _cmp_opt_u64(a: Optional[UInt64], b: Optional[UInt64]) -> Int:
    """-1, 0 or 1 as `a` is below, equal to or above `b`, `None` before any
    `Some`."""
    if not a and not b:
        return 0
    if not a:
        return -1
    if not b:
        return 1
    return _cmp_u64(a.value(), b.value())


def _same_text(a: Optional[String], b: Optional[String]) -> Bool:
    """Whether two optional texts are both absent or hold the same text."""
    if not a and not b:
        return True
    if not a or not b:
        return False
    return a.value() == b.value()


@fieldwise_init
struct OperationId(ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable):
    """One operation: one execution of an action that one or more waiters are
    attached to. Numbered by the scheduler in submission order. It writes as
    `op-<number>`."""

    var value: UInt64

    def __eq__(self, other: Self) -> Bool:
        return self.value == other.value

    def __lt__(self, other: Self) -> Bool:
        return self.value < other.value

    def __le__(self, other: Self) -> Bool:
        return self.value <= other.value

    def __gt__(self, other: Self) -> Bool:
        return self.value > other.value

    def __ge__(self, other: Self) -> Bool:
        return self.value >= other.value

    def write_to(self, mut writer: Some[Writer]):
        writer.write("op-", self.value)


@fieldwise_init
struct WaiterId(ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable):
    """One client call waiting on an operation (an `Execute` or
    `WaitExecution` stream). Numbered by the front; the scheduler only hands it
    back in `Answer`. It writes as Rust's `{:?}` does: `WaiterId(<number>)`."""

    var value: UInt64

    def __eq__(self, other: Self) -> Bool:
        return self.value == other.value

    def __lt__(self, other: Self) -> Bool:
        return self.value < other.value

    def __le__(self, other: Self) -> Bool:
        return self.value <= other.value

    def __gt__(self, other: Self) -> Bool:
        return self.value > other.value

    def __ge__(self, other: Self) -> Bool:
        return self.value >= other.value

    def write_to(self, mut writer: Some[Writer]):
        writer.write("WaiterId(", self.value, ")")


struct WorkerId(Copyable, Movable, Equatable, Comparable, Writable):
    """A worker node, by the name it registered with. It writes as its name."""

    var _v: String

    @staticmethod
    def new(name: String) -> Self:
        """The worker called `name`."""
        return Self(_v=name)

    def __init__(out self, *, _v: String):
        self._v = _v.copy()

    def as_str(self) -> String:
        """The worker's name."""
        return self._v.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def __le__(self, other: Self) -> Bool:
        return self._v <= other._v

    def __gt__(self, other: Self) -> Bool:
        return self._v > other._v

    def __ge__(self, other: Self) -> Bool:
        return self._v >= other._v

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._v)


struct WorkKey(Copyable, Movable, Equatable, Comparable):
    """What makes two executions the same work, as the scheduler sees it: a
    class and a dedup text, both opaque to it. In-flight dedup joins a second
    request to a running twin only when both match; the same dedup text under
    another class is different work, so it never joins.

    Both parts are plain text, so the scheduler, the control log and the
    durable rows that name work need nothing from the code that builds it. For
    a build the class is the build provider's instance name and the dedup text
    is its action digest's text form (`<lowercase hex>/<size>`).

    Keys compare class first, then dedup text, as text."""

    # What namespace the work is in: two keys of different classes are never
    # the same work.
    var class_: String
    # What identifies the work within its class.
    var dedup: String

    def __init__(out self, *, class_: String, dedup: String):
        self.class_ = class_.copy()
        self.dedup = dedup.copy()

    @staticmethod
    def new(class_: String, dedup: String) -> Self:
        """The key of the work `dedup` in `class`."""
        return Self(class_=class_, dedup=dedup)

    def __eq__(self, other: Self) -> Bool:
        return self.class_ == other.class_ and self.dedup == other.dedup

    def __lt__(self, other: Self) -> Bool:
        if self.class_ != other.class_:
            return self.class_ < other.class_
        return self.dedup < other.dedup

    def __le__(self, other: Self) -> Bool:
        return not other < self

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not self < other


@fieldwise_init
struct Resources(Copyable, Movable, Equatable, Comparable):
    """A request vector, or a node's capacity in the same units.

    GPUs are whole and exclusive: a request books whole GPUs, and a booked GPU
    is another lease's only once the lease holding it ends. VM slots are
    counted the same way: a node's `vms` is how many VMs may run on it at
    once, filled from its `vm.slots` report (one slot per VM the host runs at
    once), and a VM lease (the `vm` lease kind) books one of them together
    with its CPUs and memory. Scratch disk is booked the same way as GPUs: a
    request's `disk_bytes` is held from its grant until its lease ends, and a
    node takes a request only while its free disk holds it.

    Not the crate root's `Resources`: that one names its dimensions, this one
    has fixed axes. Ordered field by field in declaration order."""

    # CPU in thousandths of a core (1000 = one core).
    var cpu_millis: UInt64
    # Memory in bytes.
    var memory_bytes: UInt64
    # Whole GPUs.
    var gpus: UInt64
    # VM slots.
    var vms: UInt64
    # Scratch disk in bytes.
    var disk_bytes: UInt64
    # On a node's capacity: the most Action and VM leases it holds at once, or
    # empty for no cap. Each holds one, counted by the scheduler as the leases
    # on the node; a request carries none, and `fits` and the arithmetic below
    # leave it alone (they keep `self`'s).
    var leases: Optional[UInt64]

    @staticmethod
    def default() -> Self:
        """The all-zero vector with no lease cap."""
        return Self(
            cpu_millis=UInt64(0),
            memory_bytes=UInt64(0),
            gpus=UInt64(0),
            vms=UInt64(0),
            disk_bytes=UInt64(0),
            leases=Optional[UInt64](),
        )

    @staticmethod
    def new(cpu_millis: UInt64, memory_bytes: UInt64) -> Self:
        """A vector of `cpu_millis` thousandths of a core and `memory_bytes`
        bytes, and no GPU or VM slot."""
        return Self(
            cpu_millis=cpu_millis,
            memory_bytes=memory_bytes,
            gpus=UInt64(0),
            vms=UInt64(0),
            disk_bytes=UInt64(0),
            leases=Optional[UInt64](),
        )

    def with_lease_cap(self, leases: UInt64) -> Self:
        """`self` capping a node at `leases` concurrent Action leases."""
        var out = self.copy()
        out.leases = Optional[UInt64](leases)
        return out^

    def with_gpus(self, gpus: UInt64) -> Self:
        """`self` with `gpus` whole GPUs."""
        var out = self.copy()
        out.gpus = gpus
        return out^

    def with_disk_bytes(self, disk_bytes: UInt64) -> Self:
        """`self` with `disk_bytes` bytes of scratch disk."""
        var out = self.copy()
        out.disk_bytes = disk_bytes
        return out^

    def with_vms(self, vms: UInt64) -> Self:
        """`self` with `vms` VM slots."""
        var out = self.copy()
        out.vms = vms
        return out^

    def without_memory(self) -> Self:
        """`self` with no memory: the vector admission compares an action's
        request on, since an action's memory is the limit it first runs under,
        not a booking."""
        var out = self.copy()
        out.memory_bytes = UInt64(0)
        return out^

    def fits(self, request: Self) -> Bool:
        """Whether `request` fits in `self` on every axis."""
        return (
            request.cpu_millis <= self.cpu_millis
            and request.memory_bytes <= self.memory_bytes
            and request.gpus <= self.gpus
            and request.vms <= self.vms
            and request.disk_bytes <= self.disk_bytes
        )

    def saturating_add(self, other: Self) -> Self:
        """`self + other` on every axis, saturating."""
        return Self(
            cpu_millis=_sat_add(self.cpu_millis, other.cpu_millis),
            memory_bytes=_sat_add(self.memory_bytes, other.memory_bytes),
            gpus=_sat_add(self.gpus, other.gpus),
            vms=_sat_add(self.vms, other.vms),
            disk_bytes=_sat_add(self.disk_bytes, other.disk_bytes),
            leases=self.leases.copy(),
        )

    def saturating_sub(self, other: Self) -> Self:
        """`self - other` on every axis, saturating at zero."""
        return Self(
            cpu_millis=_sat_sub(self.cpu_millis, other.cpu_millis),
            memory_bytes=_sat_sub(self.memory_bytes, other.memory_bytes),
            gpus=_sat_sub(self.gpus, other.gpus),
            vms=_sat_sub(self.vms, other.vms),
            disk_bytes=_sat_sub(self.disk_bytes, other.disk_bytes),
            leases=self.leases.copy(),
        )

    def _cmp(self, other: Self) -> Int:
        """-1, 0 or 1 as `self` orders before, with or after `other`."""
        var c = _cmp_u64(self.cpu_millis, other.cpu_millis)
        if c != 0:
            return c
        c = _cmp_u64(self.memory_bytes, other.memory_bytes)
        if c != 0:
            return c
        c = _cmp_u64(self.gpus, other.gpus)
        if c != 0:
            return c
        c = _cmp_u64(self.vms, other.vms)
        if c != 0:
            return c
        c = _cmp_u64(self.disk_bytes, other.disk_bytes)
        if c != 0:
            return c
        return _cmp_opt_u64(self.leases, other.leases)

    def __eq__(self, other: Self) -> Bool:
        return self._cmp(other) == 0

    def __lt__(self, other: Self) -> Bool:
        return self._cmp(other) < 0

    def __le__(self, other: Self) -> Bool:
        return self._cmp(other) <= 0

    def __gt__(self, other: Self) -> Bool:
        return self._cmp(other) > 0

    def __ge__(self, other: Self) -> Bool:
        return self._cmp(other) >= 0


struct FencePolicy(ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable):
    """What a worker does with a lease when it loses touch with the scheduler.
    It writes as its variant name."""

    var _v: UInt8

    def __init__(out self, value: UInt8):
        self._v = value

    # Hermetic work: run to its timeout and keep the result. A duplicate run
    # after re-dispatch costs only compute.
    comptime RunOn = FencePolicy(UInt8(0))
    # Networked work: stop once the newest acknowledged heartbeat is older than
    # the self-fence time, so two copies never run at once.
    comptime SelfFence = FencePolicy(UInt8(1))

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def __le__(self, other: Self) -> Bool:
        return self._v <= other._v

    def __gt__(self, other: Self) -> Bool:
        return self._v > other._v

    def __ge__(self, other: Self) -> Bool:
        return self._v >= other._v

    def write_to(self, mut writer: Some[Writer]):
        if self._v == 0:
            writer.write("RunOn")
        else:
            writer.write("SelfFence")


struct LostWhy(ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable):
    """How the farm lost a lease's run. It writes the reason's plain words
    (Rust's `Display`)."""

    var _v: UInt8

    def __init__(out self, value: UInt8):
        self._v = value

    # The daemon restarted while the action ran: the restarted daemon killed
    # what was left of the run before it registered again, and its result is
    # gone.
    comptime DaemonRestarted = LostWhy(UInt8(0))
    # The node lost contact with the server and fenced (killed) the run: no
    # heartbeat was acknowledged within the self-fence time.
    comptime Fenced = LostWhy(UInt8(1))

    def _debug_name(self) -> StaticString:
        """The variant's name, as Rust's `{:?}` writes it."""
        if self._v == 0:
            return "DaemonRestarted"
        return "Fenced"

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def __le__(self, other: Self) -> Bool:
        return self._v <= other._v

    def __gt__(self, other: Self) -> Bool:
        return self._v > other._v

    def __ge__(self, other: Self) -> Bool:
        return self._v >= other._v

    def write_to(self, mut writer: Some[Writer]):
        if self._v == 0:
            writer.write("the daemon restarted while the action ran")
        else:
            writer.write("the node lost contact with the server and fenced the run")


# The tags of `Failure`, in declaration order.
comptime _F_TIMEOUT: UInt8 = 0
comptime _F_INFRA: UInt8 = 1
comptime _F_INVALID: UInt8 = 2
comptime _F_OUT_OF_MEMORY: UInt8 = 3
comptime _F_NODE_MEMORY_PRESSURE: UInt8 = 4
comptime _F_MISSING_INPUT: UInt8 = 5
comptime _F_LOST: UInt8 = 6


struct Failure(ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Hashable, Writable):
    """Why an attempt failed. It writes as its variant, as Rust's `{:?}`
    does (`Timeout`, `Lost(Fenced)`). `value` is the cause, meaningful only for
    `Lost`.

    Failures order as Rust's derived `Ord` orders them: by variant, in
    declaration order, then two `Lost` by their cause. Equal failures hash
    alike, so a failure can key a `Dict` or a `Set`."""

    var _tag: UInt8
    var value: LostWhy

    def __init__(out self, *, tag: UInt8, value: LostWhy):
        self._tag = tag
        self.value = value

    @staticmethod
    def Timeout() -> Self:
        """The action ran past its timeout."""
        return Self(tag=_F_TIMEOUT, value=LostWhy.DaemonRestarted)

    @staticmethod
    def Infra() -> Self:
        """The farm failed the action (a kernel OOM, a lost container), not
        the action itself. The scheduler runs it again, preferring another
        node, while its farm reruns last; an operation that finishes with it
        has used them up."""
        return Self(tag=_F_INFRA, value=LostWhy.DaemonRestarted)

    @staticmethod
    def Invalid() -> Self:
        """The action itself cannot run as written (an image named by tag, an
        output that is also an input): the client's error, answered
        INVALID_ARGUMENT. Running it elsewhere would fail the same way, so it
        is never retried and never cached."""
        return Self(tag=_F_INVALID, value=LostWhy.DaemonRestarted)

    @staticmethod
    def OutOfMemory() -> Self:
        """The lease was killed because the action passed its own memory
        limit. Reported by a worker, the scheduler requeues it with its memory
        booking doubled, up to the largest node that fits it. An operation
        that finishes with it was killed at that largest node: the action
        needs more memory than any node offers."""
        return Self(tag=_F_OUT_OF_MEMORY, value=LostWhy.DaemonRestarted)

    @staticmethod
    def NodeMemoryPressure() -> Self:
        """The node killed the lease for memory while the action was under its
        own limit (a node-wide out-of-memory kill, or the node's backstop): the
        busy node's fault, not the action's. The scheduler requeues it with
        the same booking while its farm reruns last; an operation that
        finishes with it has used them up."""
        return Self(tag=_F_NODE_MEMORY_PRESSURE, value=LostWhy.DaemonRestarted)

    @staticmethod
    def MissingInput() -> Self:
        """The worker could not fetch an input blob: the CAS no longer holds
        it (the front checked the inputs before the operation was queued, so
        it was lost since). The callers are answered FAILED_PRECONDITION with
        a `MISSING` violation per blob, so a client that re-uploads (Bazel)
        executes again. Not a farm fault: it is never rerun, never cached, and
        counts against no farm rerun budget."""
        return Self(tag=_F_MISSING_INPUT, value=LostWhy.DaemonRestarted)

    @staticmethod
    def Lost(why: LostWhy) -> Self:
        """The farm lost the run, and with it the result (`why` says how): not
        the action's failure. The scheduler runs it again, preferring another
        node, while its farm reruns last; an operation that finishes with it
        has used them up."""
        return Self(tag=_F_LOST, value=why)

    def is_timeout(self) -> Bool:
        """Whether this is `Timeout`."""
        return self._tag == _F_TIMEOUT

    def is_infra(self) -> Bool:
        """Whether this is `Infra`."""
        return self._tag == _F_INFRA

    def is_invalid(self) -> Bool:
        """Whether this is `Invalid`."""
        return self._tag == _F_INVALID

    def is_out_of_memory(self) -> Bool:
        """Whether this is `OutOfMemory`."""
        return self._tag == _F_OUT_OF_MEMORY

    def is_node_memory_pressure(self) -> Bool:
        """Whether this is `NodeMemoryPressure`."""
        return self._tag == _F_NODE_MEMORY_PRESSURE

    def is_missing_input(self) -> Bool:
        """Whether this is `MissingInput`."""
        return self._tag == _F_MISSING_INPUT

    def is_lost(self) -> Bool:
        """Whether this is `Lost`."""
        return self._tag == _F_LOST

    def _cmp(self, other: Self) -> Int:
        """-1, 0 or 1 as `self` orders before, with or after `other`: by
        variant, then a `Lost`'s cause."""
        if self._tag != other._tag:
            if self._tag < other._tag:
                return -1
            return 1
        if self._tag == _F_LOST:
            return _cmp_u64(UInt64(self.value._v), UInt64(other.value._v))
        return 0

    def __eq__(self, other: Self) -> Bool:
        return self._cmp(other) == 0

    def __lt__(self, other: Self) -> Bool:
        return self._cmp(other) < 0

    def __le__(self, other: Self) -> Bool:
        return self._cmp(other) <= 0

    def __gt__(self, other: Self) -> Bool:
        return self._cmp(other) > 0

    def __ge__(self, other: Self) -> Bool:
        return self._cmp(other) >= 0

    def __hash__[H: Hasher](self, mut hasher: H):
        """Hashes the variant, and a `Lost`'s cause: what `__eq__` reads."""
        var cause = UInt8(0)
        if self._tag == _F_LOST:
            cause = self.value._v
        var key: List[UInt8] = [self._tag, cause]
        hasher.update(Span(key))

    def write_to(self, mut writer: Some[Writer]):
        if self._tag == _F_TIMEOUT:
            writer.write("Timeout")
        elif self._tag == _F_INFRA:
            writer.write("Infra")
        elif self._tag == _F_INVALID:
            writer.write("Invalid")
        elif self._tag == _F_OUT_OF_MEMORY:
            writer.write("OutOfMemory")
        elif self._tag == _F_NODE_MEMORY_PRESSURE:
            writer.write("NodeMemoryPressure")
        elif self._tag == _F_MISSING_INPUT:
            writer.write("MissingInput")
        else:
            writer.write("Lost(", self.value._debug_name(), ")")


# The tags of `FarmFault`, in declaration order.
comptime _FF_NODE_MEMORY_PRESSURE: UInt8 = 0
comptime _FF_LOST: UInt8 = 1
comptime _FF_INFRA: UInt8 = 2


struct FarmFault(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Why a run ended as the farm's fault, counted against the operation's
    farm reruns (the scheduler core's farm rerun limit). It writes the fault's
    plain words (Rust's `Display`). `value` is the cause, meaningful only for
    `Lost`."""

    var _tag: UInt8
    var value: LostWhy

    def __init__(out self, *, tag: UInt8, value: LostWhy):
        self._tag = tag
        self.value = value

    @staticmethod
    def NodeMemoryPressure() -> Self:
        """The node killed it for memory below the action's own limit."""
        return Self(tag=_FF_NODE_MEMORY_PRESSURE, value=LostWhy.DaemonRestarted)

    @staticmethod
    def Lost(why: LostWhy) -> Self:
        """The farm lost it."""
        return Self(tag=_FF_LOST, value=why)

    @staticmethod
    def Infra() -> Self:
        """The farm could not run it (`Failure.Infra`): the daemon's driver
        failed before or around the action, not the action itself."""
        return Self(tag=_FF_INFRA, value=LostWhy.DaemonRestarted)

    def is_node_memory_pressure(self) -> Bool:
        """Whether this is `NodeMemoryPressure`."""
        return self._tag == _FF_NODE_MEMORY_PRESSURE

    def is_lost(self) -> Bool:
        """Whether this is `Lost`."""
        return self._tag == _FF_LOST

    def is_infra(self) -> Bool:
        """Whether this is `Infra`."""
        return self._tag == _FF_INFRA

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == _FF_LOST:
            return self.value == other.value
        return True

    def write_to(self, mut writer: Some[Writer]):
        if self._tag == _FF_NODE_MEMORY_PRESSURE:
            writer.write(
                "the node killed the action for memory while it was under its own"
                " limit (node memory pressure)"
            )
        elif self._tag == _FF_LOST:
            writer.write(self.value)
        else:
            writer.write("the farm could not run the action (infra failure)")


@fieldwise_init
struct FarmRun(Copyable, Movable, Equatable):
    """One run of an operation that ended as the farm's fault."""

    # The node it ran on.
    var worker: WorkerId
    # How it ended.
    var fault: FarmFault

    def __eq__(self, other: Self) -> Bool:
        return self.worker == other.worker and self.fault == other.fault


struct ResultRef(Copyable, Movable, Equatable, Comparable, Writable):
    """Where the result of a completed attempt is stored, as the scheduler
    sees it: a 32-byte identity and a size, which it keeps and hands on and
    never reads.

    For a build the identity is the hash of the stored `ActionResult` and the
    size its length in bytes: the provider's own digest type converts to and
    from a `ResultRef`, and the log codec writes a `ResultRef` through that
    conversion, so the bytes on the log and in the rows are those of the
    digest. Two refs order by identity, then size, as the digests do. It
    writes as Rust's `{:?}` does.

    Build one with `new`, which takes the identity as a `List` of any length.
    The keyword initializer takes it as a `SIMD[DType.uint8,
    RESULT_REF_ID_LEN]`, so no `ResultRef` can hold an identity of another
    length."""

    var _id: SIMD[DType.uint8, RESULT_REF_ID_LEN]
    var _size: UInt64

    def __init__(out self, *, _id: SIMD[DType.uint8, RESULT_REF_ID_LEN], _size: UInt64):
        self._id = _id
        self._size = _size

    @staticmethod
    def new(id: List[UInt8], size: UInt64) -> Self:
        """The reference to the `size` bytes stored under `id`. The identity
        is 32 bytes: the first 32 of `id`, with zero bytes after a shorter
        one."""
        var bytes = SIMD[DType.uint8, RESULT_REF_ID_LEN](0)
        for i in range(min(len(id), RESULT_REF_ID_LEN)):
            bytes[i] = id[i]
        return Self(_id=bytes, _size=size)

    def id(self) -> List[UInt8]:
        """The identity of what is stored: 32 bytes."""
        var out = List[UInt8](capacity=RESULT_REF_ID_LEN)
        for i in range(RESULT_REF_ID_LEN):
            out.append(self._id[i])
        return out^

    def size(self) -> UInt64:
        """The size of what is stored, in bytes."""
        return self._size

    def _cmp(self, other: Self) -> Int:
        """-1, 0 or 1 as `self` orders before, with or after `other`: by
        identity bytes, then by size."""
        for i in range(RESULT_REF_ID_LEN):
            if self._id[i] != other._id[i]:
                if self._id[i] < other._id[i]:
                    return -1
                return 1
        return _cmp_u64(self._size, other._size)

    def __eq__(self, other: Self) -> Bool:
        return self._cmp(other) == 0

    def __lt__(self, other: Self) -> Bool:
        return self._cmp(other) < 0

    def __le__(self, other: Self) -> Bool:
        return self._cmp(other) <= 0

    def __gt__(self, other: Self) -> Bool:
        return self._cmp(other) > 0

    def __ge__(self, other: Self) -> Bool:
        return self._cmp(other) >= 0

    def write_to(self, mut writer: Some[Writer]):
        writer.write("ResultRef { id: [")
        for i in range(RESULT_REF_ID_LEN):
            if i > 0:
                writer.write(", ")
            writer.write(self._id[i])
        writer.write("], size: ", self._size, " }")
