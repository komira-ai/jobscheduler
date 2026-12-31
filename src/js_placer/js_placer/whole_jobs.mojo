# =============================================================================
# whole_jobs.mojo: the data and the pure parts of the whole-host jobs of the
# engine (design sections 5.4, 6.2 and 6.7).
#
# The port of crates/js-sched-placer/src/whole_jobs.rs, all but the three
# `impl Engine` blocks: `WholeJobs`, `WholeJobStep`, `PrepareCause`, `unmark`,
# `mark_step`, `bar_of`, `stronger`, `excluded`, `stored_marks`, `Reading`
# and `reading`, `bars_of_exclusions`, `bars_of`, `barred_hosts`,
# `bar_of_exclusion`, `exclusion_of_bar`, `farm_of`, `store_of` and
# `failed_prepare`. The pass itself (`whole_jobs`, `whole_job_placed`,
# `whole_job_failed` and their private helpers) reads the scheduler and is not
# here.
#
# A queued whole-host job is an ordinary row of the job table; a pass hands the
# engine the queued jobs, the stored marks and the hosts that said hello
# (`WholeJobs`), and the engine answers the writes the pass makes, in order
# (`WholeJobStep`). A failed prepare of a job is decided by `failed_prepare`
# (the registry's table of causes and `max_replace`); the count and the bars it
# gives are written to the job's row with the requeue.
#
# Differences from Rust:
#
#   - `WholeJobs` owns its data: Rust borrows slices and sets, Mojo has no
#     lifetimes. `queued` and `marks` are lists, and the host sets (`hello`,
#     `open`, `tainted`) are sorted lists of `HostId` (the `set_*` helpers of
#     `js_sched.ordered` read and build them).
#   - `WholeJobStep` and `PrepareCause` are structs with a tag and one
#     optional field per payload, made by the static method named as the Rust
#     variant (as `js_sched.Event` is); `String(step)` writes the variant name
#     and the fields.
#   - `failed_prepare` answers a `Tuple[FailedPrepare, Bool]`; `stored_marks`
#     answers an `OrderedMap` of the marks by job (the last of two marks of one
#     job stands, as with a `BTreeMap` collect); `excluded` answers an
#     `Excluded` (the host and its exclusion), or nothing; `exclusions_of`
#     collects what Rust's `job_mark` collects with `filter_map(excluded)`.
#   - The store's time is `js_state.StoreTime`, whole nanoseconds in a
#     `UInt64`, not a `Duration`: `store_of` saturates at the largest time
#     where a Rust `Duration` of that many milliseconds would still fit.
#   - `tracing` is not used here (the warning of `queue_jobs` belongs to the
#     pass).
#   - The functions Rust makes `pub(super)` are public here: Mojo has no crate
#     privacy.
# =============================================================================

from js_jobs import Exclusion, FailedPrepare, JobRecord, MarkRecord
from js_jobs._ordered import OrderedMap as JobMap
from js_registry import Exclusion as Barred
from js_registry import prepare_exclusion
from js_sched.ordered import OrderedMap, set_insert
from js_sched.queue_status import Outcome, note
from js_sched.whole.bar import Bar, WorkerBars
from js_state import StoreTime
from js_types import HostId, JobId, QueueNote, Timestamp
from js_types.sched import FarmTime, WorkerId
from js_whole import WholeNodeConfig
from js_wire import RefusalReason

from .map import host_id, worker

# Nanoseconds in a millisecond.
comptime _NS_PER_MS: UInt64 = 1_000_000

# The tags of `WholeJobStep`, in the Rust declaration order.
comptime _MARK: UInt8 = 0
comptime _UNMARK: UInt8 = 1
comptime _WAIT_FOR_HELLO: UInt8 = 2
comptime _COMMIT: UInt8 = 3


def _same[T: Equatable & Copyable](a: Optional[T], b: Optional[T]) -> Bool:
    """Whether two optional values are both empty or hold equal values."""
    if not a and not b:
        return True
    if not a or not b:
        return False
    return a.value() == b.value()


struct WholeJobs(Copyable, Movable):
    """What a pass hands the engine for the queued whole-host jobs."""

    var queued: List[JobRecord]
    """Every queued job, in queue order (`JobStore.queued`); jobs that do not
    need the whole host are passed over."""
    var marks: List[MarkRecord]
    """Every stored mark (`JobStore.marks`)."""
    var hello: List[HostId]
    """The hosts that said hello to this server (a session since its start): a
    sorted set."""
    var open: List[HostId]
    """The hosts that may take a job now (the pass's open hosts): a sorted
    set."""
    var tainted: List[HostId]
    """The hosts a taint closes until it is cleared (a refusal `host-unsafe`, a
    host job's run), which no pass offers: they are cordoned in the engine's
    scheduler, so a whole-host job is neither marked nor granted there, and a
    grant a job holds there is put back. A host closed only for a passing
    cause (a release under way) is not one. A sorted set."""
    var settings: Optional[WholeNodeConfig]
    """The pool's whole-node settings; nothing: the pool has none, and no
    whole-host job is placed."""
    var store_now: Optional[StoreTime]
    """The store's time of the pass (`JobStore.now`), which a stored mark's
    `hello_by` is judged by and stamped from; nothing when it could not be
    read, and then a mark that waits for its host's hello is neither given a
    time nor dropped."""

    def __init__(
        out self,
        var queued: List[JobRecord],
        var marks: List[MarkRecord],
        var hello: List[HostId],
        var open: List[HostId],
        var tainted: List[HostId],
        var settings: Optional[WholeNodeConfig],
        store_now: Optional[StoreTime],
    ):
        """The input of a pass."""
        self.queued = queued^
        self.marks = marks^
        self.hello = hello^
        self.open = open^
        self.tainted = tainted^
        self.settings = settings^
        self.store_now = store_now


struct WholeJobStep(Copyable, Movable, Equatable, Writable):
    """What the pass writes for one whole-host job, in the order the engine
    decides them. Make one with `Mark`, `Unmark`, `WaitForHello` or `Commit`;
    each reads the fields its variant carries."""

    var _tag: UInt8
    var mark: Optional[MarkRecord]
    """`Mark`: the mark to write (`JobStore.put_mark`): made, moved, or its
    deadline, tail or exclusions changed."""
    var job: Optional[JobId]
    """`Unmark`: the job whose mark is deleted (`JobStore.delete_mark`).
    `WaitForHello` and `Commit`: the job."""
    var host: Optional[HostId]
    """`WaitForHello`: the host of the job's stored mark. `Commit`: the host
    its grant is on."""
    var by: Optional[StoreTime]
    """`WaitForHello`: until when the mark waits: the store's time of the pass
    plus `regain_grace`."""

    def __init__(
        out self,
        *,
        _tag: UInt8,
        var mark: Optional[MarkRecord] = None,
        var job: Optional[JobId] = None,
        var host: Optional[HostId] = None,
        by: Optional[StoreTime] = None,
    ):
        self._tag = _tag
        self.mark = mark^
        self.job = job^
        self.host = host^
        self.by = by

    @staticmethod
    def Mark(var mark: MarkRecord) -> Self:
        """Write this mark: made, moved, or its deadline, tail or exclusions
        changed."""
        return Self(_tag=_MARK, mark=Optional[MarkRecord](mark^))

    @staticmethod
    def Unmark(var job: JobId) -> Self:
        """Delete the job's mark."""
        return Self(_tag=_UNMARK, job=Optional[JobId](job^))

    @staticmethod
    def WaitForHello(var job: JobId, var host: HostId, by: StoreTime) -> Self:
        """Give the job's stored mark on `host`, whose host has not said hello,
        the time it waits for that hello until (`JobStore.wait_for_hello`)."""
        return Self(
            _tag=_WAIT_FOR_HELLO,
            job=Optional[JobId](job^),
            host=Optional[HostId](host^),
            by=Optional[StoreTime](by),
        )

    @staticmethod
    def Commit(var job: JobId, var host: HostId) -> Self:
        """Commit the job placed on the host with the whole host booked
        (`JobStore.place_with`)."""
        return Self(_tag=_COMMIT, job=Optional[JobId](job^), host=Optional[HostId](host^))

    def is_mark(self) -> Bool:
        """Whether this is a `Mark`."""
        return self._tag == _MARK

    def is_unmark(self) -> Bool:
        """Whether this is an `Unmark`."""
        return self._tag == _UNMARK

    def is_wait_for_hello(self) -> Bool:
        """Whether this is a `WaitForHello`."""
        return self._tag == _WAIT_FOR_HELLO

    def is_commit(self) -> Bool:
        """Whether this is a `Commit`."""
        return self._tag == _COMMIT

    def __eq__(self, other: Self) -> Bool:
        return (
            self._tag == other._tag
            and _same(self.mark, other.mark)
            and _same(self.job, other.job)
            and _same(self.host, other.host)
            and _same(self.by, other.by)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant name and the job and host it names."""
        if self._tag == _MARK:
            var mark = self.mark.value().copy()
            writer.write("Mark(", mark.job, " on ", mark.host, ")")
        elif self._tag == _UNMARK:
            writer.write("Unmark(", self.job.value(), ")")
        elif self._tag == _WAIT_FOR_HELLO:
            writer.write("WaitForHello(", self.job.value(), " on ", self.host.value(), " by ", self.by.value(), ")")
        else:
            writer.write("Commit(", self.job.value(), " on ", self.host.value(), ")")


struct PrepareCause(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """Why a whole-host prepare failed: the agent refused it (`Refused`), or no
    ready report came by the allocation's prepare deadline (`Timeout`)."""

    var refused: Optional[RefusalReason]
    """`Refused`: the code of the refusal (`exclusive_refused`); nothing for
    `Timeout`."""

    def __init__(out self, *, refused: Optional[RefusalReason]):
        self.refused = refused

    @staticmethod
    def Refused(reason: RefusalReason) -> Self:
        """The agent refused the prepare with `reason`."""
        return Self(refused=Optional[RefusalReason](reason))

    @staticmethod
    def Timeout() -> Self:
        """No ready report came by the allocation's prepare deadline."""
        return Self(refused=Optional[RefusalReason]())

    def is_timeout(self) -> Bool:
        """Whether this is a `Timeout`."""
        return not self.refused

    def __eq__(self, other: Self) -> Bool:
        return _same(self.refused, other.refused)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Excluded(Copyable, Movable, Equatable):
    """A host and the exclusion the table keeps for it."""

    var host: HostId
    """The excluded host."""
    var exclusion: Exclusion
    """What keeps the job off it, and until when."""

    def __eq__(self, other: Self) -> Bool:
        return self.host == other.host and self.exclusion == other.exclusion


def unmark(var job: JobId) -> WholeJobStep:
    """The write that deletes the mark of `job`."""
    return WholeJobStep.Unmark(job^)


def mark_step(job: JobId, var mark: Optional[MarkRecord], stored: Optional[MarkRecord]) -> Optional[WholeJobStep]:
    """The write the round's `mark` of `job` calls for, given the `stored`
    one: the mark when it differs (or there is none stored), the delete of the
    stored one when the round holds none, and nothing when they agree."""
    if mark:
        if not stored:
            return Optional[WholeJobStep](WholeJobStep.Mark(mark.take()))
        if reading(stored.value()) == reading(mark.value()):
            return Optional[WholeJobStep]()
        return Optional[WholeJobStep](WholeJobStep.Mark(mark.take()))
    if stored:
        return Optional[WholeJobStep](unmark(job.copy()))
    return Optional[WholeJobStep]()


def bar_of(exclusion: Barred) -> Bar:
    """The hard bar of `exclusion`: the worker is neither marked for the job
    nor granted to it while it holds."""
    if exclusion.is_for_life():
        return Bar.ForLife
    return Bar.Until(FarmTime.from_millis(exclusion.until().value().millis()))


def _outranks(kept: Bar, bar: Bar) -> Bool:
    """Whether `kept` is strictly stronger than `bar`: a hard bar over a
    back-off, then the end that is later (a bar for life never ends)."""
    if kept.is_hard() != bar.is_hard():
        return kept.is_hard()
    return kept.end().as_millis() > bar.end().as_millis()


def stronger(kept: Optional[Bar], bar: Bar) -> Bar:
    """The bar a worker keeps when `bar` is set on it over `kept`: a hard bar
    over a back-off, then the one that ends later (a bar for life never
    ends)."""
    if not kept:
        return bar
    if _outranks(kept.value(), bar):
        return kept.value()
    return bar


def excluded(w: WorkerId, bar: Bar) -> Optional[Excluded]:
    """The host and the exclusion of `bar` on the worker `w`, as the table
    keeps them; nothing when the worker's name is no host id."""
    try:
        return Optional[Excluded](Excluded(host_id(w), exclusion_of_bar(bar)))
    except:
        return Optional[Excluded]()


def exclusions_of(barred: WorkerBars) -> JobMap[HostId, Exclusion]:
    """The exclusions of `barred`, by host, as a mark keeps them: the workers
    whose name is no host id are left out."""
    var out = JobMap[HostId, Exclusion]()
    for i in range(len(barred)):
        var kept = excluded(barred.key_at(i), barred.value_at(i))
        if kept:
            var entry = kept.take()
            _ = out.insert(entry.host.copy(), entry.exclusion.copy())
    return out^


def stored_marks(input: WholeJobs) -> OrderedMap[JobId, MarkRecord]:
    """The stored marks of `input`, by job."""
    var out = OrderedMap[JobId, MarkRecord]()
    for mark in input.marks:
        out.insert(mark.job.copy(), mark.copy())
    return out^


struct Reading(Copyable, Movable, Equatable):
    """A mark as the pass compares it: store times at the millisecond the
    scheduler counts in, the exclusions as bars."""

    var host: HostId
    var made: FarmTime
    var deadline: FarmTime
    var tail_end: Optional[FarmTime]
    var bars: WorkerBars
    var hello_by: Optional[FarmTime]

    def __init__(
        out self,
        var host: HostId,
        made: FarmTime,
        deadline: FarmTime,
        tail_end: Optional[FarmTime],
        var bars: WorkerBars,
        hello_by: Optional[FarmTime],
    ):
        """A reading of every field."""
        self.host = host^
        self.made = made
        self.deadline = deadline
        self.tail_end = tail_end
        self.bars = bars^
        self.hello_by = hello_by

    def __eq__(self, other: Self) -> Bool:
        if len(self.bars) != len(other.bars):
            return False
        for i in range(len(self.bars)):
            if self.bars.key_at(i) != other.bars.key_at(i) or self.bars.value_at(i) != other.bars.value_at(i):
                return False
        return (
            self.host == other.host
            and self.made == other.made
            and self.deadline == other.deadline
            and _same(self.tail_end, other.tail_end)
            and _same(self.hello_by, other.hello_by)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _farm_of_opt(at: Optional[StoreTime]) -> Optional[FarmTime]:
    if at:
        return Optional[FarmTime](farm_of(at.value()))
    return Optional[FarmTime]()


def reading(mark: MarkRecord) -> Reading:
    """`mark` as the pass compares it."""
    return Reading(
        mark.host.copy(),
        farm_of(mark.made),
        farm_of(mark.deadline),
        _farm_of_opt(mark.tail_end),
        bars_of_exclusions(mark.exclusions),
        _farm_of_opt(mark.hello_by),
    )


def bars_of_exclusions(exclusions: JobMap[HostId, Exclusion]) -> WorkerBars:
    """The bars of `exclusions`, by worker."""
    var bars = WorkerBars()
    for i in range(len(exclusions)):
        bars.insert(worker(exclusions.key_at(i)), bar_of_exclusion(exclusions.value_at(i)))
    return bars^


def bars_of(job: JobRecord, mark: Optional[MarkRecord]) -> WorkerBars:
    """The hosts `job` is kept off, as bars: those of its row
    (`JobRecord.prepare_bars`: its failed prepares and the hosts that refused
    its start as held) and those of `mark`, the stronger of two bars on one
    host."""
    var bars = WorkerBars()
    for i in range(len(job.prepare_bars)):
        _put_stronger(bars, job.prepare_bars.key_at(i), job.prepare_bars.value_at(i))
    if mark:
        var marked = mark.value().exclusions.copy()
        for i in range(len(marked)):
            _put_stronger(bars, marked.key_at(i), marked.value_at(i))
    return bars^


def _put_stronger(mut bars: WorkerBars, host: HostId, exclusion: Exclusion):
    var w = worker(host)
    var kept = bars.get(w)
    bars.insert(w^, stronger(kept, bar_of_exclusion(exclusion)))


def barred_hosts(job: JobRecord, now: FarmTime) -> List[HostId]:
    """The hosts the bars of `job` (`JobRecord.prepare_bars`) keep it off at
    `now` when it books a share of a host, as a sorted set: each one barred
    until after `now`, and each one barred for life. A back-off, which only a
    failed whole-host prepare sets, keeps a whole-host job off its host only
    while another host could run it, and keeps a job of a share off no host."""
    var out = List[HostId]()
    for i in range(len(job.prepare_bars)):
        var bar = job.prepare_bars.value_at(i)
        var keeps = False
        if bar.is_until():
            keeps = farm_of(bar.ends().value()) > now
        elif bar.is_for_life():
            keeps = True
        if keeps:
            _ = set_insert(out, job.prepare_bars.key_at(i))
    return out^


def bar_of_exclusion(exclusion: Exclusion) -> Bar:
    """The bar of `exclusion`: the kinds are the scheduler's, with the ends on
    the store's clock."""
    if exclusion.is_backoff():
        return Bar.Backoff(farm_of(exclusion.ends().value()))
    if exclusion.is_until():
        return Bar.Until(farm_of(exclusion.ends().value()))
    return Bar.ForLife


def exclusion_of_bar(bar: Bar) -> Exclusion:
    """The exclusion `bar` is kept as in the table."""
    if bar == Bar.ForLife:
        return Exclusion.for_life()
    if bar.is_hard():
        return Exclusion.until(store_of(bar.end()))
    return Exclusion.backoff(store_of(bar.end()))


def farm_of(at: StoreTime) -> FarmTime:
    """`at` on the scheduler's clock: the store's and the scheduler's both
    count from the Unix epoch in the server, the scheduler's in whole
    milliseconds."""
    return FarmTime.from_millis(at.ns // _NS_PER_MS)


def store_of(at: FarmTime) -> StoreTime:
    """`at` on the store's clock."""
    var millis = at.as_millis()
    if millis > UInt64.MAX // _NS_PER_MS:
        return StoreTime(UInt64.MAX)
    return StoreTime(millis * _NS_PER_MS)


def failed_prepare(
    job: JobRecord,
    host: HostId,
    cause: PrepareCause,
    settings: WholeNodeConfig,
    now: StoreTime,
) -> Tuple[FailedPrepare, Bool]:
    """How the failed prepare of `job` on `host` at `now` ends under
    `settings`: the job's failed prepares plus this one; the bars the job keeps
    are its own with the host's exclusion merged in, the registry's table of
    causes (`prepare_exclusion`, a back-off ending `reserve_backoff` after
    `now`) taking the stronger bar of the two on the host; and the job is
    terminal when the count reaches `max_replace`; a job that is not terminal
    carries its requeue note (`queue_status.Outcome.Requeued`). The flag says
    whether the cause taints the host (the table gives it no exclusion): the
    caller taints it."""
    var failed_prepares = job.failed_prepares
    if failed_prepares != UInt32.MAX:
        failed_prepares += 1
    var now_ms = farm_of(now).as_millis()
    var backoff = now_ms + settings.reserve_backoff_ms
    if backoff < now_ms:
        backoff = UInt64.MAX
    var exclusion = prepare_exclusion(cause.refused, Timestamp.from_millis(backoff))
    var prepare_bars = job.prepare_bars.copy()
    var bar = Optional[Bar]()
    if exclusion:
        bar = Optional[Bar](bar_of(exclusion.value()))
        var kept = Optional[Bar]()
        var had = prepare_bars.get(host)
        if had:
            kept = Optional[Bar](bar_of_exclusion(had.value()))
        _ = prepare_bars.insert(host.copy(), exclusion_of_bar(stronger(kept, bar.value())))
    var terminal = failed_prepares >= settings.max_replace
    var queue = Optional[QueueNote]()
    if not terminal:
        queue = note(Outcome.Requeued(host.copy()), job.queue.code())
    var failed = FailedPrepare(failed_prepares, prepare_bars^, terminal, queue^)
    return Tuple[FailedPrepare, Bool](failed^, not bar)
