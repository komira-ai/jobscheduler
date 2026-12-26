# =============================================================================
# test_store_queue_class.mojo: a job's priority class orders the queue with the
# job's age (`store/queue`).
#
# Ported from crates/js-jobs/src/store/queue_class_tests.rs:
# the_queue_orders_by_class_and_age, under its Rust name.
#
# Differences from the Rust code:
#   - The jobs are written as rows directly (`put_job`), each with its class and
#     the time of its submit, not through `insert_queued_classed` on a clock
#     that is advanced.
#   - Deferred, since they need other topic modules (`insert_queued_classed`,
#     `get_job`, `place`, `retry_txn`, `free`) and the suite's helpers
#     (`host`, `share`, `attempt_end`, `policy`):
#     a_job_is_recorded_of_its_class_and_a_resubmit_keeps_it,
#     a_lost_job_requeued_keeps_its_place_ahead_of_younger_jobs_of_its_class,
#     a_lost_job_without_a_policy_is_requeued_in_place_three_times.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from clock import ManualClock

from js_state import Cond, Fake, Flaw, StoreTime, Txn
from js_types import JobId

from js_jobs import RandomIds
from js_jobs.class_ import JobClass
from js_jobs.codec.fixtures import bare_job
from js_jobs.record_rows import JobRecord
from js_jobs.store.core import SCHEMA_VERSION, _Core
from js_jobs.store.index import put_job
from js_jobs.store.queue import queue_order, queued

comptime Core = _Core[Fake, RandomIds]


def _opened() -> Core:
    """A core over the in-memory fake."""
    var store = ArcPointer[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE))
    return Core(store^, RandomIds(), SCHEMA_VERSION)


def _submit(core: Core, name: String, class_: JobClass, secs: UInt64) raises:
    """Records the job `name` of `class_`, submitted `secs` seconds in."""
    var job = bare_job()
    job.id = JobId.parse(name)
    job.class_ = class_
    job.submitted_at = StoreTime(secs * 1_000_000_000)
    var txn = put_job(Txn(), Optional[JobRecord](), job, Cond.absent())
    assert_true(core.store[].txn(txn^).is_ok())


def test_the_queue_orders_by_class_and_age() raises:
    """The queue orders by class and age: a release submitted 1000 s after a
    check goes ahead of it, one submitted 2100 s after (more than the 30-minute
    step) goes behind it but ahead of a check submitted 1000 s before it, and
    two checks keep their submit order. Catches a queue that orders by submit
    alone (release work behind every older check) and one that orders by class
    alone (an old check behind every later release)."""
    var core = _opened()
    _submit(core, "check-old", JobClass.PrCheck, 1_000)
    _submit(core, "release-near", JobClass.Release, 2_000)
    _submit(core, "check-new", JobClass.PrCheck, 2_100)
    _submit(core, "release-far", JobClass.Release, 3_100)
    var read = queued(core)
    var expected = List[String]()
    expected.append("release-near")
    expected.append("check-old")
    expected.append("release-far")
    expected.append("check-new")
    assert_equal(len(read), len(expected))
    for i in range(len(expected)):
        assert_equal(read[i].id.as_str(), expected[i])


def test_queue_order_is_total_and_breaks_ties_by_id() raises:
    """Two jobs of one priority, class and submit time order by job id, the same
    job compares equal, and a higher priority goes first whatever the class or
    age. Catches an order in which two jobs tie, so that the queue's order
    would depend on the order the rows were read in."""
    var a = bare_job()
    a.id = JobId.parse("a-1")
    var b = bare_job()
    b.id = JobId.parse("b-1")
    assert_equal(queue_order(a, b), -1)
    assert_equal(queue_order(b, a), 1)
    assert_equal(queue_order(a, a), 0)
    b.priority = 5
    assert_equal(queue_order(a, b), 1)
    assert_equal(queue_order(b, a), -1)


def main() raises:
    test_the_queue_orders_by_class_and_age()
    test_queue_order_is_total_and_breaks_ties_by_id()
    print("test_store_queue_class: PASS")
