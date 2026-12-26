# =============================================================================
# callback_rows.mojo: the life of a job's `callback/` row beside its job's.
#
# The port of crates/js-jobs/src/suite/callback_rows.rs: the row deleted with
# the job's row at its retention end, its delivery deadline raised at a
# server's boot, and deleted at boot when its job's row is gone, and the count
# of the pending callbacks.
#
# Differences from the Rust code:
# - Every check is `def <name>[B: Backend](backend: B) raises`; an assertion
#   failure raises `Error("<name>: <what>")` with Rust's message as `<what>`
#   (the values of the two sides are not appended).
# - The closure that puts a row back is `Hook.put`; the one that records a job
#   on a second writer and deletes a row is `Hook.insert_queued(.., want_created
#   =True).then(Hook.delete(..))` (HOOKS.md).
# - The helpers shared with callback_claims_a.mojo (`_claim`, `_expect_error`,
#   `_injected`, `_spec_with_deadline`) are imported from it.
# - `usize::MAX` is `Int.MAX`; `Retention::DEFAULT.window()` is
#   `Retention.DEFAULT.window_ns()`; the swept ids are sorted as text.
# =============================================================================

from js_jobs._eq import _opt_eq
from js_jobs.callback import CallbackState
from js_jobs.callback_record import CallbackRecord
from js_jobs.codec.core import FORMAT
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import LATER_FORMAT
from js_jobs.error import JobStoreError
from js_jobs.ids import InstanceId
from js_jobs.keys import (
    callback as callback_key,
    callback_due,
    job as job_key,
)
from js_jobs.result import Retention
from js_jobs.store.jobs import NewJob
from js_state import StoreTime
from js_state_conformance import Backend
from js_types import CallbackAnswer, JobId, SigningKey

from .callback_claims_a import (
    _claim,
    _expect_error,
    _injected,
    _spec_with_deadline,
)
from .common_callbacks import (
    callback_row,
    due_callback,
    due_entries,
    ended_at,
    put_callback_row,
    queue_callback,
)
from .common_marks import after, now
from .fixtures import callback_spec, secs
from .harness import Rig, rig
from .hooks import Hook
from .say import check, sort_strings


def _later_row() -> List[UInt8]:
    """A row of a format no build of this one writes."""
    var out = List[UInt8]()
    out.append(LATER_FORMAT)
    return out^


def _texts(ids: List[JobId]) -> List[String]:
    """The text of each id, sorted."""
    var out = List[String]()
    for i in range(len(ids)):
        out.append(ids[i].as_str())
    sort_strings(out)
    return out^


def _raise_at_boot[B: Backend](rig: Rig[B], boot: StoreTime) raises -> Int:
    """`raise_at_boot`, which must succeed."""
    try:
        return rig.jobs.raise_at_boot(boot)
    except e:
        raise Error("boots: " + String(e))


def _raise_error[
    B: Backend
](rig: Rig[B], boot: StoreTime) -> Optional[JobStoreError]:
    """The error `raise_at_boot` answers, or nothing when it succeeds."""
    try:
        _ = rig.jobs.raise_at_boot(boot)
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()


def _cancel[B: Backend](rig: Rig[B], id: JobId) raises:
    """Cancels the job `id`, which must succeed."""
    try:
        _ = rig.jobs.request_cancel(id)
    except e:
        raise Error("cancels: " + String(e))


def the_sweep_deletes_a_callback_with_its_job[B: Backend](backend: B) raises:
    """The retention sweep deletes the `callback/` row of each job it deletes,
    in the commit that deletes the job's row, with the due entry of a pending
    one: a pending row, a delivered one, one this build cannot read, and none at
    all alike (the entry of the last two, which no row names, is left to the
    claim that meets it). The row of a job still live, and of an ended job not
    yet past its retention end, is kept."""
    var name = String("the_sweep_deletes_a_callback_with_its_job")
    var r = rig(backend)
    var pending = due_callback(r, "sw-pending")
    var delivered = due_callback(r, "sw-delivered")
    var unread = due_callback(r, "sw-unread")
    var gone = due_callback(r, "sw-gone")
    var claims = _claim(r, "server-a", now(r), Int.MAX)
    var found = False
    for i in range(len(claims)):
        if claims[i].job == delivered:
            found = True
            try:
                r.jobs.answer_callback(
                    claims[i], CallbackAnswer.Delivered(), now(r)
                )
            except e:
                raise Error("answers: " + String(e))
    check(found, name, "due")
    # Both were claimed with the rest, so their entries are at the end of
    # their claims.
    var gone_held = callback_row(r, gone).claim_until
    var unread_held = callback_row(r, unread).claim_until
    check(gone_held is not None and unread_held is not None, name, "held")
    var gone_at = gone_held.value()
    var unread_at = unread_held.value()
    r.put_raw(callback_key(unread), _later_row())
    r.delete_raw(callback_key(gone))
    var live = queue_callback(r, "sw-live")
    r.clock.advance_ns(Retention.DEFAULT.window_ns())
    var kept = due_callback(r, "sw-kept")
    var commits = r.store[].commit_stats().txns
    var swept: List[JobId]
    try:
        swept = r.jobs.tick()
    except e:
        raise Error("sweeps: " + String(e))
    var expected = List[JobId]()
    expected.append(pending.copy())
    expected.append(delivered.copy())
    expected.append(unread.copy())
    expected.append(gone.copy())
    check(_texts(swept) == _texts(expected), name, "the jobs swept")
    check(
        r.store[].commit_stats().txns == commits + 1,
        name,
        "the sweep took other than one commit",
    )
    for i in range(len(expected)):
        var id = expected[i].copy()
        check(r.raw(job_key(id)) is None, name, String(id) + ": the job")
        check(
            r.raw(callback_key(id)) is None,
            name,
            String(id) + ": the callback",
        )
    var left = List[String]()
    left.append(callback_due(gone_at, gone))
    left.append(callback_due(unread_at, unread))
    left.append(callback_due(ended_at(r, kept), kept))
    check(due_entries(r) == left, name, "the entries left")
    check(
        r.raw(callback_key(live)) is not None,
        name,
        String(live) + ": a row kept",
    )
    check(
        r.raw(callback_key(kept)) is not None,
        name,
        String(kept) + ": a row kept",
    )


def boot_raises_due_callback_deadlines[B: Backend](backend: B) raises:
    """A server's boot raises the deadline of each pending callback to at least
    the boot plus two minutes, so an outage longer than a deadline expires no
    callback, and changes nothing else: a later deadline, an armed row and a
    delivered one are kept as they are; a second boot at the same instant
    writes nothing. A callback row another writer changes between the boot's
    read and its commit is read again and raised; a row a later build wrote is
    left; a pending row that does not parse fails the boot."""
    var name = String("boot_raises_due_callback_deadlines")
    var r = rig(backend)
    var raised = due_callback(r, "br-raised")
    var raced = due_callback(r, "br-raced")
    var later = r.queue_spec("br-later", _spec_with_deadline(None))
    _cancel(r, later)
    var ended = ended_at(r, later)
    var delivered = due_callback(r, "br-delivered")
    var finished = callback_row(r, delivered)
    finished.state = CallbackState.Delivered
    finished.key = Optional[SigningKey]()
    finished.next_try_at = Optional[StoreTime]()
    put_callback_row(r, finished)
    r.tick()
    var unread = due_callback(r, "br-unread")
    r.put_raw(callback_key(unread), _later_row())
    r.clock.advance_ns(secs(600))
    var boot = now(r)
    var before_later = callback_row(r, later)
    var before_delivered = callback_row(r, delivered)
    var key = callback_key(raced)
    var stored = r.raw(key)
    check(stored is not None, name, "a callback row")
    r.store[].before_next(Hook.put(key, stored.value().value.copy()))
    # The two pending rows past their deadline; no job row is below the raise
    # or waiting.
    var count = _raise_at_boot(r, boot)
    check(count == 2, name, "the rows raised")
    check(
        _opt_eq(
            callback_row(r, raised).deadline_at,
            Optional[StoreTime](after(boot, 120)),
        ),
        name,
        String(raised),
    )
    check(
        _opt_eq(
            callback_row(r, raced).deadline_at,
            Optional[StoreTime](after(boot, 120)),
        ),
        name,
        String(raced),
    )
    check(
        _opt_eq(
            callback_row(r, later).deadline_at,
            Optional[StoreTime](after(ended, 86_400)),
        ),
        name,
        "a later deadline",
    )
    check(
        callback_row(r, later) == before_later
        and callback_row(r, delivered) == before_delivered,
        name,
        "rows that need no raise",
    )
    check(_raise_at_boot(r, boot) == 0, name, "a second boot")
    # A pending row: the boot reads the callbacks its due entries name, and no
    # others.
    var corrupt = due_callback(r, "br-corrupt")
    var corrupt_key = callback_key(corrupt)
    var bad = List[UInt8]()
    bad.append(FORMAT)
    bad.append(0)
    r.put_raw(corrupt_key, bad)
    _expect_error(
        _raise_error(r, boot),
        JobStoreError.corrupt(corrupt_key, DecodeError.truncated()),
        name,
        "a row that does not parse",
    )


def the_boot_deletes_an_orphan_callback[B: Backend](backend: B) raises:
    """A `callback/` row whose job row is gone, which only an older build's
    sweep leaves, is deleted at a server's boot with its due entry, on the job's
    row being absent still; a job recorded under its id between the boot's read
    and its commit keeps the row it wrote, and a row deleted in between is not
    written again (the due entries of those two, which their rows no longer
    call for, are left to the claim that meets them). The rows of jobs that
    exist are kept."""
    var name = String("the_boot_deletes_an_orphan_callback")
    var r = rig(backend)
    var orphan = due_callback(r, "or-orphan")
    var reused = due_callback(r, "or-reused")
    var vanished = due_callback(r, "or-vanished")
    # A deadline a day off, which the boot does not raise.
    var kept = r.queue_spec("or-kept", _spec_with_deadline(None))
    _cancel(r, kept)
    var reused_at = ended_at(r, reused)
    var vanished_at = ended_at(r, vanished)
    r.delete_raw(job_key(orphan))
    r.delete_raw(job_key(reused))
    r.delete_raw(job_key(vanished))
    r.store[].before_next(
        Hook.insert_queued(
            NewJob(
                id=Optional[JobId](reused.copy()),
                spec=callback_spec(),
                priority=0,
                client=None,
            ),
            want_created=True,
        ).then(Hook.delete(callback_key(vanished)))
    )
    var kept_row = callback_row(r, kept)
    var boot = now(r)
    # The orphan's delete alone: the other two lost to the writes in between.
    check(_raise_at_boot(r, boot) == 1, name, "the rows written")
    check(
        r.raw(callback_key(orphan)) is None,
        name,
        String(orphan),
    )
    check(
        r.raw(callback_key(vanished)) is None,
        name,
        String(vanished),
    )
    var row = callback_row(r, reused)
    check(row.state == CallbackState.Armed, name, "the new job's row")
    check(callback_row(r, kept) == kept_row, name, "a job's row")
    check(kept_row.next_try_at is not None, name, "due")
    var at = kept_row.next_try_at.value()
    var left = List[String]()
    left.append(callback_due(reused_at, reused))
    left.append(callback_due(vanished_at, vanished))
    left.append(callback_due(at, kept))
    sort_strings(left)
    check(due_entries(r) == left, name, "the entries left")


def _pending[B: Backend](rig: Rig[B]) raises -> UInt64:
    """How many callbacks are pending."""
    try:
        return rig.jobs.callbacks_pending()
    except e:
        raise Error("counts: " + String(e))


def the_pending_callbacks_are_counted[B: Backend](backend: B) raises:
    """The pending callbacks are counted from their due entries: none with no
    job, none for a job whose callback is only armed, one for each job that
    ended with a callback, a claimed one still counted until it is answered, and
    one no longer counted once it is delivered, abandoned or expired. A failed
    read of the entries is the store's error, and no count.
    Catches a count that takes in armed rows, or that drops a pending row while
    a claim holds it."""
    var name = String("the_pending_callbacks_are_counted")
    var r = rig(backend)
    check(_pending(r) == 0, name, "no job")
    _ = queue_callback(r, "pc-armed")
    check(_pending(r) == 0, name, "an armed callback")
    var delivered = due_callback(r, "pc-delivered")
    var abandoned = due_callback(r, "pc-abandoned")
    _ = due_callback(r, "pc-expired")
    check(_pending(r) == 3, name, "three ended jobs")
    var claims = _claim(r, "server-a", now(r), Int.MAX)
    check(_pending(r) == 3, name, "claimed, not answered")
    for i in range(len(claims)):
        var answer: CallbackAnswer
        if claims[i].job == delivered:
            answer = CallbackAnswer.Delivered()
        elif claims[i].job == abandoned:
            answer = CallbackAnswer.Abandoned()
        else:
            continue
        try:
            r.jobs.answer_callback(claims[i], answer, now(r))
        except e:
            raise Error("answers: " + String(e))
    check(_pending(r) == 1, name, "one left unanswered")
    r.clock.advance_ns(secs(3600))
    var claimed = _claim(r, "server-a", now(r), Int.MAX)
    check(len(claimed) == 0, name, "expired, not claimed")
    check(_pending(r) == 0, name, "the expired one")
    r.store[].fail_read_after(0)
    var failed = Optional[JobStoreError]()
    try:
        _ = r.jobs.callbacks_pending()
    except e:
        failed = Optional[JobStoreError](e.copy())
    _expect_error(failed, _injected(), name, "a failed read")
