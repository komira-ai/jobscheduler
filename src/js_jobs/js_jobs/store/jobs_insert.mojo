# =============================================================================
# jobs_insert.mojo: `insert_queued`, `insert_queued_after_get` and
# `insert_queued_classed`: the record of a submitted job as queued.
#
# The port of the submit half of crates/js-jobs/src/store.rs (`insert_queued`,
# `insert_queued_after_get`, `insert_queued_classed`, `same_job`,
# `insert_with_id`, `insert_minted`).
#
# Differences from the Rust code:
#   - The closure Rust passes to `write_stamped` is `_QueuedBuild`, a
#     `StampedBuild` that keeps the record it made (the last build wins). The
#     stamped write is made here from `stamped` and `stamped_run` of `_io.mojo`
#     and the `Step` of `written.mojo`, as `write_stamped` makes it.
#   - A tuple `(priority, class)` is two arguments.
# =============================================================================

from js_state import Store, StoreTime, Txn
from js_types import JobId

from ..class_ import JobClass
from ..error import JobStoreError
from ..ids import ClientName, IdSource
from ..record import JobSpec
from ..record_rows import JobRecord
from ._io import mint, refuse_moved, stamped, stamped_run, StampedBuild
from .callbacks import recorded
from .core import MINT_TRIES, _Core
from .jobs import Inserted, NewJob, get_job, held, queued_record
from .written import Step


struct _QueuedBuild[S: Store, I: IdSource](StampedBuild, Copyable, Movable):
    """The build of the transaction that records a new queued job: the queued
    record at the store's reading of its clock, then `recorded`, which swaps a
    callback's key for its digest and arms its row."""

    var core: _Core[Self.S, Self.I]
    var id: JobId
    var spec: JobSpec
    var priority: Int32
    var class_: JobClass
    var client: Optional[ClientName]
    # The record as it is stored, once built.
    var record: Optional[JobRecord]

    def __init__(
        out self,
        core: _Core[Self.S, Self.I],
        var id: JobId,
        var spec: JobSpec,
        priority: Int32,
        class_: JobClass,
        var client: Optional[ClientName],
    ):
        self.core = core.copy()
        self.id = id^
        self.spec = spec^
        self.priority = priority
        self.class_ = class_
        self.client = client^
        self.record = None

    def build(mut self, now: StoreTime) raises JobStoreError -> Txn:
        var queued = queued_record(
            self.id.copy(),
            self.spec.copy(),
            self.priority,
            self.class_,
            self.client.copy(),
            now,
        )
        var made = recorded(self.core, queued^)
        self.record = Optional[JobRecord](made[1].copy())
        return made[0].copy()


struct _Recorded(Copyable, Movable):
    """What a stamped write of a new job came to: the record built, and the
    step of the commit, or nothing when the id was taken."""

    var record: JobRecord
    var step: Optional[Step]

    def __init__(out self, var record: JobRecord, var step: Optional[Step]):
        self.record = record^
        self.step = step^


def _record[
    S: Store, I: IdSource
](core: _Core[S, I], var build: _QueuedBuild[S, I]) raises JobStoreError -> _Recorded:
    """Writes the queued job `build` makes, with `Cond.absent` on its row: the
    record and the step of the commit, or no step when another writer holds
    the id."""
    var run = stamped(core, build^)
    var sent = stamped_run(core, run)
    var record = run.inner.record.value().copy()
    if sent.outcome.is_ok():
        var step = Step(
            instance=core.instance,
            writes=sent.writes,
            revision=sent.outcome.commit().revision.copy(),
            rows=sent.rows.copy(),
        )
        return _Recorded(record^, Optional[Step](step.copy()))
    _ = refuse_moved(core, sent.outcome.conflict())
    return _Recorded(record^, None)


def _same_job[
    S: Store, I: IdSource
](core: _Core[S, I], id: JobId, spec: JobSpec) raises JobStoreError -> Optional[
    Inserted
]:
    """The stored job `id` when it is the same job as `spec`, nothing when
    there is none."""
    var stored = get_job(core, id)
    if not stored:
        return None
    return Optional[Inserted](held(stored.value().copy(), id, spec))


def _insert_with_id[
    S: Store, I: IdSource
](
    core: _Core[S, I],
    id: JobId,
    spec: JobSpec,
    priority: Int32,
    class_: JobClass,
    client: Optional[ClientName],
    stored: Optional[JobRecord],
) raises JobStoreError -> Inserted:
    if stored:
        return held(stored.value().copy(), id, spec)
    var written = _record(
        core,
        _QueuedBuild[S, I](
            core, id.copy(), spec.copy(), priority, class_, client.copy()
        ),
    )
    if written.step:
        return Inserted(
            record=written.record.copy(), created=True, step=written.step.copy()
        )
    # Another writer recorded the id between the read and the commit.
    var again = _same_job(core, written.record.id, written.record.spec)
    if again:
        return again.value().copy()
    raise JobStoreError.stale(written.record.id.copy())


def _insert_minted[
    S: Store, I: IdSource
](
    core: _Core[S, I],
    spec: JobSpec,
    priority: Int32,
    class_: JobClass,
    client: Optional[ClientName],
) raises JobStoreError -> Inserted:
    for _ in range(MINT_TRIES):
        var id = JobId.minted(mint(core))
        var written = _record(
            core,
            _QueuedBuild[S, I](
                core, id^, spec.copy(), priority, class_, client.copy()
            ),
        )
        if written.step:
            return Inserted(
                record=written.record.copy(),
                created=True,
                step=written.step.copy(),
            )
    raise JobStoreError.id_space_exhausted(MINT_TRIES)


def insert_queued_classed[
    S: Store, I: IdSource
](
    core: _Core[S, I],
    job: NewJob,
    class_: JobClass,
    stored: Optional[JobRecord],
) raises JobStoreError -> Inserted:
    """`insert_queued_after_get` for a job of `class_`, the class its
    submitter's client is of: a job this call records is of that class, kept in
    its row; a stored job answered is as it was recorded, whatever the class.
    Like the priority, the class is not part of the job a same-id resubmit is
    compared on. Errors as `insert_queued`."""
    if job.id:
        return _insert_with_id(
            core,
            job.id.value(),
            job.spec,
            job.priority,
            class_,
            job.client,
            stored,
        )
    return _insert_minted(core, job.spec, job.priority, class_, job.client)


def insert_queued_after_get[
    S: Store, I: IdSource
](
    core: _Core[S, I], job: NewJob, stored: Optional[JobRecord]
) raises JobStoreError -> Inserted:
    """`insert_queued` for a caller that has just read the job's id: `stored`
    is what `get_job` answered for `job.id`, so the id is not read again. A
    stored job is the answer as `insert_queued` gives it, from that record;
    with none, the job is recorded, and a job another writer recorded under
    the id since the caller's read is read and answered as `insert_queued`
    answers it. A job without an id is minted one, and `stored` is not looked
    at. Errors as `insert_queued`."""
    return insert_queued_classed(core, job, JobClass.Default, stored)


def insert_queued[
    S: Store, I: IdSource
](core: _Core[S, I], job: NewJob) raises JobStoreError -> Inserted:
    """Records a job as queued (design section 5.3, steps 2 and 4).

    With an id: when a job with that id exists, the same job (every field of
    the spec; the priority and the client are not compared) is answered from
    the stored record, in whatever state it is now and with the client that
    recorded it, with `created: false`; a different one is `JobIdConflict`. The
    files of an ended job are digests, so for one the submitted files are
    compared by the SHA-256 of each, with the same names. Without an id: an id
    is minted, and minted again if taken, at most `MINT_TRIES` times.

    The job's `submitted_at` is the store's clock as the transaction that
    records it reads it (`Store.txn_stamped`): no clock is read before.

    A job that asks for a callback gives its key: the commit that records the
    job writes the job row with the key's digest in its place and the armed
    row `callback/<id>` with the key and a `webhook-id` minted from the
    store's id source. The record answered, and every read after, holds the
    digest; a resubmit compares the callback by it, so it may name the key in
    either form.

    Raises `JobIdConflict`, `IdSpaceExhausted`, `CallbackKeyMissing` when a
    job this call would record names its callback's key by its digest,
    `UnknownRow` when the id's row is one a later build wrote, `Store` or
    `Mint`."""
    var stored = Optional[JobRecord]()
    if job.id:
        stored = get_job(core, job.id.value())
    return insert_queued_after_get(core, job, stored)
