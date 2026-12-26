# =============================================================================
# callbacks.mojo: a job's completion callback in the store.
#
# The port of crates/js-jobs/src/suite/callbacks.rs: the key held in the
# `callback/` row alone, the row armed at the job's record and made due in the
# commit of its end (whichever operation ends it), the callback as part of the
# job's identity, and the rows an older build leaves intact. The `pub(super)`
# helpers of that file (`now`, `after`, `ended_at`, `queue_callback`,
# `due_callback`, `callback_row`, `put_callback_row`, `due_entries`) are in
# common_marks.mojo and common_callbacks.mojo; its private helpers
# (`stored_callback`, `holds`, `placed_callback`, `running_callback`,
# `placed_whole_callback`, `marked_callback`, `every_end`) are private here.
#
# Differences from the Rust code:
# - Every check is `def <name>[B: Backend](backend: B) raises`; an assertion
#   failure raises `Error("<name>: <what>")` with Rust's message as `<what>`
#   (the values of the two sides are not appended).
# - `every_end` (a vector of function pairs) is the pair `_start(rig, case,
#   text)` and `_end(rig, case, id)` over a case number, with `_CASES` the
#   number of cases and `_case_name` their names, in Rust's order. `_end`
#   answers the error of the operation, or nothing when it succeeded.
# - The empty rows given beside a free are `NoRows`.
# - Rust's `[1; 16]` minting source is `ScriptedIds` over 16-byte lists.
# =============================================================================

from js_jobs._eq import _opt_eq
from js_jobs.callback import CallbackKey, CallbackState, JobCallback
from js_jobs.callback_record import CallbackRecord
from js_jobs.codec.fixtures import field_of, rearranged, set_field
from js_jobs.error import JobStoreError
from js_jobs.ids import ScriptedIds
from js_jobs.keys import callback as callback_key, callback_due, job as job_key
from js_jobs.record import Booked, JobSpec, Needs
from js_jobs.record_rows import JobRecord
from js_jobs.states import EndReason, JobState, StartFailure
from js_jobs.result import JobEnd
from js_jobs.store.jobs import Inserted, NewJob, NoRows
from js_jobs.store.whole_prepare import FailedPrepare
from js_state import StoreTime
from js_state_conformance import Backend
from js_types import JobId, SigningKey

from .common_callbacks import (
    callback_row,
    due_callback,
    due_entries,
    ended_at,
    put_callback_row,
    queue_callback,
)
from .callback_claims_a import _expect_error
from .common_marks import after, full_mark
from .common_whole import engine_placement, requeue_with
from .fixtures import (
    CALLBACK_URL,
    callback_spec,
    cancelled,
    exited,
    host,
    job_id,
    share,
    signing_key,
)
from .harness import Rig, rig
from .say import check

# The tag of a job row's callback.
comptime CALLBACK_TAG: UInt16 = 68

# A tag no build has used: where a build from before the callback holds the
# callback's field, as a field it does not know.
comptime UNKNOWN_TAG: UInt16 = 968

# How many ways of ending a job `_end` knows.
comptime _CASES: Int = 7


def _stored_callback() -> JobCallback:
    """`callback_spec`'s callback as every job read back holds it: its key's
    digest."""
    return JobCallback(
        url=String(CALLBACK_URL),
        key=CallbackKey.Digest(CallbackKey.Key(signing_key()).digest()),
        deadline_seconds=Optional[UInt32](60),
    )


def _holds(bytes: List[UInt8], part: List[UInt8]) -> Bool:
    """Whether `bytes` holds `part` anywhere."""
    var n = len(part)
    for start in range(len(bytes) - n + 1):
        var same = True
        for j in range(n):
            if bytes[start + j] != part[j]:
                same = False
                break
        if same:
            return True
    return False


def _sixteen(byte: UInt8) -> List[UInt8]:
    """Sixteen bytes of `byte`."""
    return List[UInt8](length=16, fill=byte)


def _push_item(mut field: List[UInt8], item: List[UInt8]):
    """Appends `item` to `field` after its length as four big-endian bytes."""
    var n = UInt32(len(item))
    field.append(UInt8((n >> 24) & 0xFF))
    field.append(UInt8((n >> 16) & 0xFF))
    field.append(UInt8((n >> 8) & 0xFF))
    field.append(UInt8(n & 0xFF))
    field.extend(Span(item))


def _check_inserted[
    B: Backend
](r: Rig[B], name: String, inserted: Inserted, webhook_id: String) raises:
    """One job of `the_signing_key_is_held_in_the_callback_row_only`: the
    record, the read, the armed row and the job row's callback field."""
    var id = inserted.record.id.copy()
    var label = String(id)
    check(
        _opt_eq(
            inserted.record.spec.callback,
            Optional[JobCallback](_stored_callback()),
        ),
        name,
        label + ": the record the insert answers",
    )
    var read_: Optional[JobRecord]
    try:
        read_ = r.jobs.get_job(id)
    except e:
        raise Error("reads: " + String(e))
    check(read_ is not None, name, "recorded")
    check(
        _opt_eq(
            read_.value().spec.callback,
            Optional[JobCallback](_stored_callback()),
        ),
        name,
        label + ": the job read back",
    )
    var armed = CallbackRecord.armed(
        id.copy(),
        callback_spec().callback.value(),
        signing_key(),
        webhook_id,
    )
    check(callback_row(r, id) == armed, name, label + ": the armed row")
    var row = r.raw(job_key(id))
    check(row is not None, name, "a job row")
    var digest = _stored_callback().key.digest()
    var url = String(CALLBACK_URL)
    var url_bytes = List[UInt8]()
    url_bytes.extend(Span(url.as_bytes()))
    var field = List[UInt8]()
    _push_item(field, url_bytes)
    _push_item(field, digest.bytes())
    var deadline = List[UInt8]()
    deadline.append(0)
    deadline.append(0)
    deadline.append(0)
    deadline.append(60)
    _push_item(field, deadline)
    check(
        _opt_eq(
            field_of(row.value().value, CALLBACK_TAG),
            Optional[List[UInt8]](field^),
        ),
        name,
        label + ": the job row's field",
    )


def the_signing_key_is_held_in_the_callback_row_only[
    B: Backend
](backend: B) raises:
    """A new job's callback goes into its armed `callback/` row with its key and
    a `webhook-id` minted from the store's id source (16 bytes, base64url,
    nothing of the job), for a named job and for one whose id is minted; the job
    row, the record the insert answers and every read hold the key's digest. No
    row but the callback's holds the key's bytes, and the job row's callback
    field is exactly its URL, its key's digest and its deadline. A new job that
    names its key by its digest is refused, for both kinds of id, and nothing is
    written."""
    var name = String("the_signing_key_is_held_in_the_callback_row_only")
    var r = rig(backend)
    var rest = List[List[UInt8]]()
    rest.append(_sixteen(2))
    rest.append(_sixteen(3))
    var minting = r.minting(ScriptedIds(_sixteen(1), rest^))
    var named: Inserted
    try:
        named = minting.insert_queued(
            NewJob(
                id=Optional[JobId](job_id("ky-named")),
                spec=callback_spec(),
                priority=0,
                client=None,
            )
        )
    except e:
        raise Error("a job with a callback is recorded: " + String(e))
    var unnamed: Inserted
    try:
        unnamed = minting.insert_queued(
            NewJob(
                id=Optional[JobId](),
                spec=callback_spec(),
                priority=0,
                client=None,
            )
        )
    except e:
        raise Error("a job with a callback and no id is recorded: " + String(e))
    # The named job's webhook-id takes the first draw, the minted job's id the
    # next, and its webhook-id the one after.
    var minted = JobId.minted(_sixteen(2))
    check(unnamed.record.id == minted, name, "the minted id")
    _check_inserted(r, name, named, "AQEBAQEBAQEBAQEBAQEBAQ")
    _check_inserted(r, name, unnamed, "AwMDAwMDAwMDAwMDAwMDAw")
    var key = signing_key().as_bytes()
    var holders = List[String]()
    var rows = r.snapshot().rows.copy()
    for i in range(len(rows)):
        if _holds(rows[i].row.value, key):
            holders.append(rows[i].key.copy())
    var expected = List[String]()
    expected.append(callback_key(minted))
    expected.append(callback_key(job_id("ky-named")))
    check(holders == expected, name, "the rows that hold the key")

    var before = r.snapshot()
    var digested = callback_spec()
    digested.callback = Optional[JobCallback](_stored_callback())
    var refused = Optional[JobStoreError]()
    try:
        _ = r.jobs.insert_queued(
            NewJob(
                id=Optional[JobId](job_id("ky-digest")),
                spec=digested.copy(),
                priority=0,
                client=None,
            )
        )
    except e:
        refused = Optional[JobStoreError](e.copy())
    _expect_error(
        refused,
        JobStoreError.callback_key_missing(job_id("ky-digest")),
        name,
        "a named job with a digest",
    )
    var scripted = r.minting(ScriptedIds(_sixteen(3), List[List[UInt8]]()))
    refused = Optional[JobStoreError]()
    try:
        _ = scripted.insert_queued(
            NewJob(
                id=Optional[JobId](),
                spec=digested.copy(),
                priority=0,
                client=None,
            )
        )
    except e:
        refused = Optional[JobStoreError](e.copy())
    _expect_error(
        refused,
        JobStoreError.callback_key_missing(JobId.minted(_sixteen(3))),
        name,
        "a minted job with a digest",
    )
    check(r.snapshot() == before, name, "a refusal wrote")
    check(
        String(JobStoreError.callback_key_missing(job_id("ky-digest")))
        == "job ky-digest names its callback's key by its digest, so no"
        " delivery can be armed",
        name,
        "the refusal's text",
    )


def _resubmit_error[
    B: Backend
](r: Rig[B], id: JobId, var spec: JobSpec) -> Optional[JobStoreError]:
    """The error a resubmit of `id` with `spec` answers, or nothing."""
    try:
        _ = r.jobs.insert_queued(
            NewJob(
                id=Optional[JobId](id.copy()),
                spec=spec^,
                priority=0,
                client=None,
            )
        )
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()


def a_resubmit_with_another_policy_or_callback_conflicts[
    B: Backend
](backend: B) raises:
    """A resubmit of a job with a callback is the same job when it asks for the
    same callback, whether it holds the key or the digest every read returns,
    and writes nothing (the armed row, its `webhook-id` included, stays as it
    is); one that asks for another URL, another key, another deadline, no
    deadline, or no callback, is a conflict, as is a callback asked of a job
    recorded without one, and none of them writes anything."""
    var name = String("a_resubmit_with_another_policy_or_callback_conflicts")
    var r = rig(backend)
    var id = queue_callback(r, "rs-callback")
    var plain = r.queue("rs-plain")
    var before = r.snapshot()
    var digested = callback_spec()
    digested.callback = Optional[JobCallback](_stored_callback())
    var sames = List[JobSpec]()
    sames.append(callback_spec())
    sames.append(digested^)
    for i in range(len(sames)):
        var inserted: Inserted
        try:
            inserted = r.jobs.insert_queued(
                NewJob(
                    id=Optional[JobId](id.copy()),
                    spec=sames[i].copy(),
                    priority=0,
                    client=None,
                )
            )
        except e:
            raise Error("the same job: " + String(e))
        check(not inserted.created, name, "the same job was recorded again")
        check(
            _opt_eq(
                inserted.record.spec.callback,
                Optional[JobCallback](_stored_callback()),
            ),
            name,
            "the stored callback",
        )
    var asked = callback_spec().callback.value().copy()
    var other_key: SigningKey
    try:
        other_key = SigningKey.new(List[UInt8](length=32, fill=UInt8(ord("o"))))
    except e:
        raise Error("a key: " + String(e))
    var others = List[Optional[JobCallback]]()
    var changed = asked.copy()
    changed.url = "https://hooks.example/js-done/ref-2"
    others.append(Optional[JobCallback](changed^))
    changed = asked.copy()
    changed.key = CallbackKey.Key(other_key)
    others.append(Optional[JobCallback](changed^))
    changed = asked.copy()
    changed.deadline_seconds = Optional[UInt32](61)
    others.append(Optional[JobCallback](changed^))
    changed = asked.copy()
    changed.deadline_seconds = Optional[UInt32]()
    others.append(Optional[JobCallback](changed^))
    others.append(Optional[JobCallback]())
    for i in range(len(others)):
        var spec = callback_spec()
        spec.callback = others[i].copy()
        _expect_error(
            _resubmit_error(r, id, spec^),
            JobStoreError.job_id_conflict(id),
            name,
            "another callback",
        )
    _expect_error(
        _resubmit_error(r, plain, callback_spec()),
        JobStoreError.job_id_conflict(plain),
        name,
        "a callback asked of a job without one",
    )
    check(r.snapshot() == before, name, "a resubmit wrote")


def _placed_callback[B: Backend](r: Rig[B], text: String) raises -> JobId:
    """A job with `callback_spec` placed on `host-a`."""
    var id = queue_callback(r, text)
    try:
        _ = r.jobs.place(id, host("host-a"), share())
    except e:
        raise Error("placed: " + String(e))
    return id^


def _running_callback[B: Backend](r: Rig[B], text: String) raises -> JobId:
    """A job with `callback_spec` placed, started and running."""
    var id = _placed_callback(r, text)
    try:
        _ = r.jobs.transition(id, JobState.Placed, JobState.Starting)
    except e:
        raise Error("starting: " + String(e))
    try:
        _ = r.jobs.transition(id, JobState.Starting, JobState.Running)
    except e:
        raise Error("running: " + String(e))
    return id^


def _whole_callback_spec() -> JobSpec:
    """`callback_spec` for a job that needs the whole host."""
    var spec = callback_spec()
    spec.needs = Needs.whole_host()
    return spec^


def _placed_whole_callback[
    B: Backend
](r: Rig[B], text: String) raises -> JobId:
    """A job with `callback_spec` that needs the whole host, placed on
    `host-a`."""
    var id = r.queue_spec(text, _whole_callback_spec())
    try:
        _ = r.jobs.place_with(
            id, host("host-a"), Booked.whole_host(), engine_placement()
        )
    except e:
        raise Error("placed: " + String(e))
    return id^


def _marked_callback[B: Backend](r: Rig[B], text: String) raises -> JobId:
    """A queued job with `callback_spec` that needs the whole host, with a
    mark."""
    var id = r.queue_spec(text, _whole_callback_spec())
    var mark = full_mark(r, id, "host-a")
    try:
        _ = r.jobs.put_mark(mark^)
    except e:
        raise Error("marked: " + String(e))
    return id^


def _case_name(case_: Int) -> String:
    """The name of the way of ending a job numbered `case`."""
    if case_ == 0:
        return "a queued job's cancel"
    if case_ == 1:
        return "an exit"
    if case_ == 2:
        return "a loss"
    if case_ == 3:
        return "no capacity"
    if case_ == 4:
        return "an end and a free"
    if case_ == 5:
        return "the last failed prepare"
    return "an end and an unmark"


def _start[B: Backend](r: Rig[B], case_: Int, text: String) raises -> JobId:
    """Makes a job ready for the end numbered `case`."""
    if case_ == 0 or case_ == 3:
        return queue_callback(r, text)
    if case_ == 1 or case_ == 4:
        return _running_callback(r, text)
    if case_ == 2:
        return _placed_callback(r, text)
    if case_ == 5:
        return _placed_whole_callback(r, text)
    return _marked_callback(r, text)


def _end[
    B: Backend
](r: Rig[B], case_: Int, id: JobId) raises -> Optional[JobStoreError]:
    """Ends the job `id` by the operation numbered `case`: the error the
    operation answered, or nothing when it succeeded."""
    var failed = Optional[FailedPrepare]()
    if case_ == 5:
        var terminal = requeue_with(r, 3)
        terminal.terminal = True
        failed = Optional[FailedPrepare](terminal^)
    var beside = NoRows()
    try:
        if case_ == 0:
            _ = r.jobs.request_cancel(id)
        elif case_ == 1:
            _ = r.jobs.end_job(id, exited(0))
        elif case_ == 2:
            _ = r.jobs.end_job(id, JobEnd.lost())
        elif case_ == 3:
            _ = r.jobs.end_job(
                id, JobEnd.failed_to_start(StartFailure.NoCapacity)
            )
        elif case_ == 4:
            _ = r.jobs.end_and_free(id, exited(1), EndReason.Exited)
        elif case_ == 5:
            _ = r.jobs.fail_prepare_with(id, failed.value(), beside)
        else:
            _ = r.jobs.end_and_unmark(id, cancelled())
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()


def an_end_makes_its_callback_due_in_the_same_commit[
    B: Backend
](backend: B) raises:
    """Each operation that ends a job (a queued job's cancel, an exit, a loss, a
    start failure, an end with a free, the last failed prepare, an end with an
    unmark) makes the job's callback due in its own one commit: the first call
    due at the end, the deadline the end plus the minute the job asked for, its
    due entry at the end, and nothing else of the row changed. An end whose
    commit fails leaves the job live and its callback armed; an end of an ended
    job changes nothing; a write that does not end the job (a start, a failed
    prepare that requeues) leaves it armed; an end of a job without a callback
    writes no callback row; an end of a job whose callback row is gone, or not
    armed, leaves that as it is."""
    var name = String("an_end_makes_its_callback_due_in_the_same_commit")
    var r = rig(backend)
    for n in range(_CASES):
        var case_ = _case_name(n)
        var id = _start(r, n, String("ed-") + String(n))
        var armed = callback_row(r, id)
        check(armed.state == CallbackState.Armed, name, case_)
        r.tick()
        r.store[].fail_next()
        check(
            _end(r, n, id) is not None,
            name,
            case_ + ": a failed commit ended it",
        )
        check(callback_row(r, id) == armed, name, case_ + ": a failed end")
        var job: Optional[JobRecord]
        try:
            job = r.jobs.get_job(id)
        except e:
            raise Error("reads: " + String(e))
        check(job is not None, name, "recorded")
        check(
            not job.value().state.is_ended(),
            name,
            case_ + ": a failed end ended it",
        )

        var commits = r.store[].commit_stats().txns
        var ended = _end(r, n, id)
        if ended is not None:
            raise Error("ends: " + String(ended.value()))
        check(
            r.store[].commit_stats().txns == commits + 1,
            name,
            case_ + ": the end took other than one commit",
        )
        var at = ended_at(r, id)
        var due = armed.copy()
        due.state = CallbackState.Pending
        due.next_try_at = Optional[StoreTime](at)
        due.deadline_at = Optional[StoreTime](after(at, 60))
        check(callback_row(r, id) == due, name, case_ + ": the due row")
        var entry = callback_due(at, id)
        var entries = due_entries(r)
        var listed = False
        for j in range(len(entries)):
            if entries[j] == entry:
                listed = True
        check(listed, name, case_ + ": no due entry")
        var before = r.snapshot()
        var again: JobRecord
        try:
            again = r.jobs.end_job(id, JobEnd.lost())
        except e:
            raise Error("an ended job: " + String(e))
        check(again.state.is_ended(), name, case_)
        check(r.snapshot() == before, name, case_ + ": a second end wrote")

    var started = _placed_callback(r, "ed-started")
    try:
        _ = r.jobs.transition(started, JobState.Placed, JobState.Starting)
    except e:
        raise Error("starting: " + String(e))
    var requeued = _placed_whole_callback(r, "ed-requeued")
    var again_failed = requeue_with(r, 1)
    var beside = NoRows()
    try:
        _ = r.jobs.fail_prepare_with(requeued, again_failed, beside)
    except e:
        raise Error("requeued: " + String(e))
    check(
        callback_row(r, started).state == CallbackState.Armed,
        name,
        String(started) + ": a write that does not end the job",
    )
    check(
        callback_row(r, requeued).state == CallbackState.Armed,
        name,
        String(requeued) + ": a write that does not end the job",
    )

    var plain = r.queue("ed-plain")
    try:
        _ = r.jobs.request_cancel(plain)
    except e:
        raise Error("cancels: " + String(e))
    check(r.raw(callback_key(plain)) is None, name, "no callback")

    var gone = queue_callback(r, "ed-gone")
    r.delete_raw(callback_key(gone))
    try:
        _ = r.jobs.request_cancel(gone)
    except e:
        raise Error("cancels: " + String(e))
    check(r.raw(callback_key(gone)) is None, name, "a row gone")

    var delivered = queue_callback(r, "ed-delivered")
    var finished = callback_row(r, delivered)
    finished.state = CallbackState.Delivered
    finished.key = Optional[SigningKey]()
    put_callback_row(r, finished)
    try:
        _ = r.jobs.request_cancel(delivered)
    except e:
        raise Error("cancels: " + String(e))
    check(
        callback_row(r, delivered) == finished, name, "a row not armed"
    )


def _older(row: List[UInt8], field: List[UInt8]) raises -> List[UInt8]:
    """The job row `row` as the older build reads it: the callback's field
    under a tag it does not know."""
    var without_tags = List[UInt16]()
    without_tags.append(CALLBACK_TAG)
    var without = rearranged(row, without_tags)
    if without is None:
        raise Error("parses")
    var with_field = set_field(without.value(), UNKNOWN_TAG, field)
    if with_field is None:
        raise Error("parses")
    return with_field.take()


def an_older_store_reader_leaves_callback_rows_intact[
    B: Backend
](backend: B) raises:
    """What a build from before the callback reads and writes (B8, section 7 of
    the design): a job row whose callback field is one it does not know, which
    it carries into every rewrite of the row, a cancel and an end included,
    without making the callback due; and the `callback/` row and its due entry,
    which it neither reads nor deletes, through its writes of the job and its
    open's index backfill. The field comes back to this build as the callback it
    was."""
    var name = String("an_older_store_reader_leaves_callback_rows_intact")
    var r = rig(backend)
    var due = due_callback(r, "ol-due")
    var row = r.raw(callback_key(due))
    check(row is not None, name, "a callback row")
    var entries = due_entries(r)
    var id = queue_callback(r, "ol-job")
    var armed = r.raw(callback_key(id))
    check(armed is not None, name, "a callback row")
    var key = job_key(id)
    var stored = r.raw(key)
    check(stored is not None, name, "a job row")
    var found = field_of(stored.value().value, CALLBACK_TAG)
    check(found is not None, name, "the callback field")
    var field = found.take()
    r.put_raw(key, _older(stored.value().value, field))
    var job: Optional[JobRecord]
    try:
        job = r.jobs.get_job(id)
    except e:
        raise Error("reads: " + String(e))
    check(job is not None, name, "recorded")
    check(job.value().spec.callback is None, name, "the older build's read")
    try:
        _ = r.jobs.place(id, host("host-a"), share())
    except e:
        raise Error("placed: " + String(e))
    try:
        _ = r.jobs.end_job(id, JobEnd.lost())
    except e:
        raise Error("lost: " + String(e))
    r.reindex()
    var after_row = r.raw(key)
    check(after_row is not None, name, "a job row")
    var value = after_row.value().value.copy()
    check(
        _opt_eq(
            field_of(value, UNKNOWN_TAG),
            Optional[List[UInt8]](field.copy()),
        ),
        name,
        "the field was not carried",
    )
    check(
        _opt_eq(r.raw(callback_key(id)), armed),
        name,
        "the older build's end touched the row",
    )
    check(_opt_eq(r.raw(callback_key(due)), row), name, "a due row")
    check(due_entries(r) == entries, name, "the due entries")
    var unknown = List[UInt16]()
    unknown.append(UNKNOWN_TAG)
    var back = rearranged(value, unknown)
    check(back is not None, name, "parses")
    var restored = set_field(back.value(), CALLBACK_TAG, field)
    check(restored is not None, name, "parses")
    r.put_raw(key, restored.take())
    try:
        job = r.jobs.get_job(id)
    except e:
        raise Error("reads: " + String(e))
    check(job is not None, name, "recorded")
    check(
        _opt_eq(
            job.value().spec.callback,
            Optional[JobCallback](_stored_callback()),
        ),
        name,
        "this build's read",
    )
