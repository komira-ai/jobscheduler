# =============================================================================
# test_job_open.mojo: the open of the job store (js_store.job_open).
#
# The ports of the tests of crates/js-lease-server/src/job_store.rs that open
# the store alone (the ones that make another server write the tables while the
# open runs are the checks of `JobStore.raise_at_boot` and `JobStore.new` that
# src/js_jobs_suite holds). The cases:
#   * the store is opened beside the state file under its suffix, owner-only,
#     with the retention it was given, and a second open while the first is held
#     is refused naming the flag, with the file's name in the reason;
#   * opening the store is the boot: a queued job written before it is given a
#     deadline floor of at least the open plus the grace, and a second open
#     keeps a floor of at least the first;
#   * a directory in the file's place, and a file that is not a state store, are
#     refused naming the flag (the file left as it was);
#   * over a state store that is given, an open no other server races reads once
#     and logs one line saying how many rows it raised, reads no whole job table,
#     and raises the queued job;
#   * a schema row the open cannot read refuses the start at once, naming the flag
#     and the row, and commits nothing; a store whose clock fails does the same,
#     with the store's reason;
#   * the feed handle of the open trims the feed it was given the count of.
#
# Each open's lines are read from a capturing `LogSink`, without a time.
# =============================================================================

from std.memory import ArcPointer
from std.os.path import exists
from std.testing import assert_equal, assert_false, assert_true

from atomic_alias import AtomicI32
from clock import ManualClock
from js_config.refusal import StartupError
from js_jobs import BOOT_GRACE_NS, JobId, JobStore, NewJob, RandomIds, Retention
from js_jobs.codec.fixtures import full_spec
from js_jobs.keys import JOB, SCHEMA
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
from js_state.recording import RecordingStore
from js_state.store import provided_txn
from libc.at_calls import at_cwd, mkdirat
from libc.path_calls import lstat
from runtime_paths import test_tmpdir

from js_store.job_open import JobStoreSetup, open_beside, open_kept

comptime _FLAG = "--job-listen"
comptime _SECOND_NS = UInt64(1_000_000_000)


struct _NoClock(Store):
    """A store that forwards to a `Fake` and fails every read of its clock."""

    var inner: ArcPointer[Fake]

    def __init__(out self, var inner: Fake):
        self.inner = ArcPointer[Fake](inner^)

    def apply_batch(self, var batch: List[Txn]) raises StoreError -> List[Outcome]:
        return self.inner[].apply_batch(batch^)

    def get(self, key: String) raises StoreError -> Optional[Versioned]:
        return self.inner[].get(key)

    def get_many(self, keys: List[String]) raises StoreError -> List[Entry]:
        return self.inner[].get_many(keys)

    def scan_prefix(self, prefix: String) raises StoreError -> List[Entry]:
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
        raise StoreError.failed(String("the clock is gone"))

    def txn(self, var txn: Txn) raises StoreError -> Outcome:
        return provided_txn(self, txn^)

    def txn_stamped[B: TxnBuilder](self, mut build: B) raises StoreError -> Optional[Outcome]:
        return self.inner[].txn_stamped(build)

    def head(self) raises StoreError -> Optional[Revision]:
        return self.inner[].head()

    def claim_decide[D: ClaimDecider](self, claim: List[String], mut decide: D) raises StoreError -> Claim:
        return self.inner[].claim_decide(claim, decide)

    def notify(self, notices: List[Notice]):
        self.inner[].notify(notices)


def _scratch(name: String) raises -> String:
    """A new directory of this test program's own, named `name`."""
    var dir = test_tmpdir() + "/" + name
    _ = mkdirat(at_cwd(), dir, 0o700)
    return dir


def _setup(retention_secs: UInt64, feed: UInt64 = 100_000) raises -> JobStoreSetup:
    """The setup of a job store that keeps ended jobs for `retention_secs`
    and freed allocations for twice that."""
    return JobStoreSetup(
        String(_FLAG),
        Retention.new(retention_secs * _SECOND_NS),
        feed,
        Retention.new(2 * retention_secs * _SECOND_NS),
    )


def _queued(id: JobId) -> NewJob:
    """A new job with the id `id`."""
    return NewJob(
        id=Optional[JobId](id.copy()), spec=full_spec(), priority=0, client=None
    )


def _open_line(home: String, raised: Int) -> String:
    """The line an open says when it is open, having raised `raised` rows."""
    return String('INFO the job store is open home="') + home + '" raised=' + String(raised)


def _refusal_beside(state: String, setup: JobStoreSetup) -> Optional[StartupError]:
    """What the open beside `state` is refused with; none when it opens."""
    try:
        var opened = open_beside(state, ManualClock(), RandomIds(), setup, LogSink())
        _ = opened^
    except refused:
        return Optional[StartupError](refused^)
    return Optional[StartupError]()


def _refused_beside(state: String) raises -> StartupError:
    """`_refusal_beside`; the test fails when the job store opens."""
    var refusal = _refusal_beside(state, _setup(60))
    if not refusal:
        raise Error("the job store opened where it should be refused")
    return refusal.take()


def _refusal_kept[S: Store](store: ArcPointer[S], setup: JobStoreSetup) -> Optional[StartupError]:
    """What the open in the state store `store` is refused with; none when it
    opens."""
    try:
        var opened = open_kept(store, RandomIds(), setup, LogSink())
        _ = opened^
    except refused:
        return Optional[StartupError](refused^)
    return Optional[StartupError]()


def test_the_store_is_opened_once_beside_the_state_file_with_its_retention() raises:
    """The file is made beside the state file under its suffix, owner-only,
    the retention is the setting's, and a second open while the first is held
    is refused naming the flag, with the file in the reason."""
    var dir = _scratch("beside")
    var state = dir + "/leases.toml"
    var file = state + ".jobs"
    var sink = LogSink.capturing()
    var opened = open_beside(state, ManualClock(), RandomIds(), _setup(259_200), sink)
    assert_true(exists(file))
    assert_equal(lstat(file).value().mode & 0o777, 0o600)
    assert_true(opened.jobs[].retention() == _setup(259_200).retention)
    assert_true(opened.jobs[].allocation_retention() == _setup(259_200).allocation_retention)
    assert_equal(sink.text(), _open_line(file, 0) + "\n")
    var second = _refused_beside(state)
    assert_equal(second.flag, "--job-listen")
    assert_true("leases.toml.jobs" in second.reason, String(second))
    _ = opened^


def test_opening_the_store_raises_the_deadlines_for_the_boot() raises:
    """A queued job written before the open has a deadline floor of at least
    the open plus the grace after it, and a second open keeps a floor of at
    least the first."""
    var dir = _scratch("boot")
    var state = dir + "/leases.toml"
    var clock = ManualClock()
    var opened = open_beside(state, clock.copy(), RandomIds(), _setup(60), LogSink())
    var id = JobId.parse("job-q")
    var queued = opened.jobs[].insert_queued(_queued(id))
    assert_false(Bool(queued.record.deadline_floor))
    _ = opened^
    var sink = LogSink.capturing()
    var reopened = open_beside(state, clock.copy(), RandomIds(), _setup(60), sink)
    var first = reopened.jobs[].get_job(id).value().deadline_floor.value()
    assert_true(first >= queued.record.submitted_at.saturating_add(BOOT_GRACE_NS))
    assert_equal(sink.text(), _open_line(state + ".jobs", 1) + "\n")
    _ = reopened^
    var again = open_beside(state, clock.copy(), RandomIds(), _setup(60), LogSink())
    assert_true(again.jobs[].get_job(id).value().deadline_floor.value() >= first)


def test_a_directory_in_the_files_place_is_refused_naming_the_flag() raises:
    """A directory where the store's file goes is refused naming the flag,
    with the path in the reason."""
    var dir = _scratch("directory")
    var state = dir + "/leases.toml"
    _ = mkdirat(at_cwd(), state + ".jobs", 0o700)
    var refused = _refused_beside(state)
    assert_equal(refused.flag, "--job-listen")
    assert_true("leases.toml.jobs" in refused.reason, String(refused))


def test_a_file_that_is_not_a_state_store_is_refused_naming_the_flag() raises:
    """The refusal names the flag, and the file's bytes are as they were."""
    var dir = _scratch("garbage")
    var state = dir + "/leases.toml"
    var text = "this is not a SQLite database, and it is long enough"
    with open(state + ".jobs", "w") as f:
        f.write(text)
    var refused = _refused_beside(state)
    assert_equal(refused.flag, "--job-listen")
    with open(state + ".jobs", "r") as f:
        assert_equal(f.read(), text)


def _kept_with_a_queued_job() raises -> RecordingStore[Fake]:
    """A recording store over a fake that holds the queued job `job-q`, whose
    tables an earlier open made."""
    var store = RecordingStore[Fake](ArcPointer[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE)))
    var first = open_kept(ArcPointer[RecordingStore[Fake]](store.copy()), RandomIds(), _setup(60), LogSink())
    _ = first.jobs[].insert_queued(_queued(JobId.parse("job-q")))
    return store^


def test_an_open_no_other_server_races_reads_once_and_logs_one_line() raises:
    """The open over a state store raises the queued job, reads no whole job
    table, and says one line, that it is open."""
    var store = _kept_with_a_queued_job()
    store.clear()
    var sink = LogSink.capturing()
    var opened = open_kept(ArcPointer[RecordingStore[Fake]](store.copy()), RandomIds(), _setup(60), sink)
    var reads = store.reads()
    var scans = 0
    for i in range(len(reads)):
        if reads[i].is_scan_prefix() and reads[i].key == String(JOB):
            scans += 1
    assert_equal(scans, 0)
    assert_equal(sink.text(), _open_line("the state store", 1) + "\n")
    assert_true(Bool(opened.jobs[].get_job(JobId.parse("job-q")).value().deadline_floor))


def test_a_row_the_open_cannot_read_refuses_the_start_at_once() raises:
    """A schema row that is not one refuses the start naming the flag and the
    row, and commits nothing."""
    var fake = ArcPointer[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE))
    _ = fake[].txn(Txn().put(String(SCHEMA), "not a schema", Cond.any()))
    var commits = fake[].commit_stats()
    var refusal = _refusal_kept(fake, _setup(60))
    assert_true(Bool(refusal), "the open of an unreadable row is refused")
    var refused = refusal.take()
    assert_equal(refused.flag, "--job-listen")
    assert_true(String(SCHEMA) in refused.reason, String(refused))
    assert_equal(fake[].commit_stats(), commits)


def test_a_store_that_fails_at_the_open_refuses_the_start_at_once() raises:
    """A store whose clock cannot be read refuses the start naming the flag
    and the store's reason, and commits nothing."""
    var store = ArcPointer[_NoClock](_NoClock(Fake.with_flaw(ManualClock(), Flaw.NONE)))
    var commits = store[].commit_stats()
    var refusal = _refusal_kept(store, _setup(60))
    assert_true(Bool(refusal), "the open over a store without a clock is refused")
    assert_equal(String(refusal.take()), "--job-listen: state store failure: the clock is gone")
    assert_equal(store[].commit_stats(), commits)


def test_the_feed_handle_trims_the_feed_of_the_store_it_was_given() raises:
    """With a feed retention of 1, a pass deletes every change but the
    newest."""
    var fake = ArcPointer[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE))
    var opened = open_kept(fake, RandomIds(), _setup(60, 1), LogSink())
    var head = fake[].head().value().n
    assert_true(head > 1, "the open wrote the schema row")
    assert_equal(opened.feed.pass_once(), head - 1)
    assert_equal(opened.feed.pass_once(), UInt64(0))
    assert_true(opened.store[].head().value().n == head)


def main() raises:
    test_the_store_is_opened_once_beside_the_state_file_with_its_retention()
    test_opening_the_store_raises_the_deadlines_for_the_boot()
    test_a_directory_in_the_files_place_is_refused_naming_the_flag()
    test_a_file_that_is_not_a_state_store_is_refused_naming_the_flag()
    test_an_open_no_other_server_races_reads_once_and_logs_one_line()
    test_a_row_the_open_cannot_read_refuses_the_start_at_once()
    test_a_store_that_fails_at_the_open_refuses_the_start_at_once()
    test_the_feed_handle_trims_the_feed_of_the_store_it_was_given()
    print("test_job_open: PASS")
