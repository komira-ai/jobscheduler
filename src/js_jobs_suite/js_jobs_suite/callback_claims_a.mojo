# =============================================================================
# callback_claims_a.mojo: the delivery of a job's callback through the store.
#
# The port of crates/js-jobs/src/suite/callback_claims.rs: due calls claimed by
# one instance at a time and handed out again when a claim lapses, each answer
# recorded by the claim that holds the row, the doubling wait after a failed
# try, the deadline (cut to the job's retention end) past which the callback
# expires, and the key erased at every final state. Its helpers (`instance`,
# `injected`, `claim_all`, `row_holds_key`) are private here.
#
# This file holds the private helpers and the first three checks; the other
# four are in callback_claims_b.mojo (split to keep each file under 800 lines).
#
# Differences from the Rust code:
# - Every check is `def <name>[B: Backend](backend: B) raises` (the Rust ones
#   take `&B` and, for the two that race a second writer, need `B::Store:
#   'static`: not needed here). An assertion failure raises an `Error` whose
#   text is `"<name>: <what>"`, with Rust's message text as `<what>`; the values
#   of the two sides are not appended (the records have no `Debug` text).
# - A call that fails with a `JobStoreError` is caught by a private helper that
#   answers `Optional[JobStoreError]`, and compared with the error Rust's
#   `assert_eq!(.., Err(..))` names.
# - The closure that claims on a second writer (`rig.other()`) is
#   `Hook.claim_callbacks`; the one that puts a row back is `Hook.put`
#   (HOOKS.md).
# - A `Duration` is a `UInt64` of nanoseconds (`secs`); `usize::MAX` is
#   `Int.MAX`; a `u64` count of seconds is passed to `after` as it is.
# - The claim of a lapsed answer (`first.into_iter().next()`) is `first[0]`.
# =============================================================================

from std.sort import sort

from js_jobs._eq import _opt_eq
from js_jobs.callback import (
    CallbackClaim,
    CallbackState,
    CallbackStatus,
    JobCallback,
)
from js_jobs.callback_record import CallbackRecord
from js_jobs.codec.fixtures import LATER_FORMAT
from js_jobs.error import JobStoreError
from js_jobs.ids import InstanceId, RandomIds
from js_jobs.keys import (
    CALLBACK_DUE,
    callback as callback_key,
    callback_due,
)
from js_jobs.record import JobSpec
from js_jobs.record_rows import JobRecord
from js_jobs.result import Retention
from js_state import StoreError, StoreTime
from js_state_conformance import Backend
from js_types import CallbackAnswer, FailureClass, JobId

from .common_callbacks import (
    callback_row,
    due_callback,
    due_entries,
    ended_at,
    queue_callback,
)
from .common_marks import after, now
from .fixtures import (
    CALLBACK_URL,
    callback_spec,
    job_id,
    secs,
    signing_key,
)
from .harness import Rig, Snapshot, rig
from .hooks import Hook
from .interfere import INJECTED
from .say import check


def _instance(name: String) -> InstanceId:
    """The instance `name`."""
    return InstanceId(name)


def _injected() -> JobStoreError:
    """The error an operation answers when the store fails it."""
    return JobStoreError.store(StoreError.failed(String(INJECTED)))


def _claim[
    B: Backend
](rig: Rig[B], by: String, at: StoreTime, limit: Int) raises -> List[
    CallbackClaim
]:
    """`claim_callbacks` of `by` at `at`, which must succeed."""
    try:
        return rig.jobs.claim_callbacks(_instance(by), at, limit)
    except e:
        raise Error("claims: " + String(e))


def _claim_all[
    B: Backend
](rig: Rig[B], by: String) raises -> List[CallbackClaim]:
    """Claims every callback due now for `by`."""
    return _claim(rig, by, now(rig), Int.MAX)


def _claim_error[
    B: Backend
](rig: Rig[B], by: String, at: StoreTime, limit: Int) -> Optional[
    JobStoreError
]:
    """The error `claim_callbacks` answers, or nothing when it succeeds."""
    try:
        _ = rig.jobs.claim_callbacks(_instance(by), at, limit)
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()


def _answer[
    B: Backend
](
    rig: Rig[B], claim: CallbackClaim, answer: CallbackAnswer, at: StoreTime
) raises:
    """`answer_callback`, which must succeed."""
    try:
        rig.jobs.answer_callback(claim, answer, at)
    except e:
        raise Error("answers: " + String(e))


def _answer_error[
    B: Backend
](
    rig: Rig[B], claim: CallbackClaim, answer: CallbackAnswer, at: StoreTime
) -> Optional[JobStoreError]:
    """The error `answer_callback` answers, or nothing when it succeeds."""
    try:
        rig.jobs.answer_callback(claim, answer, at)
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()


def _expect_error(
    got: Optional[JobStoreError],
    want: JobStoreError,
    name: String,
    what: String,
) raises:
    """Rust's `assert_eq!(got, Err(want), "{name}: {what}")`."""
    if got is None:
        raise Error(
            name + ": " + what + " (left: Ok, right: " + String(want) + ")"
        )
    if not (got.value() == want):
        raise Error(
            name
            + ": "
            + what
            + " (left: "
            + String(got.value())
            + ", right: "
            + String(want)
            + ")"
        )


def _expect_stale(
    got: Optional[JobStoreError], id: JobId, name: String, what: String
) raises:
    """`_expect_error` of `Stale { id }`."""
    _expect_error(got, JobStoreError.stale(id), name, what)


def _jobs_of(claims: List[CallbackClaim]) -> List[JobId]:
    """The job of each claim."""
    var out = List[JobId]()
    for i in range(len(claims)):
        out.append(claims[i].job.copy())
    return out^


def _row_holds_key[B: Backend](rig: Rig[B], id: JobId) raises -> Bool:
    """Whether the stored row of the job `id` holds the signing key's bytes."""
    var row = rig.raw(callback_key(id))
    if row is None:
        raise Error("a callback row")
    var bytes = row.value().value.copy()
    var key = signing_key().as_bytes()
    var n = len(key)
    for start in range(len(bytes) - n + 1):
        var same = True
        for j in range(n):
            if bytes[start + j] != key[j]:
                same = False
                break
        if same:
            return True
    return False


def _one(entry: String) -> List[String]:
    """A list of the one entry."""
    var out = List[String]()
    out.append(entry)
    return out^


def _spec_with_deadline(deadline_seconds: Optional[UInt32]) -> JobSpec:
    """`callback_spec` with the callback's deadline set to `deadline_seconds`."""
    var spec = callback_spec()
    var callback = spec.callback.value().copy()
    callback.deadline_seconds = deadline_seconds.copy()
    spec.callback = Optional[JobCallback](callback^)
    return spec^


def _snapshot_unchanged[
    B: Backend
](rig: Rig[B], before: Snapshot, name: String, what: String) raises:
    """Checks that the store holds what `before` read."""
    check(rig.snapshot() == before, name, what)


def a_lapsed_callback_claim_is_taken_again[B: Backend](backend: B) raises:
    """A claim hands out a due callback with its job, URL, key and `webhook-id`
    (the one minted at submit), counts a try at the claim's time and holds the
    row for 30 s: a claim before then gets nothing, one at its end gets the row
    again with the same `webhook-id` and the next try counted, and an answer of
    the lapsed claim is then stale and writes nothing. An answer of a claim
    already answered (a failed try, a delivery) is stale, and so is one of an
    earlier claim by the same instance that holds the row again; only the claim
    that holds the row is answered."""
    var name = String("a_lapsed_callback_claim_is_taken_again")
    var r = rig(backend)
    var id = due_callback(r, "lc-job")
    var webhook_id = callback_row(r, id).webhook_id
    var at = now(r)
    var first = _claim(r, "server-a", at, Int.MAX)
    check(
        len(first) == 1
        and first[0].job == id
        and first[0].url == String(CALLBACK_URL)
        and first[0].key == signing_key()
        and first[0].webhook_id == webhook_id,
        name,
        "the first claim",
    )
    var status: Optional[CallbackStatus]
    try:
        status = r.jobs.callback_status(id)
    except e:
        raise Error("reads: " + String(e))
    check(
        status is not None
        and status.value().state == CallbackState.Pending
        and status.value().tries == 1
        and _opt_eq(status.value().last_try_at, Optional[StoreTime](at)),
        name,
        "the status after a claim",
    )
    check(
        due_entries(r) == _one(callback_due(after(at, 30), id)),
        name,
        "the entry of a held row",
    )
    r.clock.advance_ns(secs(29))
    check(len(_claim_all(r, "server-b")) == 0, name, "held")
    r.clock.advance_ns(secs(1))
    var second = _claim_all(r, "server-b")
    check(
        len(second) == 1
        and second[0].job == id
        and second[0].webhook_id == webhook_id,
        name,
        "the lapsed claim was not taken again",
    )
    check(callback_row(r, id).tries == 2, name, "the second try")
    var before = r.snapshot()
    _expect_stale(
        _answer_error(r, first[0], CallbackAnswer.Delivered(), now(r)),
        id,
        name,
        "the lapsed claim's answer",
    )
    _snapshot_unchanged(r, before, name, "a stale answer wrote")
    # The second claim's try fails; after its wait (10 s, the second try's)
    # server-b claims the row again, and only that third claim holds it, not
    # the second, though both are server-b's.
    var holding = second[0].copy()
    _answer(
        r, holding, CallbackAnswer.Failed(FailureClass.Failed), now(r)
    )
    before = r.snapshot()
    _expect_stale(
        _answer_error(r, holding, CallbackAnswer.Delivered(), now(r)),
        id,
        name,
        "a second answer of a failed try",
    )
    _snapshot_unchanged(r, before, name, "a second answer wrote")
    r.clock.advance_ns(secs(10))
    var again = _claim_all(r, "server-b")
    check(len(again) > 0, name, "due again")
    var third = again[len(again) - 1].copy()
    _expect_stale(
        _answer_error(r, holding, CallbackAnswer.Delivered(), now(r)),
        id,
        name,
        "an earlier claim of the same instance",
    )
    _answer(r, third, CallbackAnswer.Delivered(), now(r))
    check(
        callback_row(r, id).state == CallbackState.Delivered,
        name,
        "the holding claim's answer",
    )
    before = r.snapshot()
    _expect_stale(
        _answer_error(r, third, CallbackAnswer.Delivered(), now(r)),
        id,
        name,
        "a second answer of a delivery",
    )
    _snapshot_unchanged(r, before, name, "a second answer wrote")


def one_claim_per_callback_row[B: Backend](backend: B) raises:
    """No row is held by two claims: two instances claiming at once share the
    due rows between them, each row to one, in the order of their entries, up to
    each one's limit (none for a limit of 0, which writes nothing); a row
    another instance claims between a claim's read and its decision is left to
    that instance; a claim whose decision fails to read, and one whose read of
    the due entries fails, is the store's error; and a claim reads past rows it
    leaves to fill its limit from the next page of entries."""
    var name = String("one_claim_per_callback_row")
    var r = rig(backend)
    var ids = List[JobId]()
    ids.append(due_callback(r, "oc-a"))
    ids.append(due_callback(r, "oc-b"))
    ids.append(due_callback(r, "oc-c"))
    var before = r.snapshot()
    var none = _claim(r, "server-a", now(r), 0)
    check(len(none) == 0, name, "a limit of 0")
    _snapshot_unchanged(r, before, name, "a limit of 0 wrote")
    var a = _claim(r, "server-a", now(r), 1)
    check(_jobs_of(a) == _one_id(ids[0]), name, "a limit of 1")
    # Two pages of two entries: the first holds an entry no row calls for, so
    # the second is read to fill the limit.
    r.put_raw(callback_due(StoreTime.ZERO, ids[1]), List[UInt8]())
    var b = _claim(r, "server-b", now(r), 2)
    var rest = List[JobId]()
    rest.append(ids[1].copy())
    rest.append(ids[2].copy())
    check(_jobs_of(b) == rest, name, "the rest")
    check(len(_claim_all(r, "server-c")) == 0, name, "all held")
    var holders = List[String]()
    holders.append("server-a")
    holders.append("server-b")
    holders.append("server-b")
    for i in range(3):
        check(
            _opt_eq(
                callback_row(r, ids[i]).claimed_by,
                Optional[InstanceId](_instance(holders[i])),
            ),
            name,
            String(ids[i]),
        )

    var raced = due_callback(r, "oc-raced")
    var at = now(r)
    r.store[].before_next(
        Hook.claim_callbacks(_instance("server-z"), at, 1, want=1)
    )
    check(
        len(_claim_all(r, "server-a")) == 0,
        name,
        "a row claimed in between",
    )
    check(
        _opt_eq(
            callback_row(r, raced).claimed_by,
            Optional[InstanceId](_instance("server-z")),
        ),
        name,
        "the row claimed in between",
    )

    var failing = due_callback(r, "oc-failing")
    before = r.snapshot()
    r.store[].fail_next_decision_get()
    _expect_error(
        _claim_error(r, "server-a", now(r), 1),
        _injected(),
        name,
        "a decision that fails to read",
    )
    r.store[].fail_read_after(0)
    _expect_error(
        _claim_error(r, "server-a", now(r), 1),
        _injected(),
        name,
        "a failed read of the entries",
    )
    _snapshot_unchanged(r, before, name, "a failed claim wrote")
    check(
        callback_row(r, failing).claimed_by is None,
        name,
        "a failed claim held the row",
    )


def _one_id(id: JobId) -> List[JobId]:
    """A list of the one id."""
    var out = List[JobId]()
    out.append(id.copy())
    return out^


def a_claim_drops_the_entries_no_row_calls_for[B: Backend](backend: B) raises:
    """A claim deletes a due entry whose row is gone, and one its row no longer
    calls for (at the row's version), and claims nothing for either; it leaves
    an entry that names no job, and a row this build cannot read with its entry,
    as they are, and claims the readable rows beside them."""
    var name = String("a_claim_drops_the_entries_no_row_calls_for")
    var r = rig(backend)
    var gone = due_callback(r, "de-gone")
    r.delete_raw(callback_key(gone))
    var moved = due_callback(r, "de-moved")
    var stray = callback_due(StoreTime.ZERO, moved)
    r.put_raw(stray, List[UInt8]())
    var nameless = String(CALLBACK_DUE) + "00000000000000000000/not a job!"
    r.put_raw(nameless, List[UInt8]())
    var unread = due_callback(r, "de-unread")
    var later = List[UInt8]()
    later.append(LATER_FORMAT)
    r.put_raw(callback_key(unread), later)
    var claims = _claim_all(r, "server-a")
    check(_jobs_of(claims) == _one_id(moved), name, "the claims")
    var held = callback_row(r, moved).claim_until
    check(held is not None, name, "held")
    var kept = List[String]()
    kept.append(nameless)
    kept.append(callback_due(ended_at(r, unread), unread))
    kept.append(callback_due(held.value(), moved))
    sort(kept)
    check(due_entries(r) == kept, name, "the entries left")
    var row = r.raw(callback_key(unread))
    check(
        row is not None and row.value().value == later,
        name,
        "the unreadable row",
    )
