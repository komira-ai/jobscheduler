# =============================================================================
# attempt_rows_b.mojo: the check of how an attempt row is read back.
#
# The second half of the port of crates/js-jobs/src/suite/attempt_rows.rs (the
# file is split to stay under the length limit): `an_attempt_row_is_read_only_
# for_an_ended_attempt_of_this_job` and its private helpers `put_row` and
# `attempt_of`. The helpers shared with the first half are imported from
# attempt_rows.mojo.
#
# Differences from the Rust code: see attempt_rows.mojo.
# =============================================================================

from js_jobs.attempt import Attempt, AttemptRow
from js_jobs.codec.attempt_fields import encode_attempt_row
from js_jobs.codec.core import Carried, FORMAT
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import LATER_FORMAT
from js_jobs.error import JobStoreError
from js_state import Cond, StoreTime, Txn
from js_state_conformance import Backend
from js_types import JobId

from .attempt_rows import (
    _expect_no_row,
    _expect_row,
    _expect_row_error,
    _job,
    _row_read,
    lost,
    retried_on,
    row_key,
)
from .common_whole import injected
from .fixtures import host, job_id, secs, share
from .harness import Rig, rig
from .say import check




def put_row[B: Backend](rg: Rig[B], key: String, var value: List[UInt8]) raises:
    """Writes `value` under `key` past the job store, with no reindex."""
    var inner = rg.store[].inner()
    var outcome = inner[].txn(Txn().put(key.copy(), value^, Cond.any()))
    if not outcome.is_ok():
        raise Error("an unconditional put commits")


def attempt_of(
    number: UInt32, at: String, placed_at: StoreTime, ended_at: StoreTime
) -> Attempt:
    """An attempt that ran on `at` from `placed_at` to `ended_at`, for a row."""
    return Attempt(
        number=number,
        host=host(at),
        queued_at=placed_at,
        placed_at=placed_at,
        started_at=Optional[StoreTime](),
        ended_at=ended_at,
        end=lost(),
        retried=True,
        carried=Carried(),
    )


def encoded(id: JobId, attempt: Attempt) raises -> List[UInt8]:
    """The row of `attempt` of the job `id`."""
    try:
        return encode_attempt_row(id, attempt)
    except e:
        raise Error("encodes: " + String(e))


def an_attempt_row_is_read_only_for_an_ended_attempt_of_this_job[
    B: Backend
](backend: B) raises:
    """An attempt row of a job is read only for an ended attempt of that job:
    attempt 0, one past the job's current attempt and the current attempt while
    it runs are none; an ended attempt is its row; a row an earlier job of the
    same id left (placed before this job was submitted) is none, and one placed
    exactly when it was submitted is the job's; a row under the key that names
    another job or number is corrupt with a wrong key; a row of a later format
    is an unknown row; a row that does not parse is corrupt; a job that is
    absent is not found; and a read that fails is the store's error, whether
    the job's or the row's. Catches a row served for an attempt that has not
    ended, a leftover row of an earlier job served as this job's, a row under
    another job's name served, and a row that cannot be read answered as
    absent."""
    var name = String(
        "an_attempt_row_is_read_only_for_an_ended_attempt_of_this_job"
    )
    var rg = rig(backend)
    rg.clock.advance_ns(secs(100))
    var id = rg.queue("rr-job")
    rg.tick()
    var times = retried_on(rg, id, "host-a")
    var ended = times[1]
    var submitted = _job(rg, id).submitted_at

    # The job waits for its second attempt: attempt 1 ended, 0 and 2 are none.
    var read_ = _row_read(rg, id, 1)
    if read_.error is not None:
        raise Error(name + ": reads: " + String(read_.error.value()))
    check(read_.row is not None, name, "attempt 1 ended")
    check(
        read_.row.value().host == host("host-a") and read_.row.value().ended_at == ended,
        name,
        "the ended attempt's row",
    )
    var numbers = List[UInt32]()
    numbers.append(0)
    numbers.append(2)
    numbers.append(UInt32.MAX)
    for i in range(len(numbers)):
        _expect_no_row(
            rg, id, numbers[i], name, "attempt " + String(numbers[i])
        )
    # The second attempt runs: its row is not there, and a leftover under its
    # key is not read.
    _ = rg.jobs.place(id, host("host-b"), share())
    _expect_no_row(rg, id, 2, name, "the current attempt while it runs")
    var before = StoreTime(secs(50))
    put_row(
        rg,
        row_key(id, 2),
        encoded(id, attempt_of(2, "host-z", before, before)),
    )
    _expect_no_row(
        rg,
        id,
        2,
        name,
        "a row an earlier job left under the current attempt's key",
    )
    # A leftover under an ended attempt's key, placed before the job was
    # submitted.
    put_row(
        rg,
        row_key(id, 1),
        encoded(id, attempt_of(1, "host-z", before, before)),
    )
    _expect_no_row(
        rg, id, 1, name, "a row placed before the job was submitted"
    )
    put_row(
        rg,
        row_key(id, 1),
        encoded(id, attempt_of(1, "host-y", submitted, submitted)),
    )
    _expect_row(
        rg,
        id,
        1,
        AttemptRow(host=host("host-y"), placed_at=submitted, ended_at=submitted),
        name,
        "a row placed when the job was submitted",
    )

    # A row that names another job, another number, or cannot be read.
    var key = row_key(id, 1)
    var wrong = JobStoreError.corrupt(key, DecodeError.wrong_key())
    var other = job_id("rr-other")
    put_row(
        rg,
        key,
        encoded(other, attempt_of(1, "host-a", submitted, submitted)),
    )
    _expect_row_error(rg, id, 1, wrong, name, "another job's row")
    put_row(
        rg,
        key,
        encoded(id, attempt_of(2, "host-a", submitted, submitted)),
    )
    _expect_row_error(rg, id, 1, wrong, name, "another number's row")
    var later = List[UInt8]()
    later.append(LATER_FORMAT)
    later.append(0)
    later.append(1)
    later.append(0)
    later.append(0)
    later.append(0)
    later.append(0)
    put_row(rg, key, later^)
    _expect_row_error(
        rg, id, 1, JobStoreError.unknown_row(key), name, "a row of a later format"
    )
    var short = List[UInt8]()
    short.append(FORMAT)
    short.append(0)
    put_row(rg, key, short^)
    _expect_row_error(
        rg,
        id,
        1,
        JobStoreError.corrupt(key, DecodeError.truncated()),
        name,
        "a row that does not parse",
    )

    # An absent job, and reads that fail.
    var absent = job_id("rr-absent")
    _expect_row_error(
        rg, absent, 1, JobStoreError.not_found(absent), name, "an absent job"
    )
    rg.store[].fail_read_after(0)
    _expect_row_error(rg, id, 1, injected(), name, "the job's read fails")
    rg.store[].fail_read_after(1)
    _expect_row_error(rg, id, 1, injected(), name, "the row's read fails")
