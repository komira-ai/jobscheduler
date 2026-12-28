# =============================================================================
# callback_claims_b.mojo: the second half of the callback claim checks.
#
# The port of the last four checks of crates/js-jobs/src/suite/callback_claims.rs
# (`each_answer_is_recorded_by_the_claim_that_holds_the_row`,
# `the_signing_key_is_erased_when_delivery_ends`,
# `a_callback_past_its_deadline_expires`,
# `a_deadline_is_cut_to_the_retention_end`); the helpers they use are the
# private ones of callback_claims_a.mojo.
#
# Differences from the Rust code: those of callback_claims_a.mojo.
# =============================================================================

from js_jobs._eq import _opt_eq
from js_jobs.callback import CallbackClaim, CallbackState, CallbackStatus
from js_jobs.callback_record import CallbackRecord
from js_jobs.error import JobStoreError
from js_jobs.ids import InstanceId, RandomIds
from js_jobs.keys import callback as callback_key, callback_due
from js_jobs.record_rows import JobRecord
from js_jobs.result import Retention
from js_state import StoreTime
from js_state_conformance import Backend
from js_types import CallbackAnswer, FailureClass, JobId

from .callback_claims_a import (
    _answer,
    _answer_error,
    _claim,
    _claim_all,
    _expect_error,
    _expect_stale,
    _injected,
    _one,
    _row_holds_key,
    _spec_with_deadline,
)
from .common_callbacks import (
    callback_row,
    due_callback,
    due_entries,
    ended_at,
    queue_callback,
)
from .common_marks import after, now
from .fixtures import callback_spec, job_id, secs
from .harness import Rig, rig
from .hooks import Hook
from .say import check


def _check_final[
    B: Backend
](
    r: Rig[B],
    name: String,
    id: JobId,
    state: CallbackState,
    delivered_at: Optional[StoreTime],
    at: StoreTime,
) raises:
    """The row of `id` is final in `state`: key erased, no claim, and the
    status says what the answer recorded."""
    var row = callback_row(r, id)
    check(
        row.state == state and row.key is None and row.claimed_by is None,
        name,
        String(id),
    )
    check(
        not _row_holds_key(r, id), name, String(id) + ": the key stayed"
    )
    var status: Optional[CallbackStatus]
    try:
        status = r.jobs.callback_status(id)
    except e:
        raise Error("reads: " + String(e))
    var want = CallbackStatus(
        state=state,
        tries=1,
        last_try_at=Optional[StoreTime](at),
        last_failure=Optional[FailureClass](),
        delivered_at=delivered_at.copy(),
        deadline_at=Optional[StoreTime](after(ended_at(r, id), 60)),
    )
    check(
        status is not None and status.value() == want,
        name,
        String(id) + ": the status",
    )


def each_answer_is_recorded_by_the_claim_that_holds_the_row[
    B: Backend
](backend: B) raises:
    """Each answer of the claim that holds the row: a 2xx delivers (at the
    answer's time), a 410 abandons, and each ends the delivery with the key
    erased from the row and no due entry; a failure keeps its class and makes
    the next try due after 5 s, doubling with each try to at most 10 minutes;
    the due entry follows the next try. A status read follows the row: the
    state, the tries, the last try, the last failure, the delivery time and the
    deadline. An answer whose row changed before its commit is stale and writes
    nothing; one whose row cannot be read is the store's error; a job without a
    callback, or whose callback row is gone, has no status, and a job that does
    not exist is not found."""
    var name = String("each_answer_is_recorded_by_the_claim_that_holds_the_row")
    var r = rig(backend)
    var delivered = due_callback(r, "ea-delivered")
    var abandoned = due_callback(r, "ea-abandoned")
    var at = now(r)
    var claims = _claim(r, "server-a", at, Int.MAX)
    for i in range(len(claims)):
        if claims[i].job == delivered:
            _answer(r, claims[i], CallbackAnswer.Delivered(), at)
        else:
            _answer(r, claims[i], CallbackAnswer.Abandoned(), at)
    _check_final(
        r, name, delivered, CallbackState.Delivered, Optional[StoreTime](at), at
    )
    _check_final(
        r, name, abandoned, CallbackState.Abandoned, Optional[StoreTime](), at
    )
    check(len(due_entries(r)) == 0, name, "entries")

    # A deadline far enough off for the wait to reach its cap.
    var failing = r.queue_spec("ea-failing", _spec_with_deadline(None))
    try:
        _ = r.jobs.request_cancel(failing)
    except e:
        raise Error("cancels: " + String(e))
    var classes = List[FailureClass]()
    classes.append(FailureClass.RefusedAddress)
    classes.append(FailureClass.Failed)
    var waits = List[UInt64]()
    waits.append(5)
    waits.append(10)
    waits.append(20)
    waits.append(40)
    waits.append(80)
    waits.append(160)
    waits.append(320)
    waits.append(600)
    waits.append(600)
    for n in range(len(waits)):
        var wait = waits[n]
        var class_ = classes[n % 2]
        var due = _claim_all(r, "server-a")
        check(len(due) > 0, name, "due")
        var claim = due[len(due) - 1].copy()
        var tried = now(r)
        _answer(r, claim, CallbackAnswer.Failed(class_), tried)
        var row = callback_row(r, failing)
        var next = after(tried, wait)
        var label = String("failure ") + String(n)
        check(
            row.state == CallbackState.Pending
            and _opt_eq(row.next_try_at, Optional[StoreTime](next))
            and _opt_eq(row.last_failure, Optional[FailureClass](class_))
            and row.claimed_by is None,
            name,
            label,
        )
        check(
            due_entries(r) == _one(callback_due(next, failing)),
            name,
            label + ": the entry",
        )
        r.clock.advance_ns(secs(wait - 1))
        check(len(_claim_all(r, "server-a")) == 0, name, "early")
        r.clock.advance_ns(secs(1))

    var raced = due_callback(r, "ea-raced")
    var found = List[CallbackClaim]()
    var all_due = _claim_all(r, "server-a")
    for i in range(len(all_due)):
        if all_due[i].job == raced:
            found.append(all_due[i].copy())
    check(len(found) > 0, name, "due")
    var claim = found[0].copy()
    var key = callback_key(raced)
    var stored = r.raw(key)
    check(stored is not None, name, "a callback row")
    r.store[].before_next(Hook.put(key, stored.value().value.copy()))
    var before_row = callback_row(r, raced)
    _expect_stale(
        _answer_error(r, claim, CallbackAnswer.Delivered(), now(r)),
        raced,
        name,
        "a row changed before the commit",
    )
    check(callback_row(r, raced) == before_row, name, "raced")
    r.store[].fail_read_after(0)
    _expect_error(
        _answer_error(r, claim, CallbackAnswer.Delivered(), now(r)),
        _injected(),
        name,
        "a failed read",
    )

    var plain = r.queue("ea-plain")
    check(_status_of(r, plain) is None, name, "plain")
    var gone = queue_callback(r, "ea-gone")
    r.delete_raw(callback_key(gone))
    check(_status_of(r, gone) is None, name, "gone")
    var absent = job_id("ea-absent")
    var missing = Optional[JobStoreError]()
    try:
        _ = r.jobs.callback_status(absent)
    except e:
        missing = Optional[JobStoreError](e.copy())
    _expect_error(missing, JobStoreError.not_found(absent), name, "absent")
    var armed = queue_callback(r, "ea-armed")
    var armed_status = _status_of(r, armed)
    check(
        armed_status is not None
        and armed_status.value()
        == CallbackStatus(
            state=CallbackState.Armed,
            tries=0,
            last_try_at=Optional[StoreTime](),
            last_failure=Optional[FailureClass](),
            delivered_at=Optional[StoreTime](),
            deadline_at=Optional[StoreTime](),
        ),
        name,
        "armed",
    )


def _status_of[
    B: Backend
](rig: Rig[B], id: JobId) raises -> Optional[CallbackStatus]:
    """The callback status of `id`, which must be readable."""
    try:
        return rig.jobs.callback_status(id)
    except e:
        raise Error("reads: " + String(e))


def the_signing_key_is_erased_when_delivery_ends[B: Backend](backend: B) raises:
    """The signing key is erased from the `callback/` row at each final state of
    the delivery, in the commit that reaches it: delivered, abandoned and
    expired (at a claim past the deadline) alike; the row then holds none of the
    key's bytes, the job row still holds its digest, and a claim hands nothing
    out for it. A failed try, which is not final, keeps the key."""
    var name = String("the_signing_key_is_erased_when_delivery_ends")
    var r = rig(backend)
    var ids = List[JobId]()
    ids.append(due_callback(r, "ke-a"))
    ids.append(due_callback(r, "ke-b"))
    ids.append(due_callback(r, "ke-c"))
    ids.append(due_callback(r, "ke-d"))
    var at = now(r)
    var claims = _claim(r, "server-a", at, 3)
    var answers = List[CallbackAnswer]()
    answers.append(CallbackAnswer.Delivered())
    answers.append(CallbackAnswer.Abandoned())
    answers.append(CallbackAnswer.Failed(FailureClass.Failed))
    for i in range(min(len(claims), 3)):
        _answer(r, claims[i], answers[i], at)
    check(_row_holds_key(r, ids[2]), name, "a failed try erased it")
    r.clock.advance_ns(secs(60))
    check(len(_claim_all(r, "server-a")) == 0, name, "expired")
    var states = List[CallbackState]()
    states.append(CallbackState.Delivered)
    states.append(CallbackState.Abandoned)
    states.append(CallbackState.Expired)
    states.append(CallbackState.Expired)
    for i in range(4):
        var row = callback_row(r, ids[i])
        check(
            row.state == states[i] and row.key is None,
            name,
            String(ids[i]),
        )
        check(
            not _row_holds_key(r, ids[i]),
            name,
            String(ids[i]) + ": the key stayed",
        )
        var job: Optional[JobRecord]
        try:
            job = r.jobs.get_job(ids[i])
        except e:
            raise Error("reads: " + String(e))
        check(job is not None, name, "recorded")
        var held = job.value().spec.callback.copy()
        check(
            held is not None
            and held.value().key.digest()
            == callback_spec().callback.value().key.digest(),
            name,
            String(ids[i]) + ": the digest",
        )


def a_callback_past_its_deadline_expires[B: Backend](backend: B) raises:
    """A callback past its deadline expires and is sent no more: a claim at the
    deadline expires the row (the key erased, no due entry, no try counted) and
    hands nothing out; a failed try answered at the deadline expires it; and one
    answered before it is due again no later than the deadline, when a claim
    expires it."""
    var name = String("a_callback_past_its_deadline_expires")
    var r = rig(backend)
    # The entries sort by the end of each job: capped, late, then unclaimed.
    var capped = due_callback(r, "pd-capped")
    var late = due_callback(r, "pd-late")
    var unclaimed = due_callback(r, "pd-unclaimed")
    var claims = _claim(r, "server-a", now(r), 2)
    check(len(claims) == 2, name, "late's claim")
    var claim_capped = claims[0].copy()
    var claim_late = claims[1].copy()
    check(
        claim_capped.job == capped and claim_late.job == late,
        name,
        "entry order",
    )
    r.clock.advance_ns(secs(58))
    _answer(
        r,
        claim_capped,
        CallbackAnswer.Failed(FailureClass.Failed),
        now(r),
    )
    check(
        _opt_eq(
            callback_row(r, capped).next_try_at,
            Optional[StoreTime](after(ended_at(r, capped), 60)),
        ),
        name,
        "the next try was not cut to the deadline",
    )
    r.clock.advance_ns(secs(2))
    _answer(
        r,
        claim_late,
        CallbackAnswer.Failed(FailureClass.Failed),
        now(r),
    )
    check(
        callback_row(r, late).state == CallbackState.Expired,
        name,
        "a failure at the deadline",
    )
    var unclaimed_row = callback_row(r, unclaimed)
    check(len(_claim_all(r, "server-a")) == 0, name, "expired")
    var expired = List[JobId]()
    expired.append(unclaimed.copy())
    expired.append(late.copy())
    expired.append(capped.copy())
    for i in range(3):
        var row = callback_row(r, expired[i])
        check(
            row.state == CallbackState.Expired
            and row.key is None
            and row.next_try_at is None
            and row.claimed_by is None,
            name,
            String(expired[i]),
        )
        check(
            not _row_holds_key(r, expired[i]),
            name,
            String(expired[i]) + ": the key stayed",
        )
    check(
        callback_row(r, unclaimed).tries == unclaimed_row.tries,
        name,
        "an expiry counted a try",
    )
    check(len(due_entries(r)) == 0, name, "entries")


def a_deadline_is_cut_to_the_retention_end[B: Backend](backend: B) raises:
    """The deadline of a callback is its job's end plus the deadline it asked
    for (a day when it asked for none), cut to the job's retention end: under a
    retention of a minute, a callback that asked for none, or for more than a
    minute, stops at the retention end, and one that asked for less stops at its
    own."""
    var name = String("a_deadline_is_cut_to_the_retention_end")
    var r = rig(backend)
    var window: Retention
    try:
        window = Retention.new(secs(60))
    except e:
        raise Error("a window: " + String(e))
    var base = r.minting(RandomIds())
    var jobs = base^.with_retention(window)
    var texts = List[String]()
    texts.append("cr-default")
    texts.append("cr-longer")
    texts.append("cr-shorter")
    var asked = List[Optional[UInt32]]()
    asked.append(Optional[UInt32]())
    asked.append(Optional[UInt32](3600))
    asked.append(Optional[UInt32](30))
    var after_end = List[UInt64]()
    after_end.append(60)
    after_end.append(60)
    after_end.append(30)
    for i in range(3):
        var id = r.queue_spec(texts[i], _spec_with_deadline(asked[i]))
        var record: JobRecord
        try:
            record = jobs.request_cancel(id)
        except e:
            raise Error("cancels: " + String(e))
        check(record.ended_at is not None, name, "ended")
        var ended = record.ended_at.value()
        check(
            _opt_eq(
                callback_row(r, id).deadline_at,
                Optional[StoreTime](after(ended, after_end[i])),
            ),
            name,
            texts[i],
        )
    var day = r.queue_spec("cr-day", _spec_with_deadline(None))
    try:
        _ = r.jobs.request_cancel(day)
    except e:
        raise Error("cancels: " + String(e))
    check(
        _opt_eq(
            callback_row(r, day).deadline_at,
            Optional[StoreTime](after(ended_at(r, day), 86_400)),
        ),
        name,
        "a day by default",
    )
