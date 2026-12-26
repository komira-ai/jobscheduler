# =============================================================================
# test_store_jobs.mojo: the job store's own plumbing: the schema row, a source
# of ids that fails, the log lines of a list and of a tick, and a stamped write
# whose build fails.
#
# The port of crates/js-jobs/src/store/tests.rs, on the in-memory store of
# js_state. Differences from the Rust code:
#   - A log is a `LogSink.capturing()` and the tests read `text()`; Rust reads
#     the lines of a tracing subscriber.
#   - `a_backfill_and_a_raise_that_read_rows_again_each_say_so_once_with_the_count`
#     is deferred: it calls the `said_again` functions of the index and ending
#     topics, which Rust prints through the global subscriber; the Mojo
#     `LogSink` is set on a job store, and the two topics say through it. It is
#     ported with those topics' tests.
#   - The stamped write is made from `stamped` and `stamped_run` of
#     store/_io.mojo, the primitives Rust's `write_stamped` is made of.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from clock import ManualClock

from js_state import Cond, Fake, Flaw, Store, StoreTime, Txn, Version, Versioned
from js_types import HostId, JobId

from js_jobs import keys
from js_jobs._log import LogSink
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import LATER_FORMAT, full_spec
from js_jobs.error import JobStoreError
from js_jobs.ids import IdSource, MintError, RandomIds
from js_jobs.record import Booked
from js_jobs.store._io import StampedBuild, stamped, stamped_run
from js_jobs.store.core import SCHEMA_VERSION, _Core
from js_jobs.store.index import Backfill
from js_jobs.store.job_store import JobStore
from js_jobs.store.jobs import NewJob, get_job, schema_of


def _fake() -> ArcPointer[Fake]:
    return ArcPointer[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE))


def _be(value: UInt32) -> List[UInt8]:
    var out = List[UInt8]()
    out.append(UInt8((value >> 24) & 0xFF))
    out.append(UInt8((value >> 16) & 0xFF))
    out.append(UInt8((value >> 8) & 0xFF))
    out.append(UInt8(value & 0xFF))
    return out^


def _put(store: ArcPointer[Fake], key: String, var value: List[UInt8]) raises:
    var outcome = store[].txn(Txn().put(key, value^, Cond.any()))
    assert_true(outcome.is_ok())


def test_the_schema_row_is_written_once_and_a_higher_version_is_accepted() raises:
    """Opening a store writes this build's schema version; a row of a higher
    version is accepted and kept. Catches a store that writes the schema row
    again over a later build's, or refuses a version above its own."""
    var store = _fake()
    var jobs = JobStore.new(store, RandomIds())
    assert_equal(jobs.stored_schema(), SCHEMA_VERSION)
    var row = store[].get(String(keys.SCHEMA))
    assert_true(Bool(row))
    assert_equal(row.value().value, _be(SCHEMA_VERSION))

    _put(store, String(keys.SCHEMA), _be(7))
    var later = JobStore.new(store, RandomIds())
    assert_equal(later.stored_schema(), UInt32(7))
    var kept = store[].get(String(keys.SCHEMA))
    assert_true(Bool(kept))
    assert_equal(kept.value().value, _be(7))


def _open_error(store: ArcPointer[Fake]) -> Optional[JobStoreError]:
    try:
        _ = JobStore.new(store, RandomIds())
        return None
    except e:
        return Optional[JobStoreError](e^)


def test_a_schema_row_that_is_not_four_bytes_is_corrupt() raises:
    """A schema row of three bytes refuses the open as `Corrupt` with
    `BadLength`; `schema_of` of no row is `Corrupt` with `Missing`, of a four
    byte row its big-endian number. Catches a schema row of another width read
    as some version rather than refused."""
    var store = _fake()
    var short = List[UInt8]()
    short.append(1)
    short.append(2)
    short.append(3)
    _put(store, String(keys.SCHEMA), short^)
    var refused = _open_error(store)
    assert_true(Bool(refused))
    assert_equal(
        refused.value(),
        JobStoreError.corrupt(String(keys.SCHEMA), DecodeError.bad_length(0)),
    )

    var missing = Optional[JobStoreError]()
    try:
        _ = schema_of(None)
    except e:
        missing = Optional[JobStoreError](e^)
    assert_true(Bool(missing))
    assert_equal(
        missing.value(),
        JobStoreError.corrupt(String(keys.SCHEMA), DecodeError.missing(0)),
    )

    var read = schema_of(
        Optional[Versioned](
            Versioned(value=_be(3), version=Version(1), expires_at=None)
        )
    )
    assert_equal(read, UInt32(3))


struct _Broken(IdSource, Copyable, Movable):
    """A source whose every draw fails."""

    def __init__(out self):
        pass

    def mint(self) raises MintError -> List[UInt8]:
        raise MintError(code=1)


def _new_job(id: Optional[JobId]) -> NewJob:
    return NewJob(id=id.copy(), spec=full_spec(), priority=0, client=None)


def test_a_source_that_cannot_mint_is_an_error_and_writes_nothing() raises:
    """A submit without an id and a placement both draw an id and fail with
    `Mint`; a submit with an id draws nothing; no allocation row is left.
    Catches a failed draw turned into an id (all zeros, say), or one that
    leaves a row behind."""
    var store = _fake()
    var jobs = JobStore.new(store, _Broken())
    var failed = JobStoreError.mint(MintError(code=1))

    var first = Optional[JobStoreError]()
    try:
        _ = jobs.insert_queued(_new_job(None))
    except e:
        first = Optional[JobStoreError](e^)
    assert_true(Bool(first))
    assert_equal(first.value(), failed)

    var id = JobId.parse("a")
    _ = jobs.insert_queued(_new_job(Optional[JobId](id.copy())))

    var second = Optional[JobStoreError]()
    var host_a = HostId.new("host-a")
    try:
        _ = jobs.place(
            id,
            host_a^,
            Booked.shape(2000, 1 << 30, 1 << 32, 1, 0),
        )
    except e:
        second = Optional[JobStoreError](e^)
    assert_true(Bool(second))
    assert_equal(second.value(), failed)

    assert_equal(len(store[].scan_prefix(String(keys.ALLOCATION))), 0)
    assert_equal(len(store[].scan_prefix(String(keys.JOB))), 1)


def _later_row(store: ArcPointer[Fake]) raises:
    var row = List[UInt8]()
    row.append(LATER_FORMAT)
    _put(store, "job/later", row^)


def test_a_tick_logs_each_row_it_leaves() raises:
    """A job row a later build wrote is kept by the tick, and the tick's
    warning names its key. Catches a row a later build wrote that the
    retention tick passes over without a word, or deletes."""
    var store = _fake()
    _later_row(store)
    var sink = LogSink.capturing()
    var jobs = JobStore.new(store, RandomIds()).with_log(sink.copy())
    var deleted = jobs.tick()
    assert_equal(len(deleted), 0)
    assert_true(Bool(store[].get("job/later")))
    var said = sink.text()
    assert_true(
        "a job row a later build wrote is left to its retention" in said
    )
    assert_true("key=job/later" in said)


def test_a_list_logs_each_row_it_skips() raises:
    """A list leaves out a row a later build wrote, names its key in
    `skipped` and warns with the key. Catches a row a later build wrote that a
    list leaves out without a word."""
    var store = _fake()
    _later_row(store)
    var sink = LogSink.capturing()
    var jobs = JobStore.new(store, RandomIds()).with_log(sink.copy())
    var page = jobs.list_jobs(None, None, 1)
    assert_equal(len(page.skipped), 1)
    assert_equal(page.skipped[0], "job/later")
    var said = sink.text()
    assert_true("a job row a later build wrote is left out of the list" in said)
    assert_true("key=job/later" in said)


struct _FailingBuild(StampedBuild, Copyable, Movable):
    """A build that always fails with the error it holds."""

    var error: JobStoreError

    def __init__(out self, var error: JobStoreError):
        self.error = error^

    def build(mut self, now: StoreTime) raises JobStoreError -> Txn:
        raise self.error.copy()


def test_a_stamped_write_whose_build_fails_answers_its_error_and_writes_nothing() raises:
    """A stamped write whose build fails answers the build's error, the store
    is asked for no commit, and the job is not there. Catches a stamped write
    whose build fails and that still writes, or that answers something other
    than the build's error."""
    var store = _fake()
    var core = _Core[Fake, RandomIds](store, RandomIds(), SCHEMA_VERSION)
    var before = store[].commit_stats()
    var id = JobId.parse("never")
    var failed = JobStoreError.stale(id.copy())
    var run = stamped(core, _FailingBuild(failed.copy()))
    var answer = Optional[JobStoreError]()
    try:
        _ = stamped_run(core, run)
    except e:
        answer = Optional[JobStoreError](e^)
    assert_true(Bool(answer))
    assert_equal(answer.value(), failed)
    assert_equal(store[].commit_stats(), before)
    assert_true(not Bool(get_job(core, id)))


def test_a_backfill_writes_as_rusts_debug_does() raises:
    """What a backfill changed writes as Rust's derived `Debug`. Catches the two
    counts swapped or one left out of the text a failed check prints."""
    assert_equal(
        String(Backfill(added=7, removed=2)),
        String("Backfill { added: 7, removed: 2 }"),
    )


def main() raises:
    test_the_schema_row_is_written_once_and_a_higher_version_is_accepted()
    test_a_schema_row_that_is_not_four_bytes_is_corrupt()
    test_a_source_that_cannot_mint_is_an_error_and_writes_nothing()
    test_a_tick_logs_each_row_it_leaves()
    test_a_list_logs_each_row_it_skips()
    test_a_stamped_write_whose_build_fails_answers_its_error_and_writes_nothing()
    test_a_backfill_writes_as_rusts_debug_does()
    print("test_store_jobs: PASS")
