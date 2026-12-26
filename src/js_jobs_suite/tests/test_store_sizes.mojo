# =============================================================================
# test_store_sizes.mojo: a write of the learned job sizes is not a write of the
# job tables.
#
# The port of `a_write_of_the_sizes_is_not_a_write_of_the_job_tables` of
# crates/js-jobs/src/store/sizes_tests.rs, which reads `JobStore.written`. The
# other tests of that file are in src/js_jobs/tests/test_store_sizes.mojo.
#
# Differences from the Rust test:
# - The job store is opened over the fake with its own clock; the fake is
#   written to directly through the `ArcPointer` the job store shares.
# - The head is built as that file's `_head(secs)` does.
# =============================================================================

from std.memory import ArcPointer

from clock import ManualClock

from js_jobs import RandomIds
from js_jobs._ordered import OrderedMap
from js_jobs.keys import job as job_key
from js_jobs.record import Booked
from js_jobs.store.job_store import JobStore
from js_jobs.store.sizes import SizesChange, SizesHead, SizesWrite
from js_state import Cond, Fake, Flaw, StoreTime, Txn, Version
from js_types import JobId

from js_jobs_suite.fixtures import secs


def _head(seconds: UInt64) raises -> SizesHead:
    """A head written at `seconds` seconds that follows a share of a host and
    a whole host."""
    var shape = Booked.shape(1500, UInt64(3) << 30, UInt64.MAX, 1, 0)
    var live = OrderedMap[JobId, Booked]()
    _ = live.insert(JobId.parse("b-2"), Booked.whole_host())
    _ = live.insert(JobId.parse("a-1"), shape)
    return SizesHead(StoreTime(secs(seconds)), live^)


def test_a_write_of_the_sizes_is_not_a_write_of_the_job_tables() raises:
    """A write of the sizes alone leaves the job store's reading of its tables
    as it was, so the next pass uses the tables it read again; a write of a job
    table moves it. Catches sizes written after every pass making every next
    pass read the tables again."""
    var store = ArcPointer[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE))
    var jobs = JobStore[Fake, RandomIds].new(store.copy(), RandomIds())
    var before = jobs.written()
    var rows = List[SizesChange]()
    var one = List[UInt8]()
    one.append(1)
    rows.append(SizesChange(String("s01"), Optional[List[UInt8]](one^)))
    var write = SizesWrite(rows^, _head(1), Optional[Version]())
    var outcome = jobs.write_sizes(write)
    if not outcome.is_ok():
        raise Error("the write of the sizes did not commit")
    if not (jobs.written() == before):
        raise Error("a write of the sizes moved the job store's reading of its tables")
    var zero = List[UInt8]()
    zero.append(0)
    var txn = Txn().put(job_key(JobId.parse("a-1")), zero^, Cond.any())
    var done = store[].txn(txn^)
    if not done.is_ok():
        raise Error("the write of a job row did not commit")
    if jobs.written() == before:
        raise Error("a write of a job table did not move the reading")


def main() raises:
    test_a_write_of_the_sizes_is_not_a_write_of_the_job_tables()
    print("test_store_sizes: PASS")
