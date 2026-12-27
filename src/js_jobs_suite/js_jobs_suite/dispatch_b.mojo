# =============================================================================
# dispatch_b.mojo: the dispatch queue, second half: the stop an end leaves, an
# end that loses to a claim, the sweep, rows of another build and failed
# claims.
#
# The port of the last five checks of crates/js-jobs/src/suite/dispatch.rs
# (the first five are in dispatch_a.mojo, the helpers in
# dispatch_support.mojo): an end leaves a stop exactly where the start may have
# reached the host and no start behind, the retention sweep deletes a job's
# messages with its row, a message of another build is read or left, and a
# claim or an acknowledgement that fails changes nothing and says so.
#
# Differences from the Rust code:
# - A `Duration` is a `UInt64` of nanoseconds (`LEASE_NS`).
# - The closures given to `before_next` are `Hook` values: the one that
#   acknowledges a start is `Hook.ack_dispatch(.., want=1)` (it fails unless it
#   deleted one message) and the one that claims is
#   `Hook.claim_dispatch(.., want=1)`; the second server they use is opened
#   when they run.
# - Rust's `&|_| Vec::new()` given to `fail_prepare_with` is `NoRows`.
# - `rig.snapshot().0` is `rig.snapshot().rows`.
# - Rust compares `Result`s with `assert_eq!(.., Err(injected()))`; a refusal
#   is an `Optional[JobStoreError]` compared with `expect_refused`
#   (host_support.mojo).
# - An error that a helper of the harness raises (Rust's `expect`) reaches the
#   caller of a check as `"<check name>: <text>"`.
# =============================================================================

from js_jobs.codec.dispatch_fields import encode_dispatch
from js_jobs.codec.fixtures import LATER_FORMAT, field_of, set_field
from js_jobs.error import JobStoreError
from js_jobs.ids import AllocationId
from js_jobs.keys import dispatch as dispatch_key
from js_jobs.keys import dispatch_prefix
from js_jobs.record import Booked
from js_jobs.result import JobEnd
from js_jobs.states import DispatchKind, EndReason, JobState, StartFailure
from js_jobs.store.jobs import NoRows
from js_jobs.store.whole_prepare import FailedPrepare
from js_state import Entry
from js_state_conformance import Backend
from js_types import HostId, JobId

from .common_attempts import job_of, messages_of
from .common_whole import engine_placement, injected, placed_whole, requeue_with
from .cordons_support import named
from .dispatch_support import (
    LEASE_NS,
    ack,
    acks_of,
    allocations,
    cancel,
    claim_all,
    claim_by,
    expect_ids,
    expect_messages,
    messages,
    no_messages,
    only,
    placed_on,
    queue,
    start,
)
from .fixtures import cancelled, exited, host, output
from .harness import Rig
from .harness import rig as make_rig
from .hooks import Hook
from .host_support import expect_refused
from .say import check, expect_eq


def _bytes(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _end[
    B: Backend
](rig: Rig[B], id: JobId, var end: JobEnd, what: String) raises:
    """`end_job` of `id` as `end` says; raises `what` and the refusal
    otherwise."""
    try:
        _ = rig.jobs.end_job(id, end^)
    except e:
        raise Error(what + ": " + String(e))


def _end_and_free[
    B: Backend
](
    rig: Rig[B], id: JobId, var end: JobEnd, reason: EndReason, what: String
) raises:
    """`end_and_free` of `id`; raises `what` and the refusal otherwise."""
    try:
        _ = rig.jobs.end_and_free(id, end^, reason)
    except e:
        raise Error(what + ": " + String(e))


def _fail_prepare[
    B: Backend
](rig: Rig[B], id: JobId, failed: FailedPrepare, what: String) raises:
    """`fail_prepare_with` of `id` that writes no row beside it; raises `what`
    and the refusal otherwise."""
    var beside = NoRows()
    try:
        _ = rig.jobs.fail_prepare_with(id, failed, beside)
    except e:
        raise Error(what + ": " + String(e))


def _ack_start_before_the_commit[B: Backend](rig: Rig[B], allocation: AllocationId):
    """Arms the acknowledgement of the start of `allocation` by a second server
    just before the next commit: the dispatch poll's acknowledgement beside the
    heartbeat that reports the start refused."""
    rig.store[].before_next(
        Hook.ack_dispatch(host("host-a"), acks_of(start(allocation)), want=1)
    )


def _the_stop_where_it_may_have_arrived[B: Backend](backend: B, name: String) raises:
    var rig = make_rig(backend)
    var a = host("host-a")
    var stop = messages(DispatchKind.Stop, False)

    var never_made = placed_on(rig, "e-never", "host-a")
    var never = never_made[0].copy()
    cancel(rig, never, "asks")
    expect_messages(
        messages_of(rig, never),
        no_messages(),
        name,
        "cancel of a start never sent",
    )
    _end_and_free(rig, never, cancelled(), EndReason.Cancelled, "ends")
    expect_messages(
        messages_of(rig, never),
        no_messages(),
        name,
        "the end after a decided cancel",
    )

    var sent_made = placed_on(rig, "e-sent", "host-a")
    var sent = sent_made[0].copy()
    _ = claim_all(rig)
    cancel(rig, sent, "asks")
    expect_messages(
        messages_of(rig, sent), stop, name, "cancel of a start handed out"
    )
    var reported = JobEnd.cancelled(Optional[Int32](Int32(143)), output())
    _end(rig, sent, reported^, "ends")
    expect_messages(messages_of(rig, sent), stop, name, "a second stop")

    var acked_made = placed_on(rig, "e-acked", "host-a")
    var acked = acked_made[0].copy()
    _ = claim_all(rig)
    _ = ack(rig, a, acks_of(start(acked_made[1])))
    cancel(rig, acked, "asks")
    expect_messages(
        messages_of(rig, acked),
        stop,
        name,
        "cancel of a start acknowledged",
    )

    var refused_made = placed_on(rig, "e-refused", "host-a")
    var refused = refused_made[0].copy()
    _ = claim_all(rig)
    _ack_start_before_the_commit(rig, refused_made[1])
    _end(
        rig,
        refused,
        JobEnd.failed_to_start(StartFailure.AgentRefused),
        "not stale",
    )
    expect_messages(
        messages_of(rig, refused),
        no_messages(),
        name,
        "a refusal the host reported beside its acknowledgement",
    )
    check(
        job_of(rig, refused).state
        == JobState.failed_to_start(StartFailure.AgentRefused),
        name,
        "the refused job is not failed to start",
    )
    var raced_made = placed_on(rig, "e-raced", "host-a")
    var raced = raced_made[0].copy()
    _ = claim_all(rig)
    _ack_start_before_the_commit(rig, raced_made[1])
    cancel(rig, raced, "not stale")
    expect_messages(
        messages_of(rig, raced),
        stop,
        name,
        "a cancel beside the acknowledgement of its start",
    )

    var late_made = placed_on(rig, "e-late", "host-a")
    var late = late_made[0].copy()
    _ = claim_all(rig)
    _end(rig, late, JobEnd.failed_to_start(StartFailure.StartTimeout), "ends")
    expect_messages(messages_of(rig, late), stop, name, "a start timeout")

    var waited_made = placed_on(rig, "e-waited", "host-a")
    var waited = waited_made[0].copy()
    _end(rig, waited, JobEnd.failed_to_start(StartFailure.StartTimeout), "ends")
    expect_messages(
        messages_of(rig, waited),
        no_messages(),
        name,
        "a timeout of a start never sent",
    )

    var running = rig.running("e-reported")
    cancel(rig, running, "asks")
    expect_messages(
        messages_of(rig, running),
        stop,
        name,
        "cancel of a running job whose start went by the heartbeat",
    )
    _end_and_free(rig, running, JobEnd.lost(), EndReason.HostAbsent, "loses")
    expect_messages(
        messages_of(rig, running), stop, name, "a second stop at its loss"
    )

    var ran = rig.running("e-ran")
    _ = claim_all(rig)
    _end(rig, ran, exited(0), "ends")
    expect_messages(
        messages_of(rig, ran),
        no_messages(),
        name,
        "an exit the host reported",
    )

    var lost_made = placed_on(rig, "e-lost", "host-a")
    var lost = lost_made[0].copy()
    _ = claim_all(rig)
    _ = ack(rig, a, acks_of(start(lost_made[1])))
    _end_and_free(rig, lost, JobEnd.lost(), EndReason.HostAbsent, "loses")
    expect_messages(messages_of(rig, lost), stop, name, "a loss")

    var earlier = rig.running("e-earlier")
    var kept = queue(rig, "host-a")
    for i in range(len(kept)):
        if kept[i].job == earlier:
            rig.delete_raw(
                dispatch_key(
                    kept[i].host, kept[i].queued_at, kept[i].allocation_id, kept[i].kind
                )
            )
    cancel(rig, earlier, "asks")
    expect_messages(
        messages_of(rig, earlier),
        stop,
        name,
        "a job an earlier release placed",
    )

    var whole = placed_whole(rig, "e-whole")
    cancel(rig, whole[0], "asks")
    expect_messages(
        messages_of(rig, whole[0]),
        no_messages(),
        name,
        "a whole-host job not yet starting",
    )
    var failed = placed_whole(rig, "e-failed")
    var last = requeue_with(rig, 3)
    last.terminal = True
    _fail_prepare(rig, failed[0], last, "fails")
    expect_messages(
        messages_of(rig, failed[0]),
        no_messages(),
        name,
        "a failed prepare",
    )

    var requeued = placed_whole(rig, "e-requeued")
    _fail_prepare(rig, requeued[0], requeue_with(rig, 1), "requeues")
    try:
        _ = rig.jobs.place_with(
            requeued[0], host("host-a"), Booked.whole_host(), engine_placement()
        )
    except e:
        raise Error("placed again: " + String(e))
    expect_messages(
        messages_of(rig, requeued[0]),
        no_messages(),
        name,
        "a requeued whole-host job",
    )


def an_end_leaves_a_stop_only_where_the_start_may_have_reached_the_host[
    B: Backend
](backend: B) raises:
    """Each way a job ends, or its cancel is asked for, leaves its host's queue
    as the start's fate says: a start never handed out is deleted and nothing
    is sent; a start handed out, one of a job the host reports running (the
    heartbeat's reply carried it), or one acknowledged (or never queued, by an
    earlier release) for a job whose start was due, is replaced by one stop; an
    end the host reported sends none; a cancel already decided sends no second
    stop; a whole-host job not yet starting sends none. A start handed out that
    the agent acknowledges between the end's read and its commit (the dispatch
    poll's acknowledgement beside the heartbeat that reports the start refused)
    changes none of it: the end commits. Catches an orphan start, a stop for a
    job that never reached its host or that the host already ended, two stops,
    and an end that is stale for an acknowledgement of a start it found handed
    out."""
    var name = String(
        "an_end_leaves_a_stop_only_where_the_start_may_have_reached_the_host"
    )
    try:
        _the_stop_where_it_may_have_arrived(backend, name)
    except e:
        raise named(name, String(e))


def _stale_end[B: Backend](backend: B, name: String) raises:
    var rig = make_rig(backend)
    var made = placed_on(rig, "s-race", "host-a")
    var id = made[0].copy()
    rig.store[].before_next(
        Hook.claim_dispatch(host("host-a"), "server-2", LEASE_NS, want=1)
    )
    var raced = Optional[JobStoreError]()
    try:
        _ = rig.jobs.request_cancel(id)
    except e:
        raced = Optional[JobStoreError](e.copy())
    expect_refused(raced, JobStoreError.stale(id), name, "the cancel that lost")
    check(
        not job_of(rig, id).cancel_requested,
        name,
        "the stale cancel was written",
    )
    expect_messages(
        messages_of(rig, id),
        messages(DispatchKind.Start, True),
        name,
        "the start handed out",
    )
    cancel(rig, id, "asks again")
    expect_messages(
        messages_of(rig, id),
        messages(DispatchKind.Stop, False),
        name,
        "the stop after the second ask",
    )


def an_end_that_loses_to_a_claim_of_its_start_is_stale[B: Backend](backend: B) raises:
    """An end that read its job's start as never handed out loses to a server
    that hands it out before the end commits: the end is stale and writes
    nothing, so the start is not deleted without a stop; asked again, it sends
    the stop. Catches a start deleted at no precondition."""
    var name = String("an_end_that_loses_to_a_claim_of_its_start_is_stale")
    try:
        _stale_end(backend, name)
    except e:
        raise named(name, String(e))


def _swept[B: Backend](backend: B, name: String) raises:
    var rig = make_rig(backend)
    var gone_made = placed_on(rig, "r-gone", "host-a")
    var gone = gone_made[0].copy()
    _ = claim_all(rig)
    cancel(rig, gone, "asks")
    _end(rig, gone, cancelled(), "ends")
    var kept_made = placed_on(rig, "r-kept", "host-a")
    var kept = kept_made[0].copy()
    expect_messages(
        messages_of(rig, gone),
        messages(DispatchKind.Stop, False),
        name,
        "the stop of the ended job",
    )
    rig.clock.advance_ns(rig.jobs.retention().window_ns())
    var swept = List[JobId]()
    try:
        swept = rig.jobs.tick()
    except e:
        raise Error("ticks: " + String(e))
    check(len(swept) == 1 and swept[0] == gone, name, "the sweep deleted the ended job")
    expect_messages(
        messages_of(rig, gone),
        no_messages(),
        name,
        "a swept job's stop was kept",
    )
    expect_messages(
        messages_of(rig, kept),
        messages(DispatchKind.Start, False),
        name,
        "the start of the job kept",
    )


def the_sweep_deletes_a_jobs_messages_with_its_row[B: Backend](backend: B) raises:
    """The retention sweep deletes a job's messages, handed out or not, in the
    commit that deletes its row, and leaves another job's. Catches a stop no
    agent ever acknowledged kept forever."""
    var name = String("the_sweep_deletes_a_jobs_messages_with_its_row")
    try:
        _swept(backend, name)
    except e:
        raise named(name, String(e))


def _another_build[B: Backend](backend: B, name: String) raises:
    var rig = make_rig(backend)
    var a = host("host-a")
    var made = placed_on(rig, "c-old", "host-a")
    var id = made[0].copy()
    var allocation = made[1]
    var stored = queue(rig, "host-a")[0].copy()
    var key = dispatch_key(a, stored.queued_at, allocation, DispatchKind.Start)
    var bare: List[UInt8]
    try:
        bare = encode_dispatch(stored)
    except e:
        raise Error("encodes: " + String(e))
    check(
        field_of(bare, 6) is None,
        name,
        "the earlier build's row has no start body",
    )
    var later = set_field(bare, 77, _bytes("later"))
    check(later is not None, name, "the row parses")
    rig.put_raw(key, later.value())
    var claimed = claim_all(rig)
    expect_ids(allocations(claimed), only(allocation), name, "the row of a later field is handed out")
    var row = rig.raw(key)
    check(row is not None, name, "kept")
    var field = field_of(row.value().value, 77)
    check(
        field is not None and field.value() == _bytes("later"),
        name,
        "the later field",
    )

    var unreadable = dispatch_prefix(a) + "99999999999999999999-x-start"
    var format_only = List[UInt8]()
    format_only.append(LATER_FORMAT)
    rig.put_raw(unreadable, format_only)
    var elsewhere = dispatch_prefix(a) + "00000000000000000000-y-stop"
    rig.put_raw(elsewhere, bare)
    rig.clock.advance_ns(LEASE_NS + LEASE_NS)
    expect_ids(
        allocations(claim_all(rig)),
        only(allocation),
        name,
        "the message is handed out again beside the rows it cannot read",
    )
    _ = ack(rig, a, acks_of(start(allocation)))
    cancel(rig, id, "asks")
    var unread = rig.raw(unreadable)
    check(
        unread is not None and unread.value().value == format_only,
        name,
        "the row of a later format was changed",
    )
    var other_key = rig.raw(elsewhere)
    check(
        other_key is not None and other_key.value().value == bare,
        name,
        "the row under another message's key was changed",
    )
    expect_messages(
        messages_of(rig, id),
        messages(DispatchKind.Stop, False),
        name,
        "the stop after the cancel",
    )


def a_dispatch_row_of_another_build_is_read_or_left[B: Backend](backend: B) raises:
    """A message an earlier build wrote, without the optional fields, is handed
    out; one with a field a later build adds is handed out and keeps the field;
    one a later build wrote in a format this build cannot read, and one under
    another message's key, are left as they are by every claim, acknowledgement
    and end. Catches a release that cannot deliver what the release before
    queued, and one that drops or deletes what the release after wrote."""
    var name = String("a_dispatch_row_of_another_build_is_read_or_left")
    try:
        _another_build(backend, name)
    except e:
        raise named(name, String(e))


def _rows_of[B: Backend](rig: Rig[B]) raises -> List[Entry]:
    """Every row of the store, in key order."""
    return rig.snapshot().rows.copy()


def _claim_refusal[
    B: Backend
](rig: Rig[B], on: HostId, claimer: String) -> Optional[JobStoreError]:
    """The refusal of a claim of the messages of `on`, if it was refused."""
    try:
        _ = rig.jobs.claim_dispatch(on, claimer, LEASE_NS)
        return Optional[JobStoreError]()
    except e:
        return Optional[JobStoreError](e.copy())


def _ack_refusal[
    B: Backend
](rig: Rig[B], on: HostId, allocation: AllocationId) -> Optional[JobStoreError]:
    """The refusal of the acknowledgement of the start of `allocation`, if it
    was refused."""
    try:
        _ = rig.jobs.ack_dispatch(on, acks_of(start(allocation)))
        return Optional[JobStoreError]()
    except e:
        return Optional[JobStoreError](e.copy())


def _failed_claim[B: Backend](backend: B, name: String) raises:
    var rig = make_rig(backend)
    var a = host("host-a")
    var made = placed_on(rig, "f-one", "host-a")
    var allocation = made[1]
    var before = _rows_of(rig)
    rig.store[].fail_next_decision_get()
    expect_refused(
        _claim_refusal(rig, a, "server-1"),
        injected(),
        name,
        "a failed read inside the claim",
    )
    check(_rows_of(rig) == before, name, "a failed claim wrote")
    rig.store[].fail_clock(True)
    var failed = _claim_refusal(rig, a, "server-1")
    rig.store[].fail_clock(False)
    expect_refused(failed, injected(), name, "a claim without the store's clock")
    check(_rows_of(rig) == before, name, "a claim without the clock wrote")

    expect_eq(
        len(claim_all(rig)),
        1,
        name,
        "the claim after the failures",
    )
    var held = _rows_of(rig)
    rig.store[].fail_next()
    expect_refused(
        _ack_refusal(rig, a, allocation),
        injected(),
        name,
        "a failed acknowledgement",
    )
    check(_rows_of(rig) == held, name, "a failed acknowledgement deleted")
    expect_eq(
        ack(rig, a, acks_of(start(allocation))),
        1,
        name,
        "the acknowledgement after the failure",
    )


def a_failed_claim_or_ack_changes_nothing_and_says_so[B: Backend](backend: B) raises:
    """A claim whose read of its message fails inside its transaction, or whose
    store clock cannot be read, answers the failure and hands out nothing; an
    acknowledgement whose commit fails deletes nothing. Catches a failure taken
    for an empty queue, and a message lost to a failed write."""
    var name = String("a_failed_claim_or_ack_changes_nothing_and_says_so")
    try:
        _failed_claim(backend, name)
    except e:
        raise named(name, String(e))
