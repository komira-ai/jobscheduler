# =============================================================================
# memory_charge.mojo: a host's memory over the offsets ahead at a walk, and
# what the memory charge keeps for the walk under way.
#
# The port of the data of crates/js-sched-placer/src/memory_room.rs: `HostCharge`
# (the host's memory sum, the jobs of its terms, the memory the host can book
# and `N`, what the host held outside its jobs), `HeldNow`, `RemainingBook`,
# `swap_backed` and `swap_facts`. `FOR_LIFE_MS` stays in memory_room.mojo.
#
# The sum is `js_sizing.HostSum` in bytes: each job a term, the scheduler's other
# leases one figure (`L`) and the host's reading one signed term. A job fits a
# host when, at every point of its curve above 0, the largest total over the
# point plus the point's figure is within the memory the host can book.
#
# Differences from Rust:
#
#   - Public here: Mojo has no crate privacy. The items Rust compiles only for
#     its tests (`job_at`, `correction_at`, `total_at`, `nonjob`) and for its
#     test support (`curves`) are ordinary methods.
#   - `PartialEq` of `HostCharge` is `__eq__`, written by hand.
#   - `BTreeMap` is `js_sched.ordered.OrderedMap`; `BTreeSet<WorkerId>` is a
#     sorted `List[WorkerId]` kept by `set_insert` and `set_contains`.
#   - The capabilities `swap_backed` and `swap_facts` read are a `TextMap`.
#   - `HostCharge.first_over` raises nothing: `HostSum.fit` raises a `Binding`,
#     which is caught and read.
#   - `HostCharge.curves` answers the `JobCurve` of each term and `job_ids`
#     the `JobId` of each, in the same order, where Rust answers one list of
#     pairs.
# =============================================================================

from js_caps import COMPRESSOR, FLAG_SET, SWAP_BYTES, ZSWAP
from js_sched import CurveTerms, Refusal, RefusalKind
from js_sched.ordered import OrderedMap
from js_sizing import HostSum, JobCurve, JobTerm, Peak
from js_types import HostId, JobId, PREDICTION_SLOTS, TextMap
from js_types.accel_vocab import parse_unsigned
from js_types.sched import FarmTime, WorkerId

from ._arith import sat_sub
from .curves import SumView
from .memory_room import FOR_LIFE_MS
from .sizes_profile_ahead import PREDICTION_SLOT_MS


struct HostCharge(Copyable, Equatable, Movable):
    """A host's memory over the offsets ahead at a walk (`HostSum`, in bytes),
    and the memory it can book."""

    var sum: HostSum
    """What the host's jobs and leases are predicted to hold at each offset, the
    readings' correction faded in."""
    var jobs: List[JobId]
    """The jobs of the sum's terms, in order: the live jobs, then the walk's
    placements."""
    var _limit: UInt64
    # The memory the host can book: its schedulable memory.
    var _nonjob: UInt64
    # `N`: what the host held outside its jobs at its last reading, charged at
    # every offset in the sum's flat part beside `L`; 0 on a host not charged it.

    def __init__(out self, var sum: HostSum, var jobs: List[JobId], limit: UInt64, nonjob: UInt64):
        """The charge of `sum`, whose terms are those of `jobs` in order, on a
        host that can book `limit`, whose flat part holds `nonjob` (`N`) beside
        `L`."""
        self.sum = sum^
        self.jobs = jobs^
        self._limit = limit
        self._nonjob = nonjob

    def limit(self) -> UInt64:
        """The memory the host can book."""
        return self._limit

    def leases(self) -> UInt64:
        """`L`: what the scheduler holds on the host beyond its jobs, at every
        offset: the sum's flat part less `N`."""
        return sat_sub(self.sum.leases(), self._nonjob)

    def held_at(self, s_ms: UInt64) -> UInt64:
        """What the total `s_ms` ahead says the actions group then holds, the
        jobs' reading: the total less `N`, which the reading does not hold,
        never below 0."""
        return sat_sub(self.sum.total_at(s_ms), self._nonjob)

    def job_at(self, job: JobId, s_ms: UInt64) -> Optional[UInt64]:
        """What `job`'s term is `s_ms` ahead, when it is one of the sum's."""
        var at = -1
        for i in range(len(self.jobs)):
            if self.jobs[i] == job:
                at = i
                break
        if at < 0:
            return Optional[UInt64]()
        var terms = self.sum.terms()
        if at >= len(terms):
            return Optional[UInt64]()
        return Optional[UInt64](terms[at].at(s_ms))

    def peak(self) -> Peak:
        """The most the host's total reaches ahead, and where it first does."""
        return self.sum.peak()

    def view(self) -> SumView:
        """The sum as `/metrics` reads it: the total now, the largest total and
        where it first is."""
        var peak = self.peak()
        return SumView(self.sum.total_at(0), peak.total, peak.at_ms)

    def fits(self, term: JobCurve) -> Bool:
        """Whether a job charged `term` from now fits the host at every point
        of it above 0."""
        try:
            self.sum.fit(term, 0, self._limit)
            return True
        except refused:
            return False

    def first_over(self, term: JobCurve) -> Optional[Refusal]:
        """Why a job charged `term` from now does not fit: a `memory-curve`
        refusal that names the sum at the first point that does not, the job's
        figure there, the limit, the offset at which the sum is largest over
        the point and the readings' correction in it. None when it fits."""
        try:
            self.sum.fit(term, 0, self._limit)
            return Optional[Refusal]()
        except over:
            return Optional[Refusal](
                Refusal(
                    kind=RefusalKind.MemoryCurve,
                    counted=over.total,
                    new=over.new_term,
                    limit=over.limit,
                    measured_cpu_millis=Optional[UInt64](),
                    terms=Optional[CurveTerms](
                        CurveTerms(offset_ms=over.at_ms, correction=Int128(over.correction))
                    ),
                )
            )

    def earliest(self, term: JobCurve, from_ms: UInt64) -> Optional[UInt64]:
        """The first start at or after `from_ms`, in milliseconds from now,
        from which a job charged `term` fits at every point of it above 0
        (`HostSum.earliest_start_from`); none when it fits from no start, even
        once every job has ended and the fade is gone, and when its first point
        above 0 would come only where a job charged for its life ends
        (`FOR_LIFE_MS`)."""
        var lead = UInt64(0)
        var steps = term.steps()
        for i in range(len(steps)):
            if steps[i].value > 0:
                lead = steps[i].from_ms
                break
        var start = self.sum.earliest_start_from(term, self._limit, from_ms)
        if start:
            var at = start.value()
            var past = UInt64.MAX if at > UInt64.MAX - lead else at + lead
            if past < FOR_LIFE_MS:
                return start
        return Optional[UInt64]()

    def fullest(self, term: JobCurve) -> UInt64:
        """The fullest the sum gets over a job's `term` with the term added
        (`HostSum.fullest`)."""
        return self.sum.fullest(term)

    def with_waiter(self, job: JobId, term: JobCurve, start_ms: UInt64) -> Self:
        """The charge with `job`, which waits for the host, in it: charged
        `term` from `start_ms` from now, when it is expected to start
        (`JobTerm.starting`)."""
        var with_ = self.copy()
        with_.sum.add(JobTerm.starting(term.copy(), start_ms))
        with_.jobs.append(job.copy())
        return with_^

    def add(mut self, job: JobId, term: JobCurve):
        """Adds `job`, placed now and charged `term` from age 0, with no
        correction."""
        self.sum.add(JobTerm(term.copy()))
        self.jobs.append(job.copy())

    def projected(self) -> List[UInt64]:
        """The sum as a stored prediction records it, in the 65 slots it keeps
        (the first 64 of 2 s and one of the rest, each the largest total over
        it), less what the scheduler holds beyond the jobs, which the
        prediction keeps apart (`leases`), and less `N`, which it does not
        record: what is left is what the jobs' readings would show."""
        var leases = self.sum.leases()
        var totals = self.sum.peaks(PREDICTION_SLOT_MS, PREDICTION_SLOTS)
        var out = List[UInt64]()
        for i in range(len(totals)):
            out.append(sat_sub(totals[i], leases))
        return out^

    def job_ids(self) -> List[JobId]:
        """The jobs of the sum's terms, in the sum's order."""
        return self.jobs.copy()

    def curves(self) -> List[JobCurve]:
        """The curve of each term of the sum, the readings' correction left
        out, in the sum's order: the curve of `job_ids()[i]` is element `i`."""
        var out = List[JobCurve]()
        var terms = self.sum.terms()
        for i in range(len(terms)):
            out.append(terms[i].curve())
        return out^

    def correction_at(self, s_ms: UInt64) -> Int64:
        """What the readings add to the total `s_ms` ahead
        (`HostSum.correction_at`)."""
        return self.sum.correction_at(s_ms)

    def total_at(self, s_ms: UInt64) -> UInt64:
        """The total `s_ms` ahead (`HostSum.total_at`), `N` included."""
        return self.sum.total_at(s_ms)

    def nonjob(self) -> UInt64:
        """`N`: what the host held outside its jobs at its last reading,
        charged at every offset."""
        return self._nonjob

    def __eq__(self, other: Self) -> Bool:
        if len(self.jobs) != len(other.jobs):
            return False
        for i in range(len(self.jobs)):
            if self.jobs[i] != other.jobs[i]:
                return False
        return self.sum == other.sum and self._limit == other._limit and self._nonjob == other._nonjob

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct HeldNow(Copyable, Equatable, Movable):
    """What a running job's agent last reported it holds."""

    var host: HostId
    """The host whose beat reported it."""
    var at: FarmTime
    """When that beat was heard."""
    var bytes: UInt64
    """What the job held, in bytes."""

    def __eq__(self, other: Self) -> Bool:
        return self.host == other.host and self.at == other.at and self.bytes == other.bytes

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct RemainingBook(Copyable, Movable):
    """What the memory charge keeps for the walk under way. `RemainingBook()`
    is the Rust `Default`: nothing held."""

    var held_now: OrderedMap[JobId, HeldNow]
    """What each running job's agent last reported it holds, by job: replaced
    for a host at each of its beats, and kept for the live jobs alone."""
    var charges: OrderedMap[HostId, HostCharge]
    """The memory sum of each host of the walk the room holds to a memory
    capacity and that is not refused for want of swap (`no_swap`): when the
    walk judges its memory, from its last reading however old, or with no host
    term before its first; else only with a fresh reading, from it."""
    var held: OrderedMap[HostId, HostCharge]
    """Each host of `charges` held for a job that waits, with that job's memory
    curve in its sum from its expected start: what a job behind it is judged by
    there."""
    var judged: List[WorkerId]
    """The hosts whose memory the walk judges, as the scheduler names them
    (a sorted set): those whose sum it reads and those it refuses for want of
    swap."""
    var no_swap: OrderedMap[HostId, String]
    """The hosts the walk would judge but whose agent last said no swap takes
    what their jobs hold beyond their prediction, with the swap facts it stated
    (`swap_facts`): every queued job is refused there as `memory-no-swap`."""
    var standing: OrderedMap[HostId, String]
    """The hosts that stand refused for want of swap, with the swap facts of the
    walk that last refused each: kept across walks, unlike every other field
    here, so that a host's start and end of such refusals are each said once."""

    def __init__(out self):
        """Nothing held, judged or refused."""
        self.held_now = OrderedMap[JobId, HeldNow]()
        self.charges = OrderedMap[HostId, HostCharge]()
        self.held = OrderedMap[HostId, HostCharge]()
        self.judged = List[WorkerId]()
        self.no_swap = OrderedMap[HostId, String]()
        self.standing = OrderedMap[HostId, String]()


def swap_backed(capabilities: TextMap) -> Bool:
    """Whether a host's capabilities, as its agent last reported them, say a
    swap takes what its jobs hold beyond their charge: swap of more than 0
    bytes (`SWAP_BYTES`) with zswap on (`ZSWAP`, `FLAG_SET`), or macOS's
    compressor and swap active (`COMPRESSOR`, `FLAG_SET`)."""
    var set = String(FLAG_SET)
    var swap = Optional[UInt64]()
    var bytes = capabilities.get(String(SWAP_BYTES))
    if bytes:
        swap = parse_unsigned(bytes.value(), UInt64.MAX)
    var zswap = capabilities.get(String(ZSWAP))
    var compressor = capabilities.get(String(COMPRESSOR))
    var swapped = Bool(swap) and swap.value() > 0
    var zswap_on = Bool(zswap) and zswap.value() == set
    var compressor_on = Bool(compressor) and compressor.value() == set
    return (swapped and zswap_on) or compressor_on


def _fact(capabilities: TextMap, key: String) -> String:
    var value = capabilities.get(key)
    if value:
        return value.value()
    return String("none")


def swap_facts(capabilities: TextMap) -> String:
    """The swap facts a host's capabilities state, as a `memory-no-swap`
    refusal says them: `swap-bytes=<bytes> zswap=<value> compressor=<value>`,
    `none` for each one its agent did not state."""
    return (
        String(SWAP_BYTES)
        + "="
        + _fact(capabilities, String(SWAP_BYTES))
        + " "
        + String(ZSWAP)
        + "="
        + _fact(capabilities, String(ZSWAP))
        + " "
        + String(COMPRESSOR)
        + "="
        + _fact(capabilities, String(COMPRESSOR))
    )
