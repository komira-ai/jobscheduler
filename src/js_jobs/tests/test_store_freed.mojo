# =============================================================================
# test_store_freed.mojo: what a read of the freed runs (`freed_page`,
# `freed_page_oldest_first`) returns and asks the store for: the freed entries
# newest (or oldest) first a page at a time, the allocation and job rows they
# point at `SWEEP_BATCH` keys to a read, and the entries it passes over. Counted
# on a recording store over the in-memory fake, every clock the test's.
#
# The port of crates/js-jobs/src/store/freed_tests.rs (all four tests).
#
# Differences from the Rust code:
#   - The job store is `JobStore[RecordingStore[Fake], RandomIds]`; the recording
#     store handle the test keeps is a copy of the one the job store holds (a
#     copy shares the log).
#   - A job's end is `JobEnd.cancelled(None, Output())` (Rust's
#     `Output::default()`).
#   - The error of `freed_page` is read through `_freed_error`, which catches
#     the typed `JobStoreError`.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from clock import ManualClock

from js_state import (
    Cond,
    Fake,
    Flaw,
    RecordingStore,
    ResumeToken,
    Txn,
)
from js_types import HostId, JobId

from js_jobs import keys
from js_jobs.store.job_store import JobStore
from js_jobs.store.jobs import NewJob
from js_jobs.codec.core import FORMAT
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import LATER_FORMAT, full_spec
from js_jobs.error import JobStoreError
from js_jobs.ids import RandomIds
from js_jobs.record import Booked
from js_jobs.result import JobEnd, Output, SWEEP_BATCH
from js_jobs.states import EndReason
from js_jobs.store.core import MAX_PAGE
from js_jobs.store.freed import FreedPage

comptime _Jobs = JobStore[RecordingStore[Fake], RandomIds]


struct _Rig(Movable):
    """A job store over a recording store over the fake, the recording store
    (the same log) and the fake's clock."""

    var jobs: _Jobs
    var recording: RecordingStore[Fake]
    var clock: ManualClock

    def __init__(out self, var jobs: _Jobs, var recording: RecordingStore[Fake], var clock: ManualClock):
        self.jobs = jobs^
        self.recording = recording^
        self.clock = clock^


def _rig() raises -> _Rig:
    """An empty job store, recorded."""
    var clock = ManualClock()
    var fake = ArcPointer[Fake](Fake.with_flaw(clock, Flaw.NONE))
    var recording = RecordingStore[Fake](fake^)
    var jobs = _Jobs.new(
        ArcPointer[RecordingStore[Fake]](recording.copy()), RandomIds()
    )
    return _Rig(jobs^, recording^, clock^)


def _share() -> Booked:
    return Booked.shape(2000, UInt64(1) << 30, UInt64(1) << 32, 1, 0)


def _freed(rig: _Rig, text: String) raises -> JobId:
    """Records the job `text`, places it, and cancels and frees it a
    millisecond after the last free, so that each job's free sorts after the
    one before."""
    var id = JobId.parse(text)
    _ = rig.jobs.insert_queued(
        NewJob(
            id=Optional[JobId](id.copy()),
            spec=full_spec(),
            priority=0,
            client=None,
        )
    )
    _ = rig.jobs.place(id, HostId.new("host-a"), _share())
    rig.clock.advance_ns(1_000_000)
    _ = rig.jobs.end_and_free(
        id, JobEnd.cancelled(Optional[Int32](), Output()), EndReason.Cancelled
    )
    return id^


def _ids(page: FreedPage) -> List[String]:
    """The ids of the runs of `page`, in the order it holds them."""
    var out = List[String]()
    for i in range(len(page.runs)):
        out.append(page.runs[i].job.id.as_str())
    return out^


def _put_raw(recording: RecordingStore[Fake], key: String, bytes: List[UInt8]) raises:
    """Puts `bytes` under `key` as they are: a row this build did not write."""
    var batch = List[Txn]()
    batch.append(Txn().put(key.copy(), bytes.copy(), Cond.any()))
    var written = recording.apply_batch(batch^)
    for i in range(len(written)):
        assert_true(written[i].is_ok())


def _assert_ids(got: List[String], var want: List[String]) raises:
    for i in range(1, len(want)):
        var j = i
        while j > 0 and want[j] < want[j - 1]:
            var held = want[j].copy()
            want[j] = want[j - 1].copy()
            want[j - 1] = held^
            j -= 1
    assert_equal(len(got), len(want))
    for i in range(len(got)):
        assert_equal(got[i], want[i])


def _freed_ids(rig: _Rig) raises -> List[String]:
    """1,200 jobs freed in turn, with ids that sort against the order of the
    frees: the first freed is `f-1199`."""
    var out = List[String]()
    for n in range(1200):
        var text = String(1199 - n)
        while text.byte_length() < 4:
            var joined = "0" + text
            text = joined^
        out.append(_freed(rig, "f-" + text).as_str())
    return out^


def _slice(ids: List[String], start: Int, end: Int) -> List[String]:
    var out = List[String]()
    for i in range(start, end):
        out.append(ids[i].copy())
    return out^


def test_the_freed_runs_are_read_newest_first_a_page_at_a_time_in_batched_reads() raises:
    """A read of 1,200 freed runs pages them newest free first: a first page of
    the 1,000 freed last (`MAX_PAGE`) and a second of the 200 freed first,
    whatever the order of their ids, each with what its allocation booked; and
    each page is one reverse scan of the freed entries and then the allocation
    rows and the job rows in reads of `SWEEP_BATCH` keys, never a row at a time.
    Catches a read in id order (which cannot stop at the newest runs), and the
    get of an allocation per job that the read of the ended jobs made before, a
    round trip each on Postgres."""
    var rig = _rig()
    var ids_freed = _freed_ids(rig)
    rig.recording.clear()
    var first = rig.jobs.freed_page(Optional[ResumeToken](), MAX_PAGE)
    var second = rig.jobs.freed_page(first.resume.copy(), MAX_PAGE)
    _assert_ids(_ids(first), _slice(ids_freed, 200, 1200))
    assert_equal(first.entries, 1000)
    _assert_ids(_ids(second), _slice(ids_freed, 0, 200))
    assert_equal(second.entries, 200)
    assert_true(not second.resume, "the oldest free ends the read")
    for i in range(len(first.runs)):
        assert_true(first.runs[i].booked == _share())
    var reads = rig.recording.reads()
    var scans = 0
    var batches = List[Int]()
    for i in range(len(reads)):
        if reads[i].is_scan_range() and reads[i].key == String(keys.FREED):
            scans += 1
        if reads[i].is_get_many():
            batches.append(len(reads[i].keys))
    assert_equal(scans, 2)
    var half = SWEEP_BATCH
    var want = [half, half, half, half, 200, 200]
    assert_equal(len(batches), len(want))
    for i in range(len(want)):
        assert_equal(batches[i], want[i])
    assert_equal(len(reads), 2 + 6, "no other read, and no get of one row")


def test_the_freed_runs_are_read_oldest_first_when_asked() raises:
    """A read of 1,200 freed runs oldest free first pages them the other way: a
    first page of the 1,000 freed first and a second of the 200 freed last,
    whatever the order of their ids, each one scan of the freed entries forward;
    and the read ends after the newest. Catches an oldest-first read that walks
    newest first, one whose resume goes back toward older frees (it would read
    the first page again), and one that never ends."""
    var rig = _rig()
    var ids_freed = _freed_ids(rig)
    rig.recording.clear()
    var first = rig.jobs.freed_page_oldest_first(Optional[ResumeToken](), MAX_PAGE)
    var second = rig.jobs.freed_page_oldest_first(first.resume.copy(), MAX_PAGE)
    _assert_ids(_ids(first), _slice(ids_freed, 0, 1000))
    assert_equal(first.entries, 1000)
    _assert_ids(_ids(second), _slice(ids_freed, 1000, 1200))
    assert_equal(second.entries, 200)
    assert_true(not second.resume, "the newest free ends the read")
    var reads = rig.recording.reads()
    var scans = 0
    for i in range(len(reads)):
        if reads[i].is_scan_range() and reads[i].key == String(keys.FREED):
            scans += 1
    assert_equal(scans, 2)


def test_a_freed_entry_whose_row_is_gone_or_a_later_build_wrote_is_passed_over() raises:
    """A page passes over the freed entries it cannot teach from and keeps the
    rest: an entry whose job row is gone (its retention ended before its
    allocation's), one whose job row or allocation row a later build wrote
    (logged), and keeps the one run left, while the page still counts all four
    entries. Catches a read that stops, or answers an error, at a row the store
    no longer holds or a later build wrote."""
    var rig = _rig()
    var kept = _freed(rig, "kept")
    var gone = _freed(rig, "gone")
    var later_job = _freed(rig, "later-job")
    var later_alloc = _freed(rig, "later-alloc")
    var batch = List[Txn]()
    batch.append(Txn().delete(keys.job(gone), Cond.any()))
    _ = rig.recording.apply_batch(batch^)
    _put_raw(rig.recording, keys.job(later_job), [UInt8(LATER_FORMAT)])
    _put_raw(rig.recording, keys.allocation(later_alloc), [UInt8(LATER_FORMAT)])
    var page = rig.jobs.freed_page(Optional[ResumeToken](), MAX_PAGE)
    _assert_ids(_ids(page), [String(kept.as_str())])
    assert_equal(page.entries, 4)


def _freed_error(
    jobs: _Jobs,
) -> Optional[JobStoreError]:
    """What `freed_page` fails with, when it fails."""
    try:
        _ = jobs.freed_page(Optional[ResumeToken](), MAX_PAGE)
    except e:
        return Optional[JobStoreError](e^)
    return None


def test_a_freed_row_that_does_not_parse_is_the_reads_error() raises:
    """A freed row that does not parse, an allocation row or a job row, is the
    read's error, naming the row: the history is not taught from a part of a
    page. Catches a row that does not parse passed over as if a later build
    wrote it."""
    for which in range(2):
        var rig = _rig()
        var id = _freed(rig, "broken")
        var key = keys.allocation(id) if which == 0 else keys.job(id)
        _put_raw(rig.recording, key, [UInt8(FORMAT), UInt8(0)])
        var error = _freed_error(rig.jobs)
        assert_true(Bool(error))
        assert_true(error.value() == JobStoreError.corrupt(key, DecodeError.truncated()))


def main() raises:
    test_the_freed_runs_are_read_newest_first_a_page_at_a_time_in_batched_reads()
    test_the_freed_runs_are_read_oldest_first_when_asked()
    test_a_freed_entry_whose_row_is_gone_or_a_later_build_wrote_is_passed_over()
    test_a_freed_row_that_does_not_parse_is_the_reads_error()
    print("test_store_freed: PASS")
