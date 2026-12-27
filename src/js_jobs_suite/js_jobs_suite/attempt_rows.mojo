# =============================================================================
# attempt_rows.mojo: the checks of the attempts a job's record keeps and the
# row of each attempt that ran.
#
# The port of crates/js-jobs/src/suite/attempt_rows.rs: the history bound, the
# hosts that outlive it, and the row each end writes in its own commit. The check
# of how a row is read back, and the helpers only it uses, are in
# attempt_rows_b.mojo (the file is split to stay under the length limit).
#
# Differences from the Rust code:
# - A check is `def <name>[B: Backend](backend: B) raises`; an assertion that
#   fails raises an `Error` whose text starts with `"<name>: "`, with the
#   message of Rust's assertion (see say.mojo).
# - A `Result` the Rust code compares is read by a helper that catches the
#   typed error (`_row_read`, `_retry_error`, `_end_error`) and compared as an
#   optional error or an optional row.
# - The `Beside` that Rust passes as the function `history` is the struct
#   `_History`, which gives `common_whole.history`.
# - A call that Rust unwraps with `expect` and that cannot fail in a correct
#   store propagates its error as an `Error` (the text is the store's error).
# - Rust's `B::Store: 'static` bound has no Mojo counterpart.
# =============================================================================

from js_jobs.attempt import AttemptRecord, AttemptRow, MAX_ATTEMPT_HISTORY
from js_jobs.error import JobStoreError
from js_jobs.keys import attempt_prefix
from js_jobs.record import JobSpec
from js_jobs.record_rows import AllocationRecord, JobRecord
from js_jobs.result import JobEnd
from js_jobs.states import (
    AttemptOutcome,
    EndReason,
    JobState,
    StartFailure,
)
from js_jobs.store.jobs import Beside, Row
from js_jobs._ordered import OrderedSet
from js_state import Entry, StoreTime
from js_state_conformance import Backend
from js_types import HostId, JobId, RetryPolicy

from .common_attempts import now_of
from .common_whole import history, injected, placed_whole, requeue_with
from .fixtures import (
    attempt_end,
    cancelled,
    exited,
    full_spec,
    host,
    policy,
    share,
)
from .harness import Rig, rig
from .say import check, expect_opt_eq


# ---- helpers of these checks ------------------------------------------------


def lost() -> AttemptRecord:
    """The end of an attempt whose host was lost."""
    return attempt_end(
        AttemptOutcome.HostLost,
        Optional[Int32](),
        None,
        None,
    )


def row_key(id: JobId, number: UInt32) -> String:
    """The key of the row of attempt `number` of `id`, spelled out:
    `attempt/<id>/<number as ten digits>`."""
    var digits = String(number)
    var out = String("attempt/") + String(id) + "/"
    for _ in range(10 - digits.byte_length()):
        out += "0"
    return out + digits


def _history_spec() -> JobSpec:
    """The full spec with a retry policy of the largest count."""
    var spec = full_spec()
    spec.retry = Optional[RetryPolicy](policy(UInt32.MAX))
    return spec^


struct _History(Beside, Copyable, Movable):
    """The `Beside` that is `common_whole.history`: the usage row per freed
    allocation."""

    def __init__(out self):
        """The giver of the history rows."""
        pass

    def rows(mut self, allocation: AllocationRecord) -> List[Row]:
        """The row `usage/ended-id/<job>` of the allocation."""
        return history(allocation)


struct _RowRead(Movable):
    """What `attempt_row` answered: the row, or the error."""

    # The row, when the call answered one.
    var row: Optional[AttemptRow]
    # The error, when the call failed.
    var error: Optional[JobStoreError]

    def __init__(
        out self, var row: Optional[AttemptRow], var error: Optional[JobStoreError]
    ):
        """A read's answer."""
        self.row = row^
        self.error = error^


def _row_read[B: Backend](rg: Rig[B], id: JobId, number: UInt32) -> _RowRead:
    """Reads attempt `number` of the job `id`, catching the store's error."""
    try:
        var row = rg.jobs.attempt_row(id, number)
        return _RowRead(row^, Optional[JobStoreError]())
    except e:
        return _RowRead(Optional[AttemptRow](), Optional[JobStoreError](e^))


def _expect_no_row[
    B: Backend
](rg: Rig[B], id: JobId, number: UInt32, name: String, what: String) raises:
    """Rust's `assert_eq!(rig.jobs.attempt_row(id, number), Ok(None), ..)`."""
    var read_ = _row_read(rg, id, number)
    if read_.error is not None:
        raise Error(
            name + ": " + what + " (left: Err(" + String(read_.error.value()) + "))"
        )
    check(read_.row is None, name, what + " (left: Ok(Some(..)), right: Ok(None))")


def _expect_row[
    B: Backend
](
    rg: Rig[B],
    id: JobId,
    number: UInt32,
    want: AttemptRow,
    name: String,
    what: String,
) raises:
    """Rust's `assert_eq!(rig.jobs.attempt_row(id, number), Ok(Some(want)),
    ..)`."""
    var read_ = _row_read(rg, id, number)
    if read_.error is not None:
        raise Error(
            name + ": " + what + " (left: Err(" + String(read_.error.value()) + "))"
        )
    check(
        read_.row is not None and read_.row.value() == want,
        name,
        what + " (the row read is not the row written)",
    )


def _expect_row_error[
    B: Backend
](
    rg: Rig[B],
    id: JobId,
    number: UInt32,
    want: JobStoreError,
    name: String,
    what: String,
) raises:
    """Rust's `assert_eq!(rig.jobs.attempt_row(id, number), Err(want), ..)`."""
    var read_ = _row_read(rg, id, number)
    expect_opt_eq(read_.error, Optional[JobStoreError](want.copy()), name, what)


def _retry_error[
    B: Backend
](
    rg: Rig[B], id: JobId, end: AttemptRecord, not_before: StoreTime
) -> Optional[JobStoreError]:
    """The error `retry_txn` of the job `id` fails with, nothing when it
    succeeds."""
    try:
        _ = rg.jobs.retry_txn(id, end.copy(), not_before)
    except e:
        return Optional[JobStoreError](e^)
    return Optional[JobStoreError]()


def _end_error[
    B: Backend
](rg: Rig[B], id: JobId) -> Optional[JobStoreError]:
    """The error `end_job` of the job `id` with an exit 1 fails with, nothing
    when it succeeds."""
    try:
        _ = rg.jobs.end_job(id, exited(1))
    except e:
        return Optional[JobStoreError](e^)
    return Optional[JobStoreError]()


def _commits[B: Backend](rg: Rig[B]) -> UInt64:
    """How many transactions the store committed."""
    return rg.store[].commit_stats().txns


def _entries[B: Backend](rg: Rig[B], prefix: String) raises -> List[Entry]:
    """The rows under `prefix`, read through the interference."""
    try:
        return rg.store[].scan_prefix(prefix)
    except e:
        raise Error("reads: " + String(e))


def _placed_at[B: Backend](rg: Rig[B], id: JobId) raises -> StoreTime:
    """When the job `id` was placed."""
    var job = _job(rg, id)
    if job.placed_at is None:
        raise Error("placed")
    return job.placed_at.value()


def _job[B: Backend](rg: Rig[B], id: JobId) raises -> JobRecord:
    """The job `id` as stored."""
    var job: Optional[JobRecord]
    try:
        job = rg.jobs.get_job(id)
    except e:
        raise Error("reads: " + String(e))
    if job is None:
        raise Error("the job")
    return job.take()


def _ended_of(job: JobRecord) raises -> StoreTime:
    """When the job ended; the job must have."""
    if job.ended_at is None:
        raise Error("ended")
    return job.ended_at.value()


def _expect_index[
    B: Backend
](rg: Rig[B], name: String, what: String) raises:
    """That the index entries the store holds equal what a scan of the rows
    derives."""
    var entries: OrderedSet[String]
    var scanned: OrderedSet[String]
    try:
        entries = rg.jobs.index_entries()
    except e:
        raise Error(name + ": index_entries: " + String(e))
    try:
        scanned = rg.jobs.index_by_scan()
    except e:
        raise Error(name + ": index_by_scan: " + String(e))
    check(entries == scanned, name, what + ": the indexes differ from the scan")


def retried_on[
    B: Backend
](rg: Rig[B], id: JobId, at: String) raises -> Tuple[StoreTime, StoreTime]:
    """Places the queued job `id` on `at`, retries its attempt as a lost host,
    frees the allocation the retry released, and moves the clock on; answers
    when the attempt was placed and when it ended."""
    var placed = rg.jobs.place(id, host(at), share())
    rg.tick()
    var ended = now_of(rg)
    _ = rg.jobs.retry_txn(id, lost(), ended)
    _ = rg.jobs.free(id, EndReason.HostAbsent)
    rg.tick()
    if placed[0].placed_at is None:
        raise Error("a placed job has a time")
    return Tuple[StoreTime, StoreTime](placed[0].placed_at.value(), ended)


# ---- the history bound ------------------------------------------------------


def attempt_hosts_outlives_the_history_bound[B: Backend](backend: B) raises:
    """A job retried more than the history bound allows over three hosts in
    turn still names all three in its hosts: the attempts that named the first
    host fall out of the history, but the hosts that held an attempt are kept
    whole, and they are what the history held before it was bounded. Catches a
    hosts set rebuilt from the bounded history, which forgets a host once its
    attempts are dropped and lets a later attempt go back to it."""
    var name = String("attempt_hosts_outlives_the_history_bound")
    var rg = rig(backend)
    var id = rg.queue_spec("ho-job", _history_spec())
    var hosts = List[String]()
    hosts.append("host-a")
    hosts.append("host-b")
    hosts.append("host-c")
    var total = MAX_ATTEMPT_HISTORY + 4
    for n in range(total):
        _ = retried_on(rg, id, hosts[n % 3])
    var job = _job(rg, id)
    var kept = job.attempt.history()
    check(
        len(kept) == MAX_ATTEMPT_HISTORY,
        name,
        "the history is not at its bound",
    )
    var early = False
    for i in range(len(kept)):
        if kept[i].host == host("host-a") and kept[i].number <= 4:
            early = True
    check(
        not early,
        name,
        "the earliest attempts of the first host are still in the history",
    )
    var expected = OrderedSet[HostId]()
    for i in range(len(hosts)):
        _ = expected.insert(host(hosts[i]))
    check(
        job.attempt.hosts() == expected,
        name,
        "a host fell out of the hosts that held an attempt",
    )
    check(
        len(kept) > 0 and kept[0].number == 5,
        name,
        "the history does not start after the dropped attempts",
    )


def attempt_history_keeps_its_bound_and_counts_the_dropped[
    B: Backend
](backend: B) raises:
    """After 44 attempts more than the bound, the history holds the newest 256
    in order (numbers 45 to 300), the 44 older are counted in dropped, every
    one of the 300 attempts still has its row (dropped ones included), and the
    job's row stops growing with the attempts: its encoded length after 300
    attempts is its length after 270. Catches a history that grows without a
    bound, a dropped count that is not kept, an attempt row deleted when its
    history entry drops, and a job row that gains bytes per attempt past the
    bound."""
    var name = String("attempt_history_keeps_its_bound_and_counts_the_dropped")
    var rg = rig(backend)
    var id = rg.queue_spec("hb-job", _history_spec())
    var total = MAX_ATTEMPT_HISTORY + 44
    var placed_times = List[StoreTime]()
    var ended_times = List[StoreTime]()
    var length_at_270 = 0
    var job_key = String("job/") + String(id)
    for n in range(1, total + 1):
        var times = retried_on(rg, id, "host-a")
        placed_times.append(times[0])
        ended_times.append(times[1])
        if n == 270:
            var row = rg.raw(job_key)
            if row is None:
                raise Error("the job row")
            length_at_270 = len(row.value().value)
    var last_row = rg.raw(job_key)
    if last_row is None:
        raise Error("the job row")
    var length = len(last_row.value().value)
    check(
        length == length_at_270,
        name,
        "the job's row grew with attempts past the bound",
    )
    var job = _job(rg, id)
    var kept = job.attempt.history()
    check(
        job.attempt.number() == 300
        and job.attempt.dropped() == 44
        and len(kept) == MAX_ATTEMPT_HISTORY,
        name,
        "the number, the dropped count or the length of the history",
    )
    var in_order = len(kept) == 256
    for i in range(len(kept)):
        if kept[i].number != UInt32(45 + i):
            in_order = False
    check(
        in_order,
        name,
        "the history is not the newest attempts in order",
    )
    for n in range(1, 301):
        _expect_row(
            rg,
            id,
            UInt32(n),
            AttemptRow(
                host=host("host-a"),
                placed_at=placed_times[n - 1],
                ended_at=ended_times[n - 1],
            ),
            name,
            "the row of attempt " + String(n),
        )


# ---- the row of each end ----------------------------------------------------


def _assert_one_row[
    B: Backend
](
    rg: Rig[B],
    name: String,
    id: JobId,
    number: UInt32,
    row: AttemptRow,
) raises:
    """That the job `id` has the one row `attempt/<id>/<number>` of all the
    rows under its prefix, holding `row`, and that the indexes equal a scan."""
    var rows = _entries(rg, attempt_prefix(id))
    check(
        len(rows) == 1 and rows[0].key == row_key(id, number),
        name,
        String(id) + ": the rows under the job's attempt prefix",
    )
    _expect_row(
        rg,
        id,
        number,
        row,
        name,
        String(id) + ": the row of attempt " + String(number),
    )
    _expect_index(rg, name, String(id))


def _at_a(placed_at: StoreTime, ended_at: StoreTime) -> AttemptRow:
    """The row of an attempt on `host-a`."""
    return AttemptRow(
        host=host("host-a"), placed_at=placed_at, ended_at=ended_at
    )


def each_attempt_writes_its_row_in_its_commit[B: Backend](backend: B) raises:
    """Every end of an attempt that held a host writes its row in the commit of
    the end, and only that commit: a retry, an end from running, an end from
    placed (a start timeout), the end of a placed job a cancel asked for, and
    the terminal failed prepare each raise the commit count by one and leave
    the one row `attempt/<id>/<n>` with the attempt's host, placed time and end
    time; the second attempt of a retried job is the row 2; a commit that fails
    writes neither the job nor the row; a job that ends while queued (a cancel,
    no capacity) writes no row. Catches an end that forgets the row, writes it
    in a commit of its own, names it by the wrong number, writes it for a job
    that ran nowhere, or writes it when the commit fails."""
    var name = String("each_attempt_writes_its_row_in_its_commit")
    var rg = rig(backend)

    # A retry, then the end of the second attempt.
    var retry = rg.running("ar-retry")
    rg.tick()
    var placed = _placed_at(rg, retry)
    var before = _commits(rg)
    var queued = rg.jobs.retry_txn(retry, lost(), now_of(rg))
    var ended = queued.attempt.history()[0].ended_at
    check(
        _commits(rg) == before + 1,
        name,
        "the retry took other than one commit",
    )
    _assert_one_row(rg, name, retry, 1, _at_a(placed, ended))
    _ = rg.jobs.free(retry, EndReason.HostAbsent)
    rg.tick()
    var second = rg.jobs.place(retry, host("host-b"), share())
    _ = rg.jobs.transition(retry, JobState.Placed, JobState.Starting)
    _ = rg.jobs.transition(retry, JobState.Starting, JobState.Running)
    rg.tick()
    before = _commits(rg)
    var second_end = _ended_of(rg.jobs.end_job(retry, exited(1)))
    check(
        _commits(rg) == before + 1,
        name,
        "the end of attempt 2 took other than one commit",
    )
    var rows = _entries(rg, attempt_prefix(retry))
    check(len(rows) == 2, name, "the rows of the retried job")
    if second[0].placed_at is None:
        raise Error("placed")
    _expect_row(
        rg,
        retry,
        2,
        AttemptRow(
            host=host("host-b"),
            placed_at=second[0].placed_at.value(),
            ended_at=second_end,
        ),
        name,
        "the row of attempt 2",
    )
    _expect_row(
        rg,
        retry,
        1,
        _at_a(placed, ended),
        name,
        "the row of attempt 1 after attempt 2",
    )

    # The end from running.
    var running = rg.running("ar-running")
    rg.tick()
    placed = _placed_at(rg, running)
    before = _commits(rg)
    var end = _ended_of(rg.jobs.end_job(running, exited(0)))
    _assert_one_row(rg, name, running, 1, _at_a(placed, end))
    check(
        _commits(rg) == before + 1,
        name,
        "the end took other than one commit",
    )

    # The end from placed, with a start timeout.
    var timed_out = rg.placed("ar-timeout")
    rg.tick()
    placed = _placed_at(rg, timed_out)
    before = _commits(rg)
    end = _ended_of(
        rg.jobs.end_job(timed_out, JobEnd.failed_to_start(StartFailure.StartTimeout))
    )
    _assert_one_row(rg, name, timed_out, 1, _at_a(placed, end))
    check(
        _commits(rg) == before + 1,
        name,
        "the timeout took other than one commit",
    )

    # The cancel of a placed job, which ends when the host stops it.
    var cancel = rg.placed("ar-cancel")
    rg.tick()
    placed = _placed_at(rg, cancel)
    _ = rg.jobs.request_cancel(cancel)
    rg.tick()
    before = _commits(rg)
    end = _ended_of(rg.jobs.end_job(cancel, cancelled()))
    _assert_one_row(rg, name, cancel, 1, _at_a(placed, end))
    check(
        _commits(rg) == before + 1,
        name,
        "the cancel's end took other than one commit",
    )

    # The terminal failed prepare.
    var prepared = placed_whole(rg, "ar-prepare")
    var prepare = prepared[0].copy()
    var placed_job = prepared[1].copy()
    rg.tick()
    var failed = requeue_with(rg, 3)
    failed.terminal = True
    before = _commits(rg)
    var beside = _History()
    var ended_pair = rg.jobs.fail_prepare_with(prepare, failed, beside)
    if placed_job.placed_at is None:
        raise Error("placed")
    _assert_one_row(
        rg,
        name,
        prepare,
        1,
        _at_a(placed_job.placed_at.value(), _ended_of(ended_pair[0])),
    )
    check(
        _commits(rg) == before + 1,
        name,
        "the last prepare took other than one commit",
    )

    # A commit that fails writes neither the job nor the row.
    var labels = List[String]()
    labels.append("retry")
    labels.append("end")
    var texts = List[String]()
    texts.append("ar-fail-retry")
    texts.append("ar-fail-end")
    for i in range(len(labels)):
        var failing = rg.running(texts[i])
        rg.tick()
        var every = _entries(rg, "")
        var arrived = now_of(rg)
        rg.store[].fail_after(0)
        var result: Optional[JobStoreError]
        if labels[i] == "retry":
            result = _retry_error(rg, failing, lost(), arrived)
        else:
            result = _end_error(rg, failing)
        expect_opt_eq(
            result,
            Optional[JobStoreError](injected()),
            name,
            "a failed " + labels[i] + " commit",
        )
        check(
            _entries(rg, "") == every,
            name,
            "a failed " + labels[i] + " commit wrote a row",
        )
        _expect_no_row(rg, failing, 1, name, labels[i])

    # A job that ends while it waits for a host ran nowhere.
    var waiting = rg.queue("ar-queued")
    var capacity = rg.queue("ar-capacity")
    rg.tick()
    _ = rg.jobs.request_cancel(waiting)
    _ = rg.jobs.end_job(
        capacity, JobEnd.failed_to_start(StartFailure.NoCapacity)
    )
    var nowhere = List[JobId]()
    nowhere.append(waiting.copy())
    nowhere.append(capacity.copy())
    for i in range(len(nowhere)):
        var id = nowhere[i].copy()
        var none = _entries(rg, attempt_prefix(id))
        check(
            len(none) == 0,
            name,
            String(id) + ": a job that ran nowhere wrote a row",
        )
        var job = _job(rg, id)
        check(job.state.is_ended(), name, String(id) + " did not end")
        check(
            len(job.attempt.history()) == 0 and len(job.attempt.hosts()) == 0,
            name,
            String(id) + ": a job that ran nowhere has a history",
        )
        _expect_no_row(rg, id, 1, name, String(id))
    _expect_index(rg, name, "")
