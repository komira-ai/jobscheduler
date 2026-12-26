# =============================================================================
# attempt_sweep.mojo: the checks of the retention sweep of the attempt rows.
#
# The port of crates/js-jobs/src/suite/attempt_sweep.rs: a job's attempt rows
# go before the job does, the rows an older build's sweep left without their
# job go over the ticks, and a page that loses to a change of its job deletes
# nothing.
#
# Differences from the Rust code:
# - A check is `def <name>[B: Backend](backend: B) raises`; an assertion that
#   fails raises an `Error` whose text starts with `"<name>: "`, with the
#   message of Rust's assertion (see say.mojo). A comparison of two lists of
#   keys writes both sides only when they differ.
# - The two races (a job recorded between the orphan search's read and its
#   commit, and a job row rewritten before a page's commit) are hooks:
#   `Hook.insert_queued` and `Hook.rewrite_now` (hooks.mojo), which run on a
#   second writer just before the next commit, where Rust runs a closure.
# - A `Result` the Rust code compares is read by a helper that catches the
#   typed error (`_tick_error`) and compared as an optional error.
# - A number of attempts is an `Int`; `SWEEP_BATCH` and `ORPHAN_PAGE` are
#   `Int` constants. The rows' sorted order is the bytewise order of the keys.
# - Rust's `B::Store: 'static` bound has no Mojo counterpart.
# =============================================================================

from js_jobs.attempt import Attempt
from js_jobs.codec.attempt_fields import encode_attempt_row
from js_jobs.codec.core import Carried
from js_jobs.error import JobStoreError
from js_jobs.keys import ATTEMPT, attempt as attempt_key, attempt_prefix, job as job_key
from js_jobs.result import SWEEP_BATCH
from js_jobs.states import AttemptOutcome, EndReason, JobState
from js_jobs.store.ending import ORPHAN_PAGE
from js_jobs.store.jobs import NewJob
from js_state import Cond, Entry, StoreTime, Txn
from js_state_conformance import Backend
from js_types import JobId

from .common_attempts import now_of
from .common_whole import injected
from .fixtures import attempt_end, exited, full_spec, host, job_id, secs, share
from .harness import Rig, rig
from .hooks import Hook
from .say import check, debug_list, expect_opt_eq


# Eight days: past the seven days of retention a job keeps its result.
comptime PAST_A_WEEK_NS: UInt64 = 8 * 24 * 60 * 60 * 1_000_000_000

# A day, in nanoseconds.
comptime _DAY_NS: UInt64 = 24 * 60 * 60 * 1_000_000_000


# ---- helpers of these checks ------------------------------------------------


def attempt_at(number: Int) -> Attempt:
    """The row of attempt `number` of a job, as an older or newer build might
    have left it."""
    var at = StoreTime(secs(UInt64(number)))
    return Attempt(
        number=UInt32(number),
        host=host("host-a"),
        queued_at=at,
        placed_at=at,
        started_at=Optional[StoreTime](),
        ended_at=at,
        end=attempt_end(
            AttemptOutcome.Succeeded,
            Optional[Int32](Int32(0)),
            None,
            None,
        ),
        retried=False,
        carried=Carried(),
    )


def _commit[B: Backend](rg: Rig[B], var txn: Txn) raises:
    """Commits `txn` past the interference; it must commit."""
    var inner = rg.store[].inner()
    var outcome = inner[].txn(txn^)
    if not outcome.is_ok():
        raise Error("an unconditional put commits")


def write_rows[
    B: Backend
](rg: Rig[B], id: JobId, first: Int, last: Int) raises:
    """Writes the attempt rows `first` to `last` (both included) of the job
    `id` past the job store, a hundred to a commit."""
    var txn = Txn()
    var count = 0
    for n in range(first, last + 1):
        var row: List[UInt8]
        try:
            row = encode_attempt_row(id, attempt_at(n))
        except e:
            raise Error("a row encodes: " + String(e))
        txn = txn^.put(attempt_key(id, UInt32(n)), row^, Cond.any())
        count += 1
        if count == 100:
            _commit(rg, txn^)
            txn = Txn()
            count = 0
    if count > 0:
        _commit(rg, txn^)


def _keys_of_entries(entries: List[Entry]) -> List[String]:
    """The keys of `entries`, in order."""
    var out = List[String]()
    for i in range(len(entries)):
        out.append(entries[i].key.copy())
    return out^


def attempt_keys[B: Backend](rg: Rig[B]) raises -> List[String]:
    """The keys of every attempt row there is, in key order."""
    try:
        return _keys_of_entries(rg.store[].scan_prefix(String(ATTEMPT)))
    except e:
        raise Error("the store is reachable: " + String(e))


def rows_of[B: Backend](rg: Rig[B], id: JobId) raises -> List[String]:
    """The keys of the attempt rows of `id`, in order."""
    try:
        return _keys_of_entries(rg.store[].scan_prefix(attempt_prefix(id)))
    except e:
        raise Error("the store is reachable: " + String(e))


def keys_of(id: JobId, first: Int, last: Int) -> List[String]:
    """The keys of attempts `first` to `last` (both included) of `id`."""
    var out = List[String]()
    for n in range(first, last + 1):
        out.append(attempt_key(id, UInt32(n)))
    return out^


def _sorted(var keys: List[String]) -> List[String]:
    """`keys` in bytewise order."""
    for i in range(1, len(keys)):
        var j = i
        while j > 0 and keys[j] < keys[j - 1]:
            var held = keys[j].copy()
            keys[j] = keys[j - 1].copy()
            keys[j - 1] = held^
            j -= 1
    return keys^


def _expect_keys(
    got: List[String], want: List[String], name: String, what: String
) raises:
    """Rust's `assert_eq!(got, want, "{name}: {what}")` of two lists of keys;
    the keys are written only when the lists differ."""
    if got != want:
        raise Error(
            name
            + ": "
            + what
            + " (left: "
            + debug_list(got)
            + ", right: "
            + debug_list(want)
            + ")"
        )


def _expect_ids(
    got: List[JobId], want: List[JobId], name: String, what: String
) raises:
    """Rust's `assert_eq!(got, want, "{name}: {what}")` of two lists of job
    ids."""
    if got != want:
        var left = List[String]()
        for i in range(len(got)):
            left.append(String(got[i]))
        var right = List[String]()
        for i in range(len(want)):
            right.append(String(want[i]))
        raise Error(
            name
            + ": "
            + what
            + " (left: "
            + debug_list(left)
            + ", right: "
            + debug_list(right)
            + ")"
        )


def _tick[B: Backend](rg: Rig[B], name: String, what: String) raises -> List[JobId]:
    """The ids a tick deleted; a tick that fails fails the check, naming
    `what`."""
    try:
        return rg.jobs.tick()
    except e:
        raise Error(name + ": " + what + " (left: Err(" + String(e) + "))")


def _expect_tick[
    B: Backend
](rg: Rig[B], want: List[JobId], name: String, what: String) raises:
    """Rust's `assert_eq!(rig.jobs.tick(), Ok(want), ..)`."""
    _expect_ids(_tick(rg, name, what), want, name, what)


def _tick_error[B: Backend](rg: Rig[B]) -> Optional[JobStoreError]:
    """The error a tick fails with, nothing when it succeeds."""
    try:
        _ = rg.jobs.tick()
    except e:
        return Optional[JobStoreError](e^)
    return Optional[JobStoreError]()


def _present[B: Backend](rg: Rig[B], key: String) raises -> Bool:
    """Whether the row `key` is there."""
    return rg.raw(key) is not None


def ran_and_ended[
    B: Backend
](rg: Rig[B], text: String, attempts: Int) raises -> JobId:
    """Records the job `text`, runs it for `attempts` attempts on a host of its
    own each, every one but the last retried, and ends it with exit 0:
    `attempts` attempt rows."""
    var id = rg.queue(text)
    for number in range(1, attempts + 1):
        _ = rg.jobs.place(id, host("host-" + String(number)), share())
        _ = rg.jobs.transition(id, JobState.Placed, JobState.Starting)
        _ = rg.jobs.transition(id, JobState.Starting, JobState.Running)
        rg.tick()
        if number < attempts:
            var failed = attempt_end(
                AttemptOutcome.Failed,
                Optional[Int32](Int32(1)),
                None,
                None,
            )
            var now = now_of(rg)
            _ = rg.jobs.retry_txn(id, failed^, now)
            _ = rg.jobs.free(id, EndReason.Exited)
            rg.tick()
    _ = rg.jobs.end_job(id, exited(0))
    return id^


def _ids(a: JobId) -> List[JobId]:
    """The list of the one id `a`."""
    var out = List[JobId]()
    out.append(a.copy())
    return out^


def _ids2(a: JobId, b: JobId) -> List[JobId]:
    """The list of the ids `a` and `b`."""
    var out = List[JobId]()
    out.append(a.copy())
    out.append(b.copy())
    return out^


# ---- the sweep of a job's rows ----------------------------------------------


def the_sweep_deletes_a_jobs_attempt_rows_first[B: Backend](backend: B) raises:
    """A job that ran three attempts keeps its attempt rows through a tick
    before its retention end, and a tick after it deletes the job's row and
    every row of its attempts and nothing of another job that is not due; the
    sweep of exactly the job by `delete_swept` deletes its rows as well.
    Catches a sweep that deletes the job and leaves its attempt rows, deletes
    the rows of a job not yet due, or a `delete_swept` that forgets the
    rows."""
    var name = String("the_sweep_deletes_a_jobs_attempt_rows_first")
    # (a) the tick.
    var rg = rig(backend)
    var old = ran_and_ended(rg, "sw-old", 3)
    _expect_keys(rows_of(rg, old), keys_of(old, 1, 3), name, "its rows")
    rg.clock.advance_ns(6 * _DAY_NS)
    var young = ran_and_ended(rg, "sw-young", 2)
    rg.clock.advance_ns(_DAY_NS + secs(60))
    # The old job is due, the young one is not: only the old job and its rows
    # go.
    var before = attempt_keys(rg)
    var kept = _tick(rg, name, "the old job is due")
    _expect_ids(kept, _ids(old), name, "the old job is due")
    var after = attempt_keys(rg)
    _expect_keys(
        after,
        _sorted(keys_of(young, 1, 2)),
        name,
        "only the young job keeps rows",
    )
    check(len(before) == 5, name, "five rows before the sweep")
    check(
        not _present(rg, job_key(old)) and _present(rg, job_key(young)),
        name,
        "the old job's row is gone and the young job's is kept",
    )

    # A tick before the retention end keeps every row.
    var rig_b = rig(backend)
    var held = ran_and_ended(rig_b, "sw-held", 3)
    rig_b.clock.advance_ns(_DAY_NS)
    _expect_tick(rig_b, List[JobId](), name, "nothing due")
    _expect_keys(
        rows_of(rig_b, held),
        keys_of(held, 1, 3),
        name,
        "a job not due keeps its rows",
    )

    # delete_swept deletes the rows too.
    rig_b.clock.advance_ns(PAST_A_WEEK_NS)
    var swept: List[JobId]
    try:
        swept = rig_b.jobs.delete_swept(_ids(held))
    except e:
        raise Error(
            name + ": delete_swept deletes the due job (left: Err(" + String(e) + "))"
        )
    _expect_ids(swept, _ids(held), name, "delete_swept deletes the due job")
    _expect_keys(
        attempt_keys(rig_b),
        List[String](),
        name,
        "delete_swept leaves no attempt row",
    )

    # (b) more rows than two pages: three commits, the last with the job.
    rg = rig(backend)
    var big = ran_and_ended(rg, "sw-big", 1)
    var total = SWEEP_BATCH * 2 + 7
    write_rows(rg, big, 1, total)
    rg.clock.advance_ns(PAST_A_WEEK_NS)
    var txns = rg.store[].commit_stats().txns
    _expect_tick(rg, _ids(big), name, "the big job")
    check(
        rg.store[].commit_stats().txns - txns == 3,
        name,
        "two full pages in commits of their own, then the last with the job",
    )
    check(
        len(attempt_keys(rg)) == 0 and not _present(rg, job_key(big)),
        name,
        "every row and the job are gone",
    )

    # (c) the second commit fails: the job stays, one page is gone, the next
    # tick finishes.
    rg = rig(backend)
    big = ran_and_ended(rg, "sw-cut", 1)
    write_rows(rg, big, 1, total)
    rg.clock.advance_ns(PAST_A_WEEK_NS)
    rg.store[].fail_after(1)
    expect_opt_eq(
        _tick_error(rg),
        Optional[JobStoreError](injected()),
        name,
        "the second commit fails",
    )
    _expect_keys(
        rows_of(rg, big),
        keys_of(big, SWEEP_BATCH + 1, total),
        name,
        "one page of rows is gone, the rest and the job stay",
    )
    check(
        _present(rg, job_key(big)),
        name,
        "one page of rows is gone, the rest and the job stay",
    )
    _expect_tick(rg, _ids(big), name, "the next tick")
    check(
        len(attempt_keys(rg)) == 0 and not _present(rg, job_key(big)),
        name,
        "the job and all its rows are gone",
    )


# ---- the orphans ------------------------------------------------------------


def the_sweep_deletes_orphan_attempt_rows[B: Backend](backend: B) raises:
    """Attempt rows whose job's row is absent (written raw, and left by an
    older build's sweep) are deleted by a tick, the rows of a live job and keys
    that are not `<id>/<number>` stay, a search over more rows than a page
    walks them over successive ticks and wraps to the start, a job recorded
    between the search's read and its commit keeps its rows, and a tick with
    nothing to delete commits nothing. Catches a search that deletes a live
    job's rows or a malformed key, never reaches rows past the first page, does
    not wrap, ignores a job recorded meanwhile, or commits when it finds
    nothing."""
    var name = String("the_sweep_deletes_orphan_attempt_rows")
    var rg = rig(backend)
    var ghost = job_id("or-ghost")
    write_rows(rg, ghost, 1, 3)
    var old = ran_and_ended(rg, "or-old", 2)
    rg.delete_raw(job_key(old))
    var live = ran_and_ended(rg, "or-live", 2)
    var malformed = List[String]()
    malformed.append("attempt/x")
    malformed.append("attempt/BAD!ID/0000000001")
    for i in range(len(malformed)):
        rg.put_raw(malformed[i], _left())
    check(len(attempt_keys(rg)) == 9, name, "nine rows to begin with")
    var txns = rg.store[].commit_stats().txns
    _expect_tick(rg, List[JobId](), name, "no job is due")
    check(
        rg.store[].commit_stats().txns - txns == 1,
        name,
        "the orphans go in one commit",
    )
    var want = List[String]()
    want.append("attempt/x")
    want.append("attempt/BAD!ID/0000000001")
    want.extend(keys_of(live, 1, 2))
    _expect_keys(
        attempt_keys(rg),
        _sorted(want^),
        name,
        "only the live job's rows and the malformed keys stay",
    )
    # Nothing to find: nothing is committed.
    txns = rg.store[].commit_stats().txns
    _expect_tick(rg, List[JobId](), name, "nothing due")
    check(
        rg.store[].commit_stats().txns == txns,
        name,
        "a search that finds no orphan commits nothing",
    )

    # More rows than a page: the search walks them over the ticks and wraps.
    rg = rig(backend)
    var page = ORPHAN_PAGE
    ghost = job_id("pg-a")
    live = rg.queue("pg-live")
    var last = page * 2 + 16
    write_rows(rg, ghost, 1, last)
    write_rows(rg, live, 1, 5)
    var stays = keys_of(live, 1, 5)
    var firsts = List[Int]()
    firsts.append(page + 1)
    firsts.append(page * 2 + 1)
    firsts.append(page * 2 + 17)
    for i in range(len(firsts)):
        var first = firsts[i]
        _expect_tick(rg, List[JobId](), name, "tick " + String(i + 1))
        var rest = List[String]()
        if first <= last:
            rest = keys_of(ghost, first, last)
        rest.extend(stays.copy())
        _expect_keys(
            attempt_keys(rg),
            rest,
            name,
            "after tick "
            + String(i + 1)
            + " one more page of the ghost's rows is gone",
        )
    # The cursor has reached the end: a new orphan is found from the start.
    write_rows(rg, ghost, 1, 1)
    _expect_tick(rg, List[JobId](), name, "tick 4")
    _expect_keys(
        attempt_keys(rg),
        stays,
        name,
        "the search wrapped and found the row written behind it",
    )

    # A job recorded between the read and the commit: nothing is deleted.
    rg = rig(backend)
    var raced = job_id("rc-ghost")
    write_rows(rg, raced, 1, 2)
    rg.store[].before_next(
        Hook.insert_queued(
            NewJob(
                id=Optional[JobId](raced.copy()),
                spec=full_spec(),
                priority=0,
                client=None,
            )
        )
    )
    _expect_tick(rg, List[JobId](), name, "the raced tick")
    _expect_keys(
        rows_of(rg, raced),
        keys_of(raced, 1, 2),
        name,
        "a job recorded meanwhile keeps its rows",
    )
    check(
        _present(rg, job_key(raced)),
        name,
        "a job recorded meanwhile keeps its rows",
    )
    _expect_tick(rg, List[JobId](), name, "the tick after")
    _expect_keys(
        rows_of(rg, raced),
        keys_of(raced, 1, 2),
        name,
        "the rows of a live job stay",
    )


def _left() -> List[UInt8]:
    """The bytes `left`, the value of a row an older build left."""
    var out = List[UInt8]()
    out.extend(Span(String("left").as_bytes()))
    return out^


# ---- a page that loses ------------------------------------------------------


def a_sweep_page_that_loses_to_a_change_of_its_job_deletes_nothing[
    B: Backend
](backend: B) raises:
    """A due job with more rows than a page whose own row is rewritten (same
    bytes, a new version) before the first page's commit: the tick answers
    `Stale` and deletes no attempt row and not the job; the next tick deletes
    them all. Catches a page commit that does not check the job's row, so that
    rows go while the job's row moved, and a job left half deleted."""
    var name = String(
        "a_sweep_page_that_loses_to_a_change_of_its_job_deletes_nothing"
    )
    var rg = rig(backend)
    var id = ran_and_ended(rg, "ls-job", 1)
    var total = SWEEP_BATCH + 7
    write_rows(rg, id, 1, total)
    rg.clock.advance_ns(PAST_A_WEEK_NS)
    rg.store[].before_next(Hook.rewrite_now(job_key(id)))
    expect_opt_eq(
        _tick_error(rg),
        Optional[JobStoreError](JobStoreError.stale(id)),
        name,
        "the page loses",
    )
    _expect_keys(
        rows_of(rg, id),
        keys_of(id, 1, total),
        name,
        "no row and not the job is deleted",
    )
    check(
        _present(rg, job_key(id)),
        name,
        "no row and not the job is deleted",
    )
    _expect_tick(rg, _ids(id), name, "the next tick")
    check(
        len(attempt_keys(rg)) == 0 and not _present(rg, job_key(id)),
        name,
        "everything is gone",
    )


def a_sweep_transaction_holds_at_most_a_page_of_attempt_rows[
    B: Backend
](backend: B) raises:
    """Two due jobs whose attempt rows each fit a page but together do not: the
    first job's rows go into the batch's transaction beside both jobs' deletes,
    and the second's, which would pass the page, are deleted first in a commit
    of their own that checks its job; the tick takes those two commits and
    leaves no row and neither job. Catches a batch transaction that gathers
    every due job's rows whatever their number, and a split that commits the
    job before its rows."""
    var name = String(
        "a_sweep_transaction_holds_at_most_a_page_of_attempt_rows"
    )
    var rg = rig(backend)
    var rows = SWEEP_BATCH // 2 + 50
    var first = ran_and_ended(rg, "sp-first", 1)
    var second = ran_and_ended(rg, "sp-second", 1)
    write_rows(rg, first, 1, rows)
    write_rows(rg, second, 1, rows)
    rg.clock.advance_ns(PAST_A_WEEK_NS)
    var txns = rg.store[].commit_stats().txns
    _expect_tick(rg, _ids2(first, second), name, "both jobs are swept")
    check(
        rg.store[].commit_stats().txns - txns == 2,
        name,
        "the second job's rows in a commit of their own, then the batch",
    )
    check(
        len(attempt_keys(rg)) == 0
        and not _present(rg, job_key(first))
        and not _present(rg, job_key(second)),
        name,
        "every row and both jobs are gone",
    )
