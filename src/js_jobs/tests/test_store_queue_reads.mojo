# =============================================================================
# test_store_queue_reads.mojo: what a read of the queue asks the store for: the
# queued space a page at a time, and the job rows its entries point at
# `SWEEP_BATCH` keys to a read, counted on a recording store over the in-memory
# fake; and what a read of the jobs that have not ended asks for.
#
# The ported tests of crates/js-jobs/src/store/queue_reads_tests.rs, under their
# Rust names, on a `_Core` over `RecordingStore[Fake]`.
#
# Differences from the Rust code:
#   - The jobs are written as rows directly (`put_job` in one transaction each),
#     not through `insert_queued`, `place`, `transition`, `end_job` and
#     `request_cancel`, whose topic modules these tests do not depend on: each
#     job is a `bare_job` in the state the Rust test brought it to. What is
#     read, and so what the recording store sees, is the same.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from clock import ManualClock

from js_state import Cond, Fake, Flaw, Read, RecordingStore, Txn
from js_types import JobId

from js_jobs import RandomIds
from js_jobs.codec.fixtures import bare_job
from js_jobs.keys import ACTIVE, QUEUED, UNREAD_JOB
from js_jobs.keys import job as job_key
from js_jobs.record_rows import JobRecord
from js_jobs.result import SWEEP_BATCH
from js_jobs.states import JobState, StartFailure
from js_jobs.store.core import SCHEMA_VERSION, _Core
from js_jobs.store.index import put_job
from js_jobs.store.queue import queued, unended

comptime Recorded = RecordingStore[Fake]
comptime Core = _Core[Recorded, RandomIds]


def _opened() -> Core:
    """A core over a recording store over the in-memory fake."""
    var fake = ArcPointer[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE))
    var recording = ArcPointer[Recorded](RecordingStore(fake^))
    return Core(recording^, RandomIds(), SCHEMA_VERSION)


def _insert(core: Core, name: String, state: JobState) raises -> JobId:
    """Writes the job `name` in `state`, with its index entries, in one
    transaction."""
    var job = bare_job()
    job.id = JobId.parse(name)
    job.state = state
    var id = job.id.copy()
    var txn = put_job(Txn(), Optional[JobRecord](), job, Cond.absent())
    var outcome = core.store[].txn(txn^)
    assert_true(outcome.is_ok())
    return id^


def _pages(reads: List[Read], prefix: String) -> Int:
    var count = 0
    for i in range(len(reads)):
        if reads[i].is_scan_range() and reads[i].key == prefix:
            count += 1
    return count


def _pad4(n: Int) -> String:
    var digits = String(n)
    while digits.byte_length() < 4:
        var joined = "0" + digits
        digits = joined^
    return digits^


def test_a_queue_of_1200_jobs_is_read_in_three_pages_and_three_batched_reads() raises:
    """Reading a queue of 1,200 jobs, as every pass that reads the tables does,
    reads the queued space in three pages of `SWEEP_BATCH` entries (and the
    space of rows this build cannot read in one), and the 1,200 job rows in
    three batched reads of 500, 500 and 200 keys, with no read of a single row.
    Catches a read of the rows one by one, and batches that lose or repeat a
    row."""
    var core = _opened()
    var ids = List[JobId]()
    for n in range(1200):
        ids.append(_insert(core, "q-" + _pad4(n), JobState.Queued))
    core.store[].clear()
    var read = queued(core)
    assert_equal(len(read), len(ids))
    for i in range(len(ids)):
        assert_true(read[i].id == ids[i], "a job lost or repeated")
    var reads = core.store[].reads()
    var batches = List[Int]()
    var gets = 0
    for i in range(len(reads)):
        if reads[i].is_get_many():
            batches.append(len(reads[i].keys))
        if reads[i].is_get():
            gets += 1
    assert_equal(gets, 0, "rows read one by one")
    assert_equal(len(batches), 3)
    assert_equal(batches[0], SWEEP_BATCH)
    assert_equal(batches[1], SWEEP_BATCH)
    assert_equal(batches[2], 200)
    assert_equal(_pages(reads, String(QUEUED)), 3)
    assert_equal(_pages(reads, String(UNREAD_JOB)), 1)
    assert_equal(len(reads), 3 + 1 + 3)


def test_the_unended_jobs_are_read_through_their_entries_and_no_ended_row_is_read() raises:
    """The read of the jobs that have not ended returns one job of each such
    state (queued, placed, starting, running), in job id order, leaves out the
    jobs that ended (one succeeded, one cancelled, one that failed to start),
    and reads no row of them: it reads the `active` space and the space of rows
    this build cannot read, then the four rows in one batched read. Catches a
    read that scans the whole job table, whose cost grows with the history the
    store keeps, and one that lists an ended job."""
    var core = _opened()
    var queued_id = _insert(core, "a-queued", JobState.Queued)
    var placed = _insert(core, "b-placed", JobState.Placed)
    var starting = _insert(core, "c-starting", JobState.Starting)
    var running = _insert(core, "d-running", JobState.Running)
    _ = _insert(core, "e-ended", JobState.Succeeded)
    _ = _insert(core, "f-cancelled", JobState.Cancelled)
    _ = _insert(
        core,
        "g-refused",
        JobState.failed_to_start(StartFailure.NoCapacity),
    )
    core.store[].clear()
    var read = unended(core)
    assert_equal(len(read), 4)
    assert_true(read[0].id == queued_id)
    assert_equal(read[0].state, JobState.Queued)
    assert_true(read[1].id == placed)
    assert_equal(read[1].state, JobState.Placed)
    assert_true(read[2].id == starting)
    assert_equal(read[2].state, JobState.Starting)
    assert_true(read[3].id == running)
    assert_equal(read[3].state, JobState.Running)
    var reads = core.store[].reads()
    var keys = List[String]()
    keys.append(job_key(queued_id))
    keys.append(job_key(placed))
    keys.append(job_key(starting))
    keys.append(job_key(running))
    assert_equal(len(reads), 3)
    assert_true(reads[0] == Read.scan_range(String(ACTIVE)))
    assert_true(reads[1] == Read.scan_range(String(UNREAD_JOB)))
    assert_true(reads[2] == Read.get_many(keys))


def main() raises:
    test_a_queue_of_1200_jobs_is_read_in_three_pages_and_three_batched_reads()
    test_the_unended_jobs_are_read_through_their_entries_and_no_ended_row_is_read()
    print("test_store_queue_reads: PASS")
