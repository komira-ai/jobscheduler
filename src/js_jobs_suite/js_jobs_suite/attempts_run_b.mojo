# =============================================================================
# attempts_run_b.mojo: the checks of what a retry writes and stops, and of how
# a placement counts attempts.
#
# The port of the fifth to the eighth checks of
# crates/js-jobs/src/suite/attempts_run.rs
# (a_retry_queues_the_next_attempt_with_its_counts_reset_and_its_host_barred,
# a_retry_keeps_files_and_sets_no_retention_end,
# a_retry_stops_its_start_only_where_the_server_decided_its_end and
# a_placement_after_a_retry_counts_the_next_attempt_and_a_requeue_does_not).
# The helpers are those of attempts_run_a.mojo.
#
# Differences from the Rust code:
# - A check is generic over the back end (`B: Backend`) and raises an `Error`
#   that starts with the check's name.
# - The cases of the stop check are a list of `_StopCase` values where Rust
#   iterates an array of tuples; the attempt rows of the placement check are
#   read in a loop where Rust maps an array.
# - Rust's `assert_eq!` of a `Result` is the `Optional[JobStoreError]` of a
#   helper; the `history` function passed to `fail_prepare_with` and
#   `requeue_held` is `HistoryRows`.
# =============================================================================

from js_jobs import keys
from js_jobs._eq import _list_eq, _opt_eq
from js_jobs._ordered import OrderedMap, OrderedSet
from js_jobs.attempt import AttemptRecord, AttemptRow
from js_jobs.error import JobStoreError
from js_jobs.record import Booked
from js_jobs.callback import CallbackStatus
from js_jobs.states import (
    AllocationStep,
    AttemptOutcome,
    DispatchKind,
    EndReason,
    Exclusion,
    JobState,
    ResultReason,
    StartFailure,
)
from js_jobs.store.held import RequeuedFor
from js_state import StoreTime
from js_state_conformance import Backend
from js_types import HostId, JobEventKind, JobId, QueueCode, QueueNote

from .attempts_run_a import (
    HistoryRows,
    ended_ok,
    freed_ok,
    keys_under,
    moved_ok,
    placed_ok,
    retried_ok,
)
from .common_attempts import (
    MessageOf,
    allocation_of,
    job_of,
    messages_of,
    now_of,
    place_and_run,
    refused_as,
    running_spec,
    timed_out,
)
from .common_whole import (
    engine_placement,
    later,
    placed_whole,
    queue_of,
    requeue_with,
)
from .fixtures import attempt_end, exited, first_ended, full_spec, host, secs, share
from .harness import Rig, rig
from .say import check, expect_eq, expect_opt_eq


def _replace[B: Backend](rg: Rig[B], id: JobId) raises:
    """Ticks and places the whole-host job `id` on `host-a` as the engine
    does."""
    rg.tick()
    var placement = engine_placement()
    try:
        _ = rg.jobs.place_with(
            id, host("host-a"), Booked.whole_host(), placement^
        )
    except e:
        raise Error("the job is placed: " + String(e))


def _start[B: Backend](rg: Rig[B], id: JobId) raises:
    """Moves the job `id` from placed to starting."""
    _ = moved_ok(rg, id, JobState.Placed, JobState.Starting, "placed to starting")


def _fail_prepare[B: Backend](rg: Rig[B], id: JobId, count: UInt32) raises:
    """A failed prepare of the whole-host job `id`, `count` failures so far."""
    var failed = requeue_with(rg, count)
    var beside = HistoryRows()
    try:
        _ = rg.jobs.fail_prepare_with(id, failed, beside)
    except e:
        raise Error("a failed prepare requeues: " + String(e))


def _requeue_held[
    B: Backend
](rg: Rig[B], id: JobId, refused: RequeuedFor, what: String) raises:
    """The requeue of the job `id` after the refusal `refused` of its start."""
    var requeue = refused_as(rg, refused)
    var beside = HistoryRows()
    try:
        _ = rg.jobs.requeue_held(id, requeue^, beside)
    except e:
        raise Error(what + ": " + String(e))


def _attempt_row[
    B: Backend
](rg: Rig[B], id: JobId, number: UInt32, what: String) raises -> Optional[AttemptRow]:
    """The row of attempt `number` of the job `id`."""
    try:
        return rg.jobs.attempt_row(id, number)
    except e:
        raise Error(what + ": " + String(e))


def a_retry_queues_the_next_attempt_with_its_counts_reset_and_its_host_barred[
    B: Backend
](backend: B) raises:
    """A retry of a running whole-host job that was refused and requeued before
    (a failed prepare, a held, a capacity and an input refusal) is one commit
    that answers, and stores, the job as queued with no host and no placement
    or start time, no result, its failed prepares and refusals none, its host's
    bar of an hour kept (it outlasts the retry's own) and its other bars kept,
    its next placement not before the time given, its attempt number the same,
    the attempt in its history as retried and its row written, its place in the
    queue and every index right and its allocation releasing. Catches a retry
    that keeps the refusal counts of the attempt before, shortens or drops a
    bar, or leaves the job out of the queue index."""
    var name = String(
        "a_retry_queues_the_next_attempt_with_its_counts_reset_and_its_host_barred"
    )
    var rg = rig(backend)
    var made = placed_whole(rg, "rt-whole")
    var id = made[0].copy()
    rg.tick()
    _fail_prepare(rg, id, 1)
    _replace(rg, id)
    _start(rg, id)
    _requeue_held(rg, id, RequeuedFor.Held, "a held refusal requeues")
    _replace(rg, id)
    _start(rg, id)
    _requeue_held(rg, id, RequeuedFor.Capacity, "a capacity refusal requeues")
    _replace(rg, id)
    _start(rg, id)
    _requeue_held(rg, id, RequeuedFor.Input, "an input refusal requeues")
    _replace(rg, id)
    _start(rg, id)
    _ = moved_ok(rg, id, JobState.Starting, JobState.Running, "starting to running")
    rg.tick()
    var after = rg.queue("rt-after")
    rg.tick()

    var before = job_of(rg, id)
    var one_host = List[HostId]()
    one_host.append(host("host-a"))
    check(
        before.failed_prepares == 1
        and _list_eq(before.held_refusals, one_host)
        and _list_eq(before.capacity_refusals, one_host)
        and _list_eq(before.input_refusals, one_host),
        name,
        "the job holds no counts to reset",
    )
    var allocation = allocation_of(rg, id)
    var now = now_of(rg)
    var not_before = later(rg, 30)
    var end = attempt_end(
        AttemptOutcome.Failed,
        Optional[Int32](1),
        Optional[ResultReason](ResultReason.Exit),
        None,
    )
    var commits = rg.store[].commit_stats().txns
    var queued = retried_ok(
        rg,
        id,
        end,
        not_before,
        "a running job with attempts left is retried",
    )
    expect_eq(
        rg.store[].commit_stats().txns,
        commits + 1,
        name,
        "the retry took other than one commit",
    )
    var expected = before.copy()
    expected.state = JobState.Queued
    expected.host = None
    expected.placed_at = None
    expected.started_at = None
    expected.result = None
    expected.start_failure_detail = None
    expected.failed_prepares = 0
    # The capacity refusal's bar of an hour outlasts the retry's.
    var host_a_bar = before.prepare_bars.get(host("host-a"))
    check(host_a_bar is not None, name, "the job bars host-a")
    var bars = OrderedMap[HostId, Exclusion]()
    _ = bars.insert(host("host-a"), host_a_bar.value())
    _ = bars.insert(host("host-x"), Exclusion.for_life())
    expected.prepare_bars = bars^
    expected.held_refusals = List[HostId]()
    expected.capacity_refusals = List[HostId]()
    expected.input_refusals = List[HostId]()
    expected.attempt = first_ended(before, now, end, True).waiting(not_before)
    var queue = before.queue.copy()
    var note = QueueNote(
        code=QueueCode.WaitingForRetry,
        detail=String(
            "attempt 1 on host host-a ended: it ended; attempt 2 may be placed"
            " in 30 s"
        ),
        event=Optional[JobEventKind](JobEventKind.RetryScheduled),
        host=Optional[HostId](host("host-a")),
        attempt=False,
    )
    _ = queue.apply(note, now)
    expected.queue = queue^
    check(queued == expected, name, "the job answered")
    check(job_of(rg, id) == expected, name, "the job stored")
    check(
        _opt_eq(
            queued.attempt.retry_not_before(), Optional[StoreTime](not_before)
        ),
        name,
        "the next placement's time",
    )
    expect_eq(queued.attempt.number(), UInt32(1), name, "the attempt number")
    var attempts = queued.attempt.history()
    check(
        len(attempts) > 0 and attempts[len(attempts) - 1].retried,
        name,
        "the attempt is not retried",
    )
    check(before.placed_at is not None, name, "a placed job")
    var row = _attempt_row(rg, id, 1, name + ": the attempt's row")
    var want_row = AttemptRow(
        host=host("host-a"), placed_at=before.placed_at.value(), ended_at=now
    )
    check(
        row is not None and row.value() == want_row,
        name,
        "the attempt's row",
    )
    var order = List[JobId]()
    order.append(id.copy())
    order.append(after.copy())
    check(
        queue_of(rg) == order,
        name,
        "the job is not in the queue at its place",
    )
    var released = allocation.copy()
    released.step = AllocationStep.Releasing
    check(allocation_of(rg, id) == released, name, "the allocation")
    var entries: OrderedSet[String]
    try:
        entries = rg.jobs.index_entries()
    except e:
        raise Error(name + ": reads the index entries: " + String(e))
    var scanned: OrderedSet[String]
    try:
        scanned = rg.jobs.index_by_scan()
    except e:
        raise Error(name + ": reads the index by a scan: " + String(e))
    check(entries == scanned, name, "the indexes differ from a scan")


def a_retry_keeps_files_and_sets_no_retention_end[B: Backend](backend: B) raises:
    """A retried job keeps the contents of its files (it has not ended, so they
    are not digests), has no retention end, no end time, no result and no entry
    in the due index, and its callback is not armed or answered: it reads as it
    did (the callback half belongs to the callback task, so only that none is
    reported is checked). When its next attempt ends the files become digests
    and the job is due. Catches a retry that digests the files the next attempt
    needs, or makes the job due for the sweep."""
    var name = String("a_retry_keeps_files_and_sets_no_retention_end")
    var rg = rig(backend)
    var id = running_spec(rg, "kf-job", full_spec())
    var files = job_of(rg, id).spec.files.copy()
    check(files.is_contents(), name, "the setup")
    var queued = retried_ok(rg, id, timed_out(), later(rg, 30), "the retry")
    check(queued.spec.files == files, name, "the files' contents")
    check(
        queued.retention_ends is None
        and queued.ended_at is None
        and queued.result is None,
        name,
        "the job ended",
    )
    check(len(keys_under(rg, String(keys.DUE))) == 0, name, "a due entry")
    var status: Optional[CallbackStatus]
    try:
        status = rg.jobs.callback_status(id)
    except e:
        raise Error(name + ": the callback: " + String(e))
    check(status is None, name, "the callback")
    check(job_of(rg, id) == queued, name, "the stored job")

    freed_ok(rg, id, EndReason.StartTimeout, "frees the allocation")
    place_and_run(rg, id)
    var ended = ended_ok(rg, id, exited(0), "the exit ends")
    check(
        ended.spec.files.is_digests(), name, "the files of the ended job"
    )
    expect_eq(
        len(keys_under(rg, String(keys.DUE))),
        1,
        name,
        "the ended job is not due",
    )


@fieldwise_init
struct _StopCase(Copyable, Movable):
    """One case of the stop check: how the attempt of a job ended, whether it
    ran, whether its start was handed out, and whether a stop is left."""

    # The job's name.
    var text: String
    # How the attempt ended.
    var end: AttemptRecord
    # Whether the job ran.
    var ran: Bool
    # Whether its start was handed out.
    var sent: Bool
    # Whether a stop for the start is left.
    var stopped: Bool


def _refused(failure: StartFailure) -> AttemptRecord:
    """The end of an attempt whose start the agent refused for `failure`."""
    var end = timed_out()
    end.start_failure = Optional[StartFailure](failure)
    end.start_failure_detail = Optional[String]("refused")
    return end^


def a_retry_stops_its_start_only_where_the_server_decided_its_end[
    B: Backend
](backend: B) raises:
    """A retry leaves, in the host's dispatch queue, a stop for the attempt's
    start only where the server decided the end and the start may have reached
    the host (a start timeout or a lost host of a start handed out or a job
    started), none for a timeout of a start never handed out, none for an end
    the host told (an agent's refusal, an input it could not read, a failure),
    and in every case the start message is deleted. Catches a retry that leaves
    a start for the host to run behind the next attempt, that stops a start a
    host refused, or that forgets the stop of a start the host has."""
    var name = String(
        "a_retry_stops_its_start_only_where_the_server_decided_its_end"
    )
    var rg = rig(backend)
    var lost = attempt_end(AttemptOutcome.HostLost, None, None, None)
    var failed = attempt_end(
        AttemptOutcome.Failed,
        Optional[Int32](1),
        Optional[ResultReason](ResultReason.Exit),
        None,
    )
    var stop = List[MessageOf]()
    stop.append(MessageOf(DispatchKind.Stop, False))
    # Name, how the attempt ended, whether it ran, whether its start was handed
    # out, its stop.
    var cases = List[_StopCase]()
    cases.append(_StopCase("sx-timeout-sent", timed_out(), False, True, True))
    cases.append(_StopCase("sx-timeout-unsent", timed_out(), False, False, False))
    cases.append(_StopCase("sx-lost-running", lost.copy(), True, False, True))
    cases.append(_StopCase("sx-lost-sent", lost.copy(), False, True, True))
    cases.append(
        _StopCase(
            "sx-refused", _refused(StartFailure.AgentRefused), True, True, False
        )
    )
    cases.append(
        _StopCase(
            "sx-input", _refused(StartFailure.InputUnavailable), True, True, False
        )
    )
    cases.append(_StopCase("sx-failed", failed.copy(), True, True, False))
    for i in range(len(cases)):
        ref one = cases[i]
        var text = one.text.copy()
        var id = rg.queue(text)
        if one.ran:
            place_and_run(rg, id)
        else:
            _ = placed_ok(rg, id, "host-a", "placed")
        if one.sent:
            try:
                _ = rg.jobs.claim_dispatch(host("host-a"), "server-1", secs(10))
            except e:
                raise Error("hands the start out: " + String(e))
        check(
            len(messages_of(rg, id)) == 1,
            name,
            text + " holds no start",
        )
        _ = retried_ok(rg, id, one.end, later(rg, 30), "the retry")
        var expected = List[MessageOf]()
        if one.stopped:
            expected = stop.copy()
        check(
            messages_of(rg, id) == expected,
            name,
            text + ": the start is left or the stop is wrong",
        )
        check(
            allocation_of(rg, id).step == AllocationStep.Releasing,
            name,
            text + ": the allocation",
        )


def _place_error[
    B: Backend
](rg: Rig[B], id: JobId, on: String) -> Optional[JobStoreError]:
    """The error placing the job `id` on `on` answers, None when it
    succeeds."""
    try:
        _ = rg.jobs.place(id, host(on), share())
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()


def a_placement_after_a_retry_counts_the_next_attempt_and_a_requeue_does_not[
    B: Backend
](backend: B) raises:
    """A job's first placement is attempt 1, and so is a placement after a
    requeue before its run (a failed whole-host prepare, a held refusal); after
    a retry the placement is refused while the allocation of the attempt before
    is not freed (one attempt at a time) and, once it is freed, counts attempt
    2, a requeue within it keeps 2, and a second retry and placement count 3,
    every attempt that ended keeping its row and the current one having none.
    Catches a requeue that counts as an attempt, a placement after a retry that
    does not, and two attempts of one job at once."""
    var name = String(
        "a_placement_after_a_retry_counts_the_next_attempt_and_a_requeue_does_not"
    )
    var rg = rig(backend)
    var id = rg.queue("pc-job")
    var placed = placed_ok(rg, id, "host-a", "placed")
    expect_eq(placed.attempt.number(), UInt32(1), name, "the first placement")
    _requeue_held(rg, id, RequeuedFor.Held, "a held refusal requeues")
    expect_eq(
        job_of(rg, id).attempt.number(), UInt32(1), name, "after a held refusal"
    )
    placed = placed_ok(rg, id, "host-a", "placed")
    expect_eq(placed.attempt.number(), UInt32(1), name, "after the requeue")

    var made = placed_whole(rg, "pc-whole")
    var whole = made[0].copy()
    try:
        _ = rg.jobs.requeue_failed_prepare(whole)
    except e:
        raise Error("a failed prepare requeues: " + String(e))
    var whole_placement = engine_placement()
    try:
        var again = rg.jobs.place_with(
            whole, host("host-a"), Booked.whole_host(), whole_placement^
        )
        placed = again[0].copy()
    except e:
        raise Error("placed: " + String(e))
    expect_eq(
        placed.attempt.number(),
        UInt32(1),
        name,
        "a whole-host job after a failed prepare",
    )

    _ = moved_ok(rg, id, JobState.Placed, JobState.Starting, "placed to starting")
    _ = moved_ok(rg, id, JobState.Starting, JobState.Running, "starting to running")
    rg.tick()
    var queued = retried_ok(rg, id, timed_out(), later(rg, 30), "the first retry")
    expect_eq(
        queued.attempt.number(), UInt32(1), name, "waiting after a retry"
    )
    var before = rg.snapshot()
    expect_opt_eq(
        _place_error(rg, id, "host-a"),
        Optional[JobStoreError](
            JobStoreError.allocation_held(id.copy(), AllocationStep.Releasing)
        ),
        name,
        "a placement over the allocation of the attempt before",
    )
    check(rg.snapshot() == before, name, "the refusal wrote")
    freed_ok(rg, id, EndReason.StartTimeout, "frees the allocation")
    placed = placed_ok(rg, id, "host-a", "placed")
    expect_eq(placed.attempt.number(), UInt32(2), name, "after a retry")
    check(job_of(rg, id) == placed, name, "the stored job")

    _requeue_held(rg, id, RequeuedFor.Capacity, "a capacity refusal requeues")
    placed = placed_ok(rg, id, "host-a", "placed")
    expect_eq(placed.attempt.number(), UInt32(2), name, "a requeue in attempt 2")

    _ = moved_ok(rg, id, JobState.Placed, JobState.Starting, "placed to starting")
    _ = moved_ok(rg, id, JobState.Starting, JobState.Running, "starting to running")
    rg.tick()
    _ = retried_ok(rg, id, timed_out(), later(rg, 30), "the second retry")
    freed_ok(rg, id, EndReason.StartTimeout, "frees the allocation")
    placed = placed_ok(rg, id, "host-a", "placed")
    expect_eq(placed.attempt.number(), UInt32(3), name, "after a second retry")
    for n in range(1, 5):
        var row = _attempt_row(rg, id, UInt32(n), "reads")
        var want_host = n <= 2
        var got_host = row is not None and row.value().host == host("host-a")
        check(
            (row is not None) == want_host and (not want_host or got_host),
            name,
            "the attempt rows",
        )
