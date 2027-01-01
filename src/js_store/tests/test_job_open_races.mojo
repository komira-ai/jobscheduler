# =============================================================================
# test_job_open_races.mojo: the open of the job store while another server
# writes the rows the open commits to (js_store.job_open).
#
# The ports of the tests `a_boot_raise_that_another_server_beats_nine_times_
# reads_the_row_again_and_holds` and `an_index_backfill_that_another_server_
# beat_reads_the_row_again` of crates/js-lease-server/src/job_store.rs:
#   * a boot raise whose commit another server's write beats nine times in a
#     row reads the row again each time and then holds, in the same open: the
#     open succeeds, the queued job has its floor, the store serves a new job,
#     no read scans the job table, and the open logs exactly two lines, the
#     count of rows read again and that it is open;
#   * an index backfill whose commit another server's write beat reads the
#     row again in the same open: the open succeeds, logs the backfill's line
#     with its count and that it is open, scans no job table, and the index
#     entries the backfill was to write back are there.
#
# Differences from the Rust tests: the second server is a store that forwards
# to the fake and, before each of the next commits, puts the row's value back
# unchanged (so only its version moves), `_Contended`; a read of the job table
# is counted by that store's `scan_prefix`; the log lines are read from a
# capturing `LogSink`, whose lines carry the level and the fields, not the
# module that said them.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from clock import ManualClock
from js_jobs import JobId, JobState, JobStore, NewJob, RandomIds, Retention
from js_jobs.codec.fixtures import full_spec
from js_jobs.keys import ACTIVE, JOB
from js_jobs._log import LogSink
from js_state import (
    Changes,
    Claim,
    ClaimDecider,
    Cond,
    CommitStats,
    Entry,
    Fake,
    Flaw,
    Notice,
    Outcome,
    Revision,
    ScanPage,
    ScanRange,
    Store,
    StoreError,
    StoreTime,
    Txn,
    TxnBuilder,
    Versioned,
)
from js_state.store import provided_txn, provided_txn_stamped

from js_store.job_open import JobStoreSetup, open_kept

comptime _FLAG = "--job-listen"
comptime _SECOND_NS = UInt64(1_000_000_000)


struct _Cell(Movable):
    """What a `_Contended` store counts and holds."""

    var key: String
    """The row the other server writes."""
    var left: Int
    """How many of the next commits it writes before."""
    var job_scans: Int
    """How many scans of the whole job table were made."""

    def __init__(out self, key: String, left: Int):
        self.key = key.copy()
        self.left = left
        self.job_scans = 0


struct _Contended(Store):
    """A store that forwards to a `Fake` and, before each of the next
    commits, makes another server write the row `key` (its value again, so only
    its version moves), so each of them, conditional on the version read
    before, loses. It counts the scans of the whole job table."""

    var inner: ArcPointer[Fake]
    var cell: ArcPointer[_Cell]

    def __init__(out self, var inner: Fake, key: String, left: Int):
        self.inner = ArcPointer[Fake](inner^)
        self.cell = ArcPointer[_Cell](_Cell(key, left))

    def _contend(self) raises StoreError:
        """The other server's write, while it has writes left."""
        if self.cell[].left <= 0:
            return
        self.cell[].left -= 1
        var row = self.inner[].get(self.cell[].key)
        if not row:
            raise StoreError.failed(String("the contended row is gone"))
        _ = self.inner[].txn(
            Txn().put(self.cell[].key.copy(), row.value().value.copy(), Cond.any())
        )

    def apply_batch(self, var batch: List[Txn]) raises StoreError -> List[Outcome]:
        self._contend()
        return self.inner[].apply_batch(batch^)

    def get(self, key: String) raises StoreError -> Optional[Versioned]:
        return self.inner[].get(key)

    def get_many(self, keys: List[String]) raises StoreError -> List[Entry]:
        return self.inner[].get_many(keys)

    def scan_prefix(self, prefix: String) raises StoreError -> List[Entry]:
        if prefix == String(JOB):
            self.cell[].job_scans += 1
        return self.inner[].scan_prefix(prefix)

    def scan_range(self, scan: ScanRange) raises StoreError -> ScanPage:
        return self.inner[].scan_range(scan)

    def changes(self, after: Revision, limit: Int) raises StoreError -> Changes:
        return self.inner[].changes(after, limit)

    def trim_feed(self, before: Revision) raises StoreError -> UInt64:
        return self.inner[].trim_feed(before)

    def reap_expired(self) raises StoreError -> Int:
        return self.inner[].reap_expired()

    def commit_stats(self) -> CommitStats:
        return self.inner[].commit_stats()

    def now(self) raises StoreError -> StoreTime:
        return self.inner[].now()

    def txn(self, var txn: Txn) raises StoreError -> Outcome:
        return provided_txn(self, txn^)

    def txn_stamped[B: TxnBuilder](self, mut build: B) raises StoreError -> Optional[Outcome]:
        return provided_txn_stamped(self, build)

    def head(self) raises StoreError -> Optional[Revision]:
        return self.inner[].head()

    def claim_decide[D: ClaimDecider](self, claim: List[String], mut decide: D) raises StoreError -> Claim:
        self._contend()
        return self.inner[].claim_decide(claim, decide)

    def notify(self, notices: List[Notice]):
        self.inner[].notify(notices)


def _setup() raises -> JobStoreSetup:
    """The setup of a job store that keeps ended jobs for 60 seconds."""
    return JobStoreSetup(
        String(_FLAG),
        Retention.new(60 * _SECOND_NS),
        100_000,
        Retention.new(120 * _SECOND_NS),
    )


def _queued(id: String) raises -> NewJob:
    """A new job with the id `id`."""
    return NewJob(
        id=Optional[JobId](JobId.parse(id)),
        spec=full_spec(),
        priority=0,
        client=None,
    )


def _with_a_queued_job() raises -> ArcPointer[_Contended]:
    """A store over a fake that holds the queued job `job-q`, which a boot
    gives a deadline floor to, so the boot's raise commits; no other server
    writes yet."""
    var store = ArcPointer[_Contended](
        _Contended(Fake.with_flaw(ManualClock(), Flaw.NONE), "job/job-q", 0)
    )
    var first = open_kept(store.copy(), RandomIds(), _setup(), LogSink())
    _ = first.jobs[].insert_queued(_queued("job-q"))
    return store^


def _open_line(raised: Int) -> String:
    """The line the open logs when it is open over a state store, having
    raised `raised` rows."""
    return String('INFO the job store is open home="the state store" raised=') + String(raised)


def test_a_boot_raise_that_another_server_beats_nine_times_reads_the_row_again_and_holds() raises:
    """A boot raise beaten nine times in a row by another server's write of its
    row reads the row again each time and holds: the open succeeds with the
    queued job's floor set, the store serves a new job, no read scans the job
    table, and exactly two lines are logged, the count of rows read again and
    that the store is open. A lost race that refuses the start, one that
    starts the open over from its scans, or one that logs a line per lost
    race, fails it."""
    var store = _with_a_queued_job()
    store[].cell[].key = String("job/job-q")
    store[].cell[].left = 9
    store[].cell[].job_scans = 0
    var sink = LogSink.capturing()
    var opened = open_kept(store.copy(), RandomIds(), _setup(), sink)
    assert_equal(
        store[].cell[].job_scans,
        0,
        "the open of a store this build's layout indexed read the whole job table",
    )
    var lines = sink.lines()
    assert_equal(len(lines), 2, sink.text())
    assert_equal(
        lines[0],
        "INFO the boot's raise read again the rows another server changed before its commit again=9",
    )
    assert_equal(lines[1], _open_line(1))
    assert_true(Bool(opened.jobs[].get_job(JobId.parse("job-q")).value().deadline_floor))
    _ = opened.jobs[].insert_queued(_queued("job-after"))
    assert_true(
        opened.jobs[].get_job(JobId.parse("job-after")).value().state
        == JobState.Queued
    )


def _keys_of(entries: List[Entry]) -> List[String]:
    """The keys of `entries`, in order."""
    var out = List[String]()
    for i in range(len(entries)):
        out.append(entries[i].key.copy())
    return out^


def test_an_index_backfill_that_another_server_beat_reads_the_row_again() raises:
    """An index backfill whose commit another server's write beat reads the row
    again in the same open: the open succeeds, logs the backfill's line with
    the count of rows read again and that it is open, scans no job table, and
    the index entries the backfill was to write back are there. A backfill's
    lost race that refuses the start or starts the open over fails it."""
    var store = _with_a_queued_job()
    # The backfill commits before the raise, so its commit is the one that
    # loses.
    var entries = store[].inner[].scan_prefix(String(ACTIVE))
    assert_true(len(entries) > 0)
    var gone = Txn()
    for i in range(len(entries)):
        gone = gone^.delete(entries[i].key.copy(), Cond.any())
    _ = store[].inner[].txn(gone^)
    store[].cell[].key = String("job/job-q")
    store[].cell[].left = 1
    store[].cell[].job_scans = 0
    var sink = LogSink.capturing()
    var opened = open_kept(store.copy(), RandomIds(), _setup(), sink)
    assert_equal(
        store[].cell[].job_scans,
        0,
        "the open of a store this build's layout indexed read the whole job table",
    )
    var lines = sink.lines()
    assert_equal(len(lines), 2, sink.text())
    assert_equal(
        lines[0],
        "INFO the index backfill read again the rows another server changed while it ran again=1",
    )
    assert_equal(lines[1], _open_line(1))
    var back = _keys_of(store[].inner[].scan_prefix(String(ACTIVE)))
    var before = _keys_of(entries)
    assert_equal(len(back), len(before))
    for i in range(len(back)):
        assert_equal(back[i], before[i])
    _ = opened^


def main() raises:
    test_a_boot_raise_that_another_server_beats_nine_times_reads_the_row_again_and_holds()
    test_an_index_backfill_that_another_server_beat_reads_the_row_again()
    print("test_job_open_races: PASS")
