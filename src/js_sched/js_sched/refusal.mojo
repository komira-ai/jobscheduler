# =============================================================================
# refusal.mojo: why the load predicate refused a host a request, with the
# figures it compared.
#
# The port of crates/js-sched/src/refusal.rs. The predicate (`LoadConfig`)
# answers yes or no per host. Here a no carries its kind and the numbers behind
# it, so a caller can say why a host is not filled. The scheduler keeps the
# refusals of a round in a bounded buffer and counts them by kind in
# `LoadCounters`. The kind `RefusalKind.CpuCurve` is the caller's alone: the
# scheduler makes no CPU test on a worker whose CPU the caller judges. The same
# holds for `RefusalKind.MemoryCurve` on a worker whose memory the caller
# judges, and for `RefusalKind.BookedOpenFiles` on a host whose open files the
# caller books.
#
# The Rust enum `RefusalKind` is a unit enum struct with `comptime` members;
# `ALL` is `RefusalKind.all()`. Rust's `Refusal::new` is `Refusal.of`, as the
# field `new` keeps its Rust name and a Mojo struct cannot give a field and a
# method one name. `Refusal.of`, `Refusal.measured` and `RefusalLog`,
# crate-private in Rust, are public here: Mojo has no crate privacy.
# `MAX_KEPT` is `MAX_KEPT_REFUSALS`.
# =============================================================================

from js_types.sched import WorkerId


@fieldwise_init
struct RefusalKind(ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable):
    """Which inequality of the predicate refused. The kinds order by
    declaration."""

    var _v: UInt8

    # The CPU side of the load predicate: what the host is charged plus the
    # request's cores is above the capacity times the CPU slack.
    comptime Cpu = RefusalKind(_v=0)
    # The memory side of the load predicate: the memory counted on the host plus
    # the request's is above the capacity times the memory slack.
    comptime PredictedMemory = RefusalKind(_v=1)
    # The flat memory guard: the sum of the flat memory costs of every lease on
    # the host plus the request's is above the capacity times one plus the
    # guard's slack.
    comptime BookedMemory = RefusalKind(_v=2)
    # The cold cap: the cold leases admitted in this window reach the cap.
    comptime ColdCap = RefusalKind(_v=3)
    # The check of a host's CPU sum over time a caller makes on a worker whose
    # CPU it judges; the scheduler itself never makes it.
    comptime CpuCurve = RefusalKind(_v=4)
    # The caller's check of a host that books its jobs' open files (a Mac): the
    # open files its allocations are charged plus the request's charge is above
    # the host's open-file budget; the scheduler never makes it.
    comptime BookedOpenFiles = RefusalKind(_v=5)
    # The caller's check of a host whose memory it judges: the host's memory
    # over time, at the first point of the request's memory curve that does not
    # fit, plus the request's figure there is above the memory it can book; the
    # scheduler never makes it.
    comptime MemoryCurve = RefusalKind(_v=6)

    @staticmethod
    def all() -> List[Self]:
        """Every kind, in a fixed order."""
        var out = List[Self]()
        out.append(Self.Cpu)
        out.append(Self.PredictedMemory)
        out.append(Self.BookedMemory)
        out.append(Self.ColdCap)
        out.append(Self.CpuCurve)
        out.append(Self.BookedOpenFiles)
        out.append(Self.MemoryCurve)
        return out^

    def as_str(self) -> StaticString:
        """The kind's name as logs and metrics spell it."""
        if self == Self.Cpu:
            return "cpu"
        elif self == Self.PredictedMemory:
            return "predicted-memory"
        elif self == Self.BookedMemory:
            return "booked-memory"
        elif self == Self.ColdCap:
            return "cold-cap"
        elif self == Self.CpuCurve:
            return "cpu-curve"
        elif self == Self.BookedOpenFiles:
            return "booked-open-files"
        return "memory-curve"

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def __le__(self, other: Self) -> Bool:
        return self._v <= other._v

    def __gt__(self, other: Self) -> Bool:
        return self._v > other._v

    def __ge__(self, other: Self) -> Bool:
        return self._v >= other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the kind's name."""
        writer.write(self.as_str())


@fieldwise_init
struct CurveTerms(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """Where a `RefusalKind.CpuCurve` or `RefusalKind.MemoryCurve` refusal
    found a host's sum over the limit: at the first of the new job's points
    whose figure is above 0 and does not fit, the start of the step of the sum
    that is largest over the point. The refusal's `counted` is the sum there,
    its `new` the new job's figure at the point."""

    # How far ahead of now that step of the sum starts, in milliseconds: the
    # offset `s` of the sum that failed.
    var offset_ms: UInt64
    # What the readings added to the jobs' curves in the sum there, in
    # millicores for the CPU kind and in bytes for the memory kind: the host's
    # term and the jobs' own corrections, each faded to the offset; negative
    # where the readings show the host below its jobs' curves.
    var correction: Int128

    def __eq__(self, other: Self) -> Bool:
        return self.offset_ms == other.offset_ms and self.correction == other.correction

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Refusal(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """One refusal: the kind and the figures of the inequality that failed
    (`counted + new > limit`). CPU is in millicores, memory in bytes; for the
    cold cap `counted` is the cold leases admitted this window, `new` is 1 and
    `limit` is the cap."""

    # Which inequality failed.
    var kind: RefusalKind
    # What the host is charged before the request: for the CPU kind the larger
    # of the measurement and the covered leases' charge, plus the other leases'
    # charge.
    var counted: UInt64
    # What the request adds.
    var new: UInt64
    # The most the inequality allows.
    var limit: UInt64
    # The cores the host's newest windows measured demanded (busy and waiting
    # for a CPU), in millicores, for the CPU kind on a host charged by
    # measurement; empty for a host charged by prediction alone (it has no
    # fresh reading: none yet, a dropped one, a stale one or a CPU-limited
    # actions cgroup) and for the kinds other than CPU.
    var measured_cpu_millis: Optional[UInt64]
    # For `RefusalKind.CpuCurve` and `RefusalKind.MemoryCurve`, where `counted`
    # was read and the readings' correction there; empty for the other kinds.
    # The caller that judges the host by curve sets it.
    var terms: Optional[CurveTerms]

    @staticmethod
    def of(kind: RefusalKind, counted: UInt64, new: UInt64, limit: UInt64) -> Self:
        """A refusal with no measurement and no terms."""
        return Self(
            kind=kind,
            counted=counted,
            new=new,
            limit=limit,
            measured_cpu_millis=Optional[UInt64](),
            terms=Optional[CurveTerms](),
        )

    def measured(self, measured_cpu_millis: Optional[UInt64]) -> Self:
        """This refusal with its measurement set to `measured_cpu_millis`."""
        return Self(
            kind=self.kind,
            counted=self.counted,
            new=self.new,
            limit=self.limit,
            measured_cpu_millis=measured_cpu_millis,
            terms=self.terms,
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.counted == other.counted
            and self.new == other.new
            and self.limit == other.limit
            and self.measured_cpu_millis == other.measured_cpu_millis
            and self.terms == other.terms
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct HostRefusal(Copyable, Movable, Equatable):
    """A refusal of one host."""

    # The host that was refused the request.
    var worker: WorkerId
    # Why, with the figures.
    var refusal: Refusal

    def __eq__(self, other: Self) -> Bool:
        return self.worker == other.worker and self.refusal == other.refusal

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


# The most refusals the scheduler keeps between two takes.
comptime MAX_KEPT_REFUSALS: Int = 1024


struct Refusals(Copyable, Movable, Equatable):
    """The refusals since the last take."""

    # The refusals kept, oldest first; at most `MAX_KEPT_REFUSALS`.
    var kept: List[HostRefusal]
    # Refusals that did not fit the buffer and were only counted.
    var dropped: UInt64

    def __init__(out self):
        self.kept = List[HostRefusal]()
        self.dropped = 0

    def __eq__(self, other: Self) -> Bool:
        if self.dropped != other.dropped or len(self.kept) != len(other.kept):
            return False
        for i in range(len(self.kept)):
            if self.kept[i] != other.kept[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct RefusalLog(Copyable, Movable):
    """The bounded buffer behind `Refusals`."""

    var _kept: List[HostRefusal]
    var _dropped: UInt64

    def __init__(out self):
        self._kept = List[HostRefusal]()
        self._dropped = 0

    def push(mut self, worker: WorkerId, refusal: Refusal):
        """Keeps the refusal of `worker` while the buffer has room, else only
        counts it."""
        if len(self._kept) < MAX_KEPT_REFUSALS:
            self._kept.append(HostRefusal(worker=worker.copy(), refusal=refusal))
        else:
            self._dropped += 1

    def take(mut self) -> Refusals:
        """The refusals kept and the count dropped, leaving the log empty."""
        var out = Refusals()
        out.kept = self._kept^
        out.dropped = self._dropped
        self._kept = List[HostRefusal]()
        self._dropped = 0
        return out^
