# =============================================================================
# test_statuses.mojo: the read of the callback statuses the read calls show
# beside the jobs' records (js_job_service.statuses).
#
# The port of crates/js-lease-server/src/job_api/read/statuses_tests.rs
# (`each_asking_job_has_its_status_and_a_gone_one_none`). Differences from the
# Rust test: the store is a `Fake` on a `ManualClock`; the store that fails a
# read is a callback row that cannot be decoded, which the store answers with
# an error that is not "no such job".
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_jobs import (
    CallbackKey,
    CallbackState,
    JobCallback,
    JobId,
    JobRecord,
    JobStore,
    NewJob,
    RandomIds,
    keys,
)
from js_jobs.codec.fixtures import full_spec
from js_state import Cond, Fake, Flaw, Txn
from js_types import SigningKey

from js_job_service.statuses import asking, read

comptime _Jobs = JobStore[Fake, RandomIds]


def _record(jobs: _Jobs, id: String, callback: Bool) raises -> JobRecord:
    """The job `id`, recorded as queued, with a callback when `callback`."""
    var spec = full_spec()
    if callback:
        spec.callback = Optional[JobCallback](
            JobCallback(
                url="https://hooks.example/x",
                key=CallbackKey.Key(
                    SigningKey.new(List[UInt8](length=32, fill=UInt8(3)))
                ),
                deadline_seconds=None,
            )
        )
    var inserted = jobs.insert_queued(
        NewJob(
            id=Optional[JobId](JobId.parse(id)),
            spec=spec^,
            priority=0,
            client=None,
        )
    )
    return inserted.record.copy()


def test_each_asking_job_has_its_status_and_a_gone_one_none() raises:
    """Only the jobs that asked for a callback are read; each has its status;
    a job whose rows are gone (swept since its record was read), and one whose
    callback row alone is gone, have none and fail nothing; the statuses are
    read in id order.
    Catches a status read for every job of a page, a swept job that fails a
    whole listing, and a missing row answered as a status."""
    var store = ArcPointer[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE))
    var jobs = _Jobs.new(store.copy(), RandomIds())
    var plain = _record(jobs, "st-plain", False)
    var asked = _record(jobs, "st-asked", True)
    var rowless = _record(jobs, "st-rowless", True)
    var swept = JobId.parse("st-swept")
    var records = List[JobRecord]()
    records.append(plain.copy())
    records.append(asked.copy())
    records.append(rowless.copy())
    var ids = asking(records)
    assert_equal(len(ids), 2)
    assert_equal(ids[0].as_str(), "st-asked")
    assert_equal(ids[1].as_str(), "st-rowless")

    _ = store[].txn(Txn().delete(keys.callback(rowless.id), Cond.any()))
    var wanted = ids.copy()
    wanted.append(swept^)
    var statuses = read(jobs, wanted)
    assert_equal(len(statuses), 1)
    assert_equal(statuses.key_at(0).as_str(), "st-asked")
    assert_true(statuses.value_at(0).state == CallbackState.Armed)
    assert_false(Bool(statuses.get(rowless.id)))
    assert_false(Bool(statuses.get(plain.id)))


def test_nothing_asked_reads_nothing() raises:
    """No job asking for a callback, and no id to read, give no id and no
    status, and read no row.
    Catches a status invented for a job that asked for none."""
    var store = ArcPointer[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE))
    var jobs = _Jobs.new(store.copy(), RandomIds())
    var records = List[JobRecord]()
    records.append(_record(jobs, "st-plain", False))
    assert_equal(len(asking(records)), 0)
    assert_equal(len(asking(List[JobRecord]())), 0)
    assert_equal(len(read(jobs, List[JobId]())), 0)


def test_a_row_that_cannot_be_read_fails_the_read() raises:
    """A callback row the store cannot decode fails the whole read with the
    store's error, which is not the answer for a missing job, and a status read
    before it is not answered.
    Catches a failure answered as no status."""
    var store = ArcPointer[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE))
    var jobs = _Jobs.new(store.copy(), RandomIds())
    var first = _record(jobs, "st-a", True)
    var second = _record(jobs, "st-b", True)
    var ids = List[JobId]()
    ids.append(first.id.copy())
    ids.append(second.id.copy())
    assert_equal(len(read(jobs, ids)), 2)

    var garbage = List[UInt8]()
    garbage.append(1)
    garbage.append(2)
    garbage.append(3)
    _ = store[].txn(Txn().put(keys.callback(second.id), garbage^, Cond.any()))
    var raised = False
    try:
        _ = read(jobs, ids)
    except error:
        raised = True
        assert_false(error.is_not_found())
    assert_true(raised)


def main() raises:
    test_each_asking_job_has_its_status_and_a_gone_one_none()
    test_nothing_asked_reads_nothing()
    test_a_row_that_cannot_be_read_fails_the_read()
    print("test_statuses.mojo: PASS")
