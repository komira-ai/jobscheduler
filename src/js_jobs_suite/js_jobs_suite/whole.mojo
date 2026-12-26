# =============================================================================
# whole.mojo: the checks of a placement that writes its prepare deadline and
# drops the job's mark, of the cancel of a queued job (which drops its mark),
# and of the start of a placed whole-host job on a host no row holds tainted.
#
# The port of the four checks of crates/js-jobs/src/suite/whole.rs
# (`place_with_writes_the_prepare_deadline_and_drops_the_mark`,
# `a_placement_that_drops_a_mark_loses_to_a_change_of_the_job_or_the_mark`,
# `a_cancel_of_a_queued_job_drops_its_mark_in_the_same_commit` and
# `a_whole_host_start_refuses_a_host_a_row_holds_tainted`). The `pub(super)`
# helpers of whole.rs are in common_whole.mojo.
#
# Differences from the Rust code:
# - A race that Rust arms with a closure over `rig.other()` or over
#   `rig.store.inner()` is armed with a `Hook` (HOOKS.md, suite/whole.rs:276,
#   :311, :328, :359, :431 and :519).
# - A `Result` that Rust compares with `Err(x)` after `.map(drop)` is the
#   `Optional[JobStoreError]` the call raised, compared with `Some(x)`.
# - A tuple that Rust compares whole is compared member by member, each with
#   the message of the tuple.
# - The prediction of `sample_prediction` is built from `Slots.new(..)`, which
#   answers an `Optional`.
# - A failed assertion raises an `Error` whose text starts with the check's
#   name; an assertion that Rust writes without a message gets one here that
#   says what was compared.
# =============================================================================

from js_jobs.codec.error import DecodeError
from js_jobs.codec.mark_fields import encode_mark
from js_jobs.error import JobStoreError
from js_jobs.keys import binding as binding_key
from js_jobs.keys import mark as mark_key
from js_jobs.keys import taint as taint_key
from js_jobs.record import Booked
from js_jobs.record_rows import AllocationRecord, JobRecord, MarkRecord
from js_jobs.states import JobState
from js_jobs.store.whole import Placement
from js_state import StoreTime
from js_state_conformance import Backend
from js_types import (
    CpuBasis,
    CpuPrediction,
    CurveMode,
    HostProjection,
    MemoryBasis,
    MemoryPrediction,
    PREDICTION_SLOTS,
    Prediction,
    Slots,
    HostId,
    JobId,
)

from .common_marks import marked, rewrite, state_of
from .common_whole import (
    PREPARE_NS,
    engine_placement,
    injected,
    placed_whole,
)
from .fixtures import cancelled, host, whole_host_spec
from .harness import Rig, rig as make_rig
from .hooks import Hook
from .host_support import expect_refused
from .marks_calls import expect_mark, get_mark_ok
from .prepare_a import read_allocation, read_job
from .say import check, expect_eq, expect_opt_eq


def _slots_of(value: UInt64) raises -> Slots:
    """A `Slots` of `PREDICTION_SLOTS` copies of `value`."""
    var values = List[UInt64]()
    for _ in range(PREDICTION_SLOTS):
        values.append(value)
    var slots = Slots.new(values^)
    if slots is None:
        raise Error("one value per slot")
    return slots.take()


def sample_prediction() raises -> Prediction:
    """A prediction a placement carries: a named-CPU job on a host the placer
    projected for CPU only."""
    var charged = _slots_of(1500)
    var cpu = CpuPrediction(
        2000,
        CpuBasis.Named(),
        False,
        Optional[Slots](_slots_of(30)),
    )
    var memory = MemoryPrediction(512, MemoryBasis.NoProfile())
    return Prediction(
        1000,
        CurveMode.Shadow,
        cpu^,
        memory^,
        Optional[HostProjection](HostProjection(charged^, 250, 8800)),
        Optional[HostProjection](),
    )


def _place_with[
    B: Backend
](
    r: Rig[B], id: JobId, on: String, placement: Placement, name: String, what: String
) raises -> Tuple[JobRecord, AllocationRecord]:
    """`jobs.place_with(id, on, WholeHost, placement)`; raises `"<name>:
    <what>: <error>"` when it raised."""
    try:
        return r.jobs.place_with(
            id, host(on), Booked.whole_host(), placement.copy()
        )
    except e:
        raise Error(name + ": " + what + ": " + String(e))


def _place_with_err[
    B: Backend
](
    r: Rig[B], id: JobId, on: String, placement: Placement
) -> Optional[JobStoreError]:
    """The error `jobs.place_with(id, on, WholeHost, placement)` raised; none
    when it did not."""
    try:
        _ = r.jobs.place_with(
            id, host(on), Booked.whole_host(), placement.copy()
        )
        return Optional[JobStoreError]()
    except e:
        return Optional[JobStoreError](e.copy())


def _cancel_err[
    B: Backend
](r: Rig[B], id: JobId) -> Optional[JobStoreError]:
    """The error `jobs.request_cancel(id)` raised; none when it did not."""
    try:
        _ = r.jobs.request_cancel(id)
        return Optional[JobStoreError]()
    except e:
        return Optional[JobStoreError](e.copy())


def _txns[B: Backend](r: Rig[B]) -> UInt64:
    """The transactions the store has committed."""
    return UInt64(r.store[].commit_stats().txns)


def _now[B: Backend](r: Rig[B]) raises -> StoreTime:
    """The store's clock."""
    try:
        return r.store[].now()
    except e:
        raise Error("the store's clock: " + String(e))


def _value_of[B: Backend](r: Rig[B], key: String) raises -> Optional[List[UInt8]]:
    """The bytes of the row `key`; none when there is no such row."""
    var row = r.raw(key)
    if row is None:
        return Optional[List[UInt8]]()
    return Optional[List[UInt8]](row.value().value.copy())


def _same_value(a: Optional[List[UInt8]], b: Optional[List[UInt8]]) -> Bool:
    """Whether the two optional rows are both absent or hold the same bytes."""
    if a is None and b is None:
        return True
    if a is None or b is None:
        return False
    return a.value() == b.value()


def _no_allocation[
    B: Backend
](r: Rig[B], id: JobId, name: String) raises:
    """Raises unless there is no allocation of `id`."""
    check(
        read_allocation(r, name, id) is None,
        name,
        "an allocation was written",
    )


def place_with_writes_the_prepare_deadline_and_drops_the_mark[
    B: Backend
](backend: B) raises:
    """A placement that is given a prepare timeout and a wall limit writes the
    deadline (the placement's time plus the timeout) and the limit on the
    allocation, and deletes the job's mark, all in one commit, and the
    placement's prediction is stored on the allocation; without them it writes
    neither and no prediction; `place` leaves the mark and writes neither
    field; a failed commit and a refused placement write nothing. Catches a
    placement that writes the deadline in another commit than the mark's
    delete, drops the limit or the prediction, or touches a mark it should
    leave."""
    var name = String("place_with_writes_the_prepare_deadline_and_drops_the_mark")
    var r = make_rig(backend)
    var id = marked(r, "pw-marked")[0].copy()
    r.tick()
    var now = _now(r)
    var placement = Placement()
    placement.prepare_timeout_ns = Optional[UInt64](PREPARE_NS)
    placement.wall_limit_secs = Optional[UInt64](1200)
    placement.prediction = Optional[Prediction](sample_prediction())
    var commits = _txns(r)
    var placed = _place_with(r, id, "host-a", placement, name, "a marked job is placed")
    var job = placed[0].copy()
    var allocation = placed[1].copy()
    expect_eq(
        _txns(r),
        commits + 1,
        name,
        "the placement and the mark's delete took other than one commit",
    )
    check(
        job.state == JobState.Placed
        and job.placed_at is not None
        and job.placed_at.value() == now,
        name,
        "the job is not placed at the store's time",
    )
    check(
        allocation.created_at == now
        and allocation.prepare_deadline is not None
        and allocation.prepare_deadline.value() == now.saturating_add(PREPARE_NS)
        and allocation.wall_limit_secs is not None
        and allocation.wall_limit_secs.value() == 1200,
        name,
        "the deadline is not the placement's time plus the timeout, or the limit is lost",
    )
    check(
        allocation.prediction is not None
        and allocation.prediction.value() == sample_prediction(),
        name,
        "the placement's prediction is not on the allocation",
    )
    check(
        get_mark_ok(r.jobs, id, name, "reads") is None,
        name,
        "the mark of the placed job is left",
    )
    var got_job = read_job(r, name, id)
    check(
        got_job is not None and got_job.value() == job,
        name,
        "the stored job is not the one placed",
    )
    var got_allocation = read_allocation(r, name, id)
    check(
        got_allocation is not None and got_allocation.value() == allocation,
        name,
        "the stored allocation is not the one placed",
    )

    var plain = r.queue_spec("pw-plain", whole_host_spec())
    commits = _txns(r)
    var bare: AllocationRecord
    try:
        bare = r.jobs.place_with(
            plain, host("host-b"), Booked.whole_host(), Placement()
        )[1].copy()
    except e:
        raise Error(name + ": an unmarked job is placed: " + String(e))
    expect_eq(
        _txns(r),
        commits + 1,
        name,
        "the placement of an unmarked job took other than one commit",
    )
    check(
        bare.prepare_deadline is None and bare.wall_limit_secs is None,
        name,
        "a placement with no timeout and no limit wrote one",
    )
    check(
        bare.prediction is None,
        name,
        "a placement with no prediction wrote one",
    )
    check(r.raw(mark_key(plain)) is None, name, "a mark was made")

    var kept_pair = marked(r, "pw-kept")
    var kept = kept_pair[0].copy()
    var kept_mark = kept_pair[1].copy()
    var shared: AllocationRecord
    try:
        shared = r.jobs.place(kept, host("host-c"), Booked.whole_host())[1].copy()
    except e:
        raise Error(name + ": placed, its mark kept: " + String(e))
    check(
        shared.prepare_deadline is None and shared.wall_limit_secs is None,
        name,
        "place wrote a deadline or a limit",
    )
    check(shared.prediction is None, name, "place wrote a prediction")
    expect_mark(
        get_mark_ok(r.jobs, kept, name, "reads"),
        kept_mark,
        name,
        "place touched the mark",
    )

    var failing_pair = marked(r, "pw-failing")
    var failing = failing_pair[0].copy()
    var failing_mark = failing_pair[1].copy()
    var before = r.snapshot()
    r.store[].fail_next()
    expect_refused(
        _place_with_err(r, failing, "host-d", placement),
        injected(),
        name,
        "a failed commit did not answer the store's error",
    )
    check(r.snapshot() == before, name, "a failed commit wrote")
    expect_mark(
        get_mark_ok(r.jobs, failing, name, "reads"),
        failing_mark,
        name,
        "a failed commit changed the mark",
    )

    expect_refused(
        _place_with_err(r, id, "host-e", placement),
        JobStoreError.unexpected_state(id, JobState.Queued, JobState.Placed),
        name,
        "a placed job was placed again",
    )
    check(r.snapshot() == before, name, "a refused placement wrote")


def a_placement_that_drops_a_mark_loses_to_a_change_of_the_job_or_the_mark[
    B: Backend
](backend: B) raises:
    """A placement that drops a mark is stale, and writes neither row, when the
    mark it read changed, when a mark appeared for a job that had none, or
    when the job changed. Catches a store that applies the job's put and then
    fails the mark's precondition, leaving the job placed with its mark."""
    var name = String(
        "a_placement_that_drops_a_mark_loses_to_a_change_of_the_job_or_the_mark"
    )
    var r = make_rig(backend)
    var placement = engine_placement()
    var rewritten = marked(r, "pr-rewritten")[0].copy()
    var key = mark_key(rewritten)
    var row = _value_of(r, key)
    r.store[].before_next(rewrite(r, key))
    var answer = _place_with_err(r, rewritten, "host-a", placement)
    expect_opt_eq(
        state_of(r.jobs, rewritten),
        Optional[JobState](JobState.Queued),
        name,
        "the job was placed without its mark's delete",
    )
    expect_refused(
        answer,
        JobStoreError.stale(rewritten),
        name,
        "a placement over a changed mark was not stale",
    )
    check(
        _same_value(_value_of(r, key), row),
        name,
        "the mark was deleted without the placement",
    )
    _no_allocation(r, rewritten, name)

    var plain = r.queue_spec("pr-plain", whole_host_spec())
    var made = _now(r)
    var raced = MarkRecord.new(plain.copy(), host("host-b"), made, made)
    r.store[].before_next(Hook.put_mark(raced))
    expect_refused(
        _place_with_err(r, plain, "host-a", placement),
        JobStoreError.stale(plain),
        name,
        "a placement that a new mark raced was not stale",
    )
    expect_opt_eq(
        state_of(r.jobs, plain),
        Optional[JobState](JobState.Queued),
        name,
        "the job was placed over a new mark",
    )
    expect_mark(
        get_mark_ok(r.jobs, plain, name, "reads"),
        raced,
        name,
        "the other writer's mark was lost",
    )
    _no_allocation(r, plain, name)

    var ended = marked(r, "pr-ended")[0].copy()
    r.store[].before_next(Hook.end_job(ended, cancelled()))
    expect_refused(
        _place_with_err(r, ended, "host-a", placement),
        JobStoreError.stale(ended),
        name,
        "a placement over an ended job was not stale",
    )
    expect_opt_eq(
        state_of(r.jobs, ended),
        Optional[JobState](JobState.Cancelled),
        name,
        "the other writer's end was lost",
    )
    _no_allocation(r, ended, name)


def a_cancel_of_a_queued_job_drops_its_mark_in_the_same_commit[
    B: Backend
](backend: B) raises:
    """The cancel of a queued job also deletes its mark, in the same commit: a
    cancel of a marked job is one commit that ends the job and deletes the
    mark; of an unmarked job it writes as it did and checks the mark absent; a
    failed commit writes nothing; and the cancel of a placed job is the intent
    alone and leaves a mark it finds. Catches a store that applies the job's
    end and then fails the mark's precondition, leaving the job cancelled with
    its mark."""
    var name = String("a_cancel_of_a_queued_job_drops_its_mark_in_the_same_commit")
    var r = make_rig(backend)
    var pair = marked(r, "cm-rewritten")
    var rewritten = pair[0].copy()
    var mark = pair[1].copy()
    var key = mark_key(rewritten)
    var row = _value_of(r, key)
    r.store[].before_next(rewrite(r, key))
    var answer = _cancel_err(r, rewritten)
    expect_opt_eq(
        state_of(r.jobs, rewritten),
        Optional[JobState](JobState.Queued),
        name,
        "the job was cancelled without its mark's delete",
    )
    expect_refused(
        answer,
        JobStoreError.stale(rewritten),
        name,
        "a cancel over a changed mark was not stale",
    )
    check(
        _same_value(_value_of(r, key), row),
        name,
        "the mark was deleted without the cancel",
    )

    var before = r.snapshot()
    r.store[].fail_next()
    expect_refused(
        _cancel_err(r, rewritten),
        injected(),
        name,
        "a failed commit did not answer the store's error",
    )
    check(r.snapshot() == before, name, "a failed commit wrote")
    expect_mark(
        get_mark_ok(r.jobs, rewritten, name, "reads"),
        mark,
        name,
        "a failed commit changed the mark",
    )

    r.tick()
    var commits = _txns(r)
    var asked: JobRecord
    try:
        asked = r.jobs.request_cancel(rewritten)
    except e:
        raise Error(name + ": a queued job is cancelled: " + String(e))
    expect_eq(
        _txns(r),
        commits + 1,
        name,
        "the cancel and the mark's delete took other than one commit",
    )
    check(
        asked.state == JobState.Cancelled and asked.cancel_requested,
        name,
        "the job is not cancelled with the intent recorded",
    )
    var stored = read_job(r, name, rewritten)
    check(
        stored is not None and stored.value() == asked,
        name,
        "the stored job is not the one cancelled",
    )
    check(
        get_mark_ok(r.jobs, rewritten, name, "reads") is None,
        name,
        "the mark of the cancelled job is left",
    )

    var plain = r.queue_spec("cm-plain", whole_host_spec())
    commits = _txns(r)
    var cancelled_plain: JobRecord
    try:
        cancelled_plain = r.jobs.request_cancel(plain)
    except e:
        raise Error(name + ": cancelled: " + String(e))
    check(
        _txns(r) == commits + 1 and cancelled_plain.state == JobState.Cancelled,
        name,
        "the cancel of an unmarked job took other than one commit",
    )
    check(r.raw(mark_key(plain)) is None, name, "a mark was made")

    var late = r.queue_spec("cm-late", whole_host_spec())
    var now = _now(r)
    var raced = MarkRecord.new(late.copy(), host("host-b"), now, now)
    r.store[].before_next(Hook.put_mark(raced))
    expect_refused(
        _cancel_err(r, late),
        JobStoreError.stale(late),
        name,
        "a cancel that a new mark raced was not stale",
    )
    expect_opt_eq(
        state_of(r.jobs, late),
        Optional[JobState](JobState.Queued),
        name,
        "the job was cancelled over a new mark",
    )
    expect_mark(
        get_mark_ok(r.jobs, late, name, "reads"),
        raced,
        name,
        "the other writer's mark was lost",
    )

    var placed = placed_whole(r, "cm-placed")[0].copy()
    now = _now(r)
    var leftover = MarkRecord.new(placed.copy(), host("host-a"), now, now)
    var encoded: List[UInt8]
    try:
        encoded = encode_mark(leftover)
    except e:
        raise Error(name + ": encodes: " + String(e))
    r.put_raw(mark_key(placed), encoded^)
    var intent: JobRecord
    try:
        intent = r.jobs.request_cancel(placed)
    except e:
        raise Error(name + ": an intent: " + String(e))
    check(
        intent.state == JobState.Placed and intent.cancel_requested,
        name,
        "the cancel of a placed job is not an intent",
    )
    expect_mark(
        get_mark_ok(r.jobs, placed, name, "reads"),
        leftover,
        name,
        "the cancel of a placed job touched its mark",
    )


struct _Start(Copyable, Movable):
    """What `start_untainted` answered: the state the job moved to, or the
    error it raised."""

    # The error the start raised; none when it did not.
    var error: Optional[JobStoreError]
    # The state of the job the start answered; none when it raised.
    var state: Optional[JobState]

    def __init__(out self, error: Optional[JobStoreError], state: Optional[JobState]):
        """A start's answer."""
        self.error = error.copy()
        self.state = state.copy()


def _start[
    B: Backend
](r: Rig[B], id: JobId, on: HostId) -> _Start:
    """`jobs.start_untainted(id, on)` as the state it answered or the error it
    raised."""
    try:
        var job = r.jobs.start_untainted(id, on)
        return _Start(Optional[JobStoreError](), Optional[JobState](job.state))
    except e:
        return _Start(Optional[JobStoreError](e.copy()), Optional[JobState]())


def _bytes(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def a_whole_host_start_refuses_a_host_a_row_holds_tainted[
    B: Backend
](backend: B) raises:
    """A placed whole-host job is started (`start_untainted`) only on a host no
    row holds tainted: a host whose binding holds a taint, or that has a
    `taint/<host>` row, is refused as tainted and nothing is written; a binding
    that cannot be read is corrupt; a taint stored in the binding between the
    start's reads and its commit makes it stale, the job still placed; a host
    whose binding holds no taint, or that has no binding, takes the start, the
    job starting with its start queued for the host. Catches a start that
    judges the host by its reads and not its commit, by one of the two rows
    only, or by neither."""
    var name = String("a_whole_host_start_refuses_a_host_a_row_holds_tainted")
    var r = make_rig(backend)
    var id = placed_whole(r, "st-a")[0].copy()
    var a = host("host-a")
    var binding = binding_key(a)
    var taint_value = _bytes('{"version":1,"taint_reason":"residue"}')
    var clean_value = _bytes('{"version":1,"taint_reason":null}')

    r.put_raw(binding, taint_value.copy())
    var before = r.snapshot()
    expect_refused(
        _start(r, id, a).error,
        JobStoreError.host_tainted(id, a),
        name,
        "a binding's taint did not refuse",
    )
    check(r.snapshot() == before, name, "a refusal wrote")

    r.put_raw(binding, _bytes("not json"))
    expect_refused(
        _start(r, id, a).error,
        JobStoreError.corrupt(binding, DecodeError.bad_value(0)),
        name,
        "an unreadable binding did not refuse",
    )

    r.put_raw(binding, clean_value.copy())
    var taint_row = taint_key(a)
    r.put_raw(taint_row, _bytes("a host job"))
    before = r.snapshot()
    expect_refused(
        _start(r, id, a).error,
        JobStoreError.host_tainted(id, a),
        name,
        "a taint row did not refuse",
    )
    check(r.snapshot() == before, name, "a refusal wrote")
    r.delete_raw(taint_row)

    r.store[].before_next(Hook.put(binding, taint_value^))
    expect_refused(
        _start(r, id, a).error,
        JobStoreError.stale(id),
        name,
        "a taint stored before the commit did not make the start stale",
    )
    expect_opt_eq(
        state_of(r.jobs, id),
        Optional[JobState](JobState.Placed),
        name,
        "the stale start moved the job",
    )

    r.put_raw(binding, clean_value^)
    var started = _start(r, id, a)
    check(
        started.error is None
        and started.state is not None
        and started.state.value() == JobState.Starting,
        name,
        "a clean host refused the start",
    )
    var queued: Int
    try:
        queued = len(r.jobs.dispatch_queue(a))
    except e:
        raise Error(name + ": reads: " + String(e))
    expect_eq(queued, 1, name, "the start was not queued for the host")

    var other = r.queue_spec("st-b", whole_host_spec())
    var b = host("host-b")
    _ = _place_with(
        r, other, "host-b", engine_placement(), name, "a queued whole-host job is placed"
    )
    var second = _start(r, other, b)
    check(
        second.error is None
        and second.state is not None
        and second.state.value() == JobState.Starting,
        name,
        "a host with no binding refused",
    )
