# =============================================================================
# test_job_sizes_busy.mojo: a start's load of the job sizes the store keeps
# (`begin`) while the store is busy: its statements ended at the
# `statement_timeout`, or its connection lost. The waits between the loads are
# recorded, not slept.
#
# The port of the four tests of
# crates/js-lease-server/src/job_sizes_busy_tests.rs:
# a_start_reads_the_kept_sizes_again_while_the_store_is_busy_and_loads_them,
# a_load_refused_after_its_take_over_is_read_again_and_writes,
# a_start_whose_store_stays_busy_stops_at_its_bound_and_teaches_from_the_ended_jobs
# and
# a_start_over_postgres_whose_take_over_times_out_loads_the_sizes_at_its_next_try.
#
# Differences from the Rust tests:
# - The pause a start is given is a `Pause` (`RecordedPause`, or a struct here
#   that also changes what the store fails); Rust's closures become their
#   `wait`, and the waits are nanoseconds (`FIRST_PAUSE` doubled at each wait
#   after the first).
# - The placer is a `JobSizes` and its clock is the farm time each call is
#   given; the job Rust places through `place_jobs` is placed through
#   `sizes_pass` (testing_sizes.mojo), as in test_job_sizes.mojo. The lines are
#   those of the `JobSizes`'s `PlaceLog`.
# - The Postgres test runs over the test server of src/js_state_testdb. The row
#   lock another session holds in Rust (`SELECT ... FOR UPDATE` on the head's
#   row) is a `Pending` of the store, a transaction held at its commit, which
#   blocks every other writer at the commit head, the take-over among them;
#   the pause lets it go by dropping it (Rust rolls the other session back).
#   The store's `statement_timeout` is 200 ms where Rust gives one second:
#   nothing lets the lock go before the start's first wait, so the length of
#   the timeout decides nothing the test asserts.
#
# Catches: a start that teaches the sizes from the ended jobs, or starts with
# none, after one busy statement (what a restart did while the store ended
# statements at their timeout), a start that does not read again after a lost
# connection, and one that stops reading a try before its bound; a second try
# that finds its own take-over and gives the sizes up as another server's, or
# writes no more; a start that waits for a busy store without end, and one
# that gives up the ended jobs too; a start that loses the kept sizes to a
# statement the store ended at its timeout.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from clock import ManualClock
from js_jobs import Booked, IdSource, JobId, JobStore, RandomIds, ResourceUsage
from js_state import Cond, ResumeToken, Store, StoreError, Txn
from js_state.postgres import PostgresConfig, PostgresStore, Timeouts
from js_state.postgres.pending import Pending
from js_state.postgres.schema import apply, embedded, latest
from js_state_testdb import TestServer
from js_types.sched import FarmTime

from js_server_passes.sizes import (
    FIRST_PAUSE,
    LOAD_TRIES,
    Pause,
    Taught,
    begin,
)
from js_server_passes.testing import tables
from js_server_passes.testing_rig import Under
from js_server_passes.testing_sizes import (
    NoPause,
    RecordedPause,
    all_said,
    measured,
    naming_nothing,
    on_host_a,
    ran_on,
    said,
    sizes_pass,
)

comptime _Pg = PostgresStore[ManualClock]

comptime _DB = "sizes_busy"

# What Postgres says of a statement it ended at its `statement_timeout`, as the
# store reports it.
comptime _TIMED_OUT = "ERROR: canceling statement due to statement timeout (SQLSTATE 57014)"

# What the store says of a connection that was gone.
comptime _LOST = "connection closed"

comptime _WARN = " WARN the job sizes kept in the store were not read: the store is busy, they are read again error=state store "

comptime _LOADED = " INFO the job sizes were loaded from the store: the first pass sizes every job as the last server did summaries="


def _at(ms: UInt64) -> FarmTime:
    """The placer's farm time `ms` milliseconds from its origin."""
    return FarmTime.from_millis(ms)


def _doubling(waits: Int) -> List[UInt64]:
    """The waits of a start, in order: `FIRST_PAUSE`, doubled at each wait
    after it."""
    var out = List[UInt64]()
    for at in range(waits):
        out.append(FIRST_PAUSE * (UInt64(1) << UInt64(at)))
    return out^


def _same_waits(got: List[UInt64], want: List[UInt64]) raises:
    """Asserts that `got` are the waits `want`, in order."""
    assert_equal(len(got), len(want), "how many waits")
    for at in range(min(len(got), len(want))):
        assert_equal(got[at], want[at], "wait " + String(at))


def _booked[
    S: Store, I: IdSource
](jobs: JobStore[S, I], id: JobId) raises -> Booked:
    """What `id` booked."""
    return jobs.get_allocation(id).value().booked


def _kept_by_a_first_server[
    S: Store, I: IdSource
](jobs: JobStore[S, I], clock: ManualClock) raises -> JobId:
    """The job sizes a server taught from three measured runs and kept in the
    store of `jobs`, and the job of the rig's class naming nothing that it
    placed with them; answers that job."""
    for at in range(3):
        ran_on(jobs, clock, "measured-" + String(at), Optional[ResourceUsage](measured()))
    var first = on_host_a()
    var taught = begin(jobs, first, _at(0), NoPause())
    var before = naming_nothing(jobs, "before")
    var placed = sizes_pass(jobs, first, _at(0))
    assert_equal(len(placed), 1)
    assert_true(placed[0] == before)
    assert_equal(taught.teach(jobs, first, _at(0)), Taught.read(3))
    clock.advance_ns(60_000_000_000)
    return before^


struct _Refusing(Copyable, Movable, Pause):
    """A pause that records its waits and, at each, makes the store refuse the
    next read as the script of the first test says: a lost connection after the
    first wait, a busy store after each other, and a refused first read of the
    next try while fewer than `refused` waits were made."""

    var waits: RecordedPause
    var store: ArcPointer[Under]
    var refused: Int

    def __init__(out self, store: ArcPointer[Under], refused: Int):
        self.waits = RecordedPause()
        self.store = store.copy()
        self.refused = refused

    def wait(self, duration_ns: UInt64):
        """Records the wait, and sets what the store fails next."""
        self.waits.wait(duration_ns)
        var made = len(self.waits.waits())
        var error = StoreError.unavailable(_TIMED_OUT)
        if made == 1:
            error = StoreError.disconnected(_LOST)
        self.store[].fail_with(error^)
        if made < self.refused:
            self.store[].fail_read_after(0)


struct _StillBusy(Copyable, Movable, Pause):
    """A pause that records its waits and makes the store refuse the first read
    of the next try."""

    var waits: RecordedPause
    var store: ArcPointer[Under]

    def __init__(out self, store: ArcPointer[Under]):
        self.waits = RecordedPause()
        self.store = store.copy()

    def wait(self, duration_ns: UInt64):
        """Records the wait, and fails the next read."""
        self.waits.wait(duration_ns)
        self.store[].fail_read_after(0)


struct _LetGo(Copyable, Movable, Pause):
    """A pause that records its waits and, at the first, lets go of the
    transaction a session holds at its commit."""

    var waits: RecordedPause
    var held: ArcPointer[Optional[Pending]]

    def __init__(out self, var held: Pending):
        self.waits = RecordedPause()
        self.held = ArcPointer[Optional[Pending]](Optional[Pending](held^))

    def wait(self, duration_ns: UInt64):
        """Records the wait, and lets the held transaction go (it rolls back)."""
        self.waits.wait(duration_ns)
        ref held = self.held[]
        if held:
            _ = held.take()


def test_a_start_reads_the_kept_sizes_again_while_the_store_is_busy_and_loads_them() raises:
    var r = tables()
    var before = _kept_by_a_first_server(r.jobs, r.clock)
    var rows = len(r.jobs.sizes_rows(Optional[ResumeToken]()).rows)
    var second = on_host_a()
    r.store[].fail_with(StoreError.unavailable(_TIMED_OUT))
    r.store[].fail_read_after(0)
    var refused = LOAD_TRIES - 1
    var pause = _Refusing(r.store.copy(), refused)
    _ = second.log.taken()
    var sizes = begin(r.jobs, second, _at(0), pause.copy())
    _same_waits(pause.waits.waits(), _doubling(refused))
    var text = second.log.taken()
    var said_again = all_said(text, "read again")
    assert_equal(len(said_again), 4)
    assert_equal(said_again[0], _WARN + "busy: " + _TIMED_OUT + " tries=1 wait_secs=1")
    assert_equal(said_again[1], _WARN + "connection lost: " + _LOST + " tries=2 wait_secs=2")
    assert_equal(said_again[2], _WARN + "busy: " + _TIMED_OUT + " tries=3 wait_secs=4")
    assert_equal(said_again[3], _WARN + "busy: " + _TIMED_OUT + " tries=4 wait_secs=8")
    assert_equal(
        said(text, "were loaded"),
        _LOADED + String(rows) + " classes=0 unread=0 live=1 writes=true",
    )
    assert_equal(len(all_said(text, "taught from the ended jobs")), 0)
    assert_equal(
        sizes.teach(r.jobs, second, _at(0)),
        Taught.Nothing,
        "nothing taught from the ended jobs",
    )
    var after = naming_nothing(r.jobs, "after")
    var placed = sizes_pass(r.jobs, second, _at(0))
    assert_equal(len(placed), 1)
    assert_true(placed[0] == after)
    assert_true(_booked(r.jobs, after) == _booked(r.jobs, before))


def test_a_load_refused_after_its_take_over_is_read_again_and_writes() raises:
    var r = tables()
    var before = _kept_by_a_first_server(r.jobs, r.clock)
    var rows = len(r.jobs.sizes_rows(Optional[ResumeToken]()).rows)
    var second = on_host_a()
    r.store[].fail_with(StoreError.unavailable(_TIMED_OUT))
    # The head's read passes; the rows' first page, read after the take-over,
    # is refused.
    r.store[].fail_read_after(1)
    var paused = RecordedPause()
    _ = second.log.taken()
    var sizes = begin(r.jobs, second, _at(0), paused.copy())
    _same_waits(paused.waits(), _doubling(1))
    assert_equal(
        said(second.log.taken(), "were loaded"),
        _LOADED + String(rows) + " classes=0 unread=0 live=1 writes=true",
    )
    assert_equal(sizes.teach(r.jobs, second, _at(0)), Taught.Nothing)
    var after = naming_nothing(r.jobs, "after")
    var placed = sizes_pass(r.jobs, second, _at(0))
    assert_equal(len(placed), 1)
    assert_true(placed[0] == after)
    assert_true(_booked(r.jobs, after) == _booked(r.jobs, before))


def test_a_start_whose_store_stays_busy_stops_at_its_bound_and_teaches_from_the_ended_jobs() raises:
    var r = tables()
    _ = _kept_by_a_first_server(r.jobs, r.clock)
    var second = on_host_a()
    r.store[].fail_with(StoreError.unavailable(_TIMED_OUT))
    r.store[].fail_read_after(0)
    var pause = _StillBusy(r.store.copy())
    _ = second.log.taken()
    var sizes = begin(r.jobs, second, _at(0), pause.copy())
    var waits = LOAD_TRIES - 1
    _same_waits(pause.waits.waits(), _doubling(waits))
    var text = second.log.taken()
    assert_equal(len(all_said(text, "read again")), waits)
    assert_equal(
        said(text, "taught from the ended jobs"),
        " WARN the job sizes kept in the store were not read: they are taught"
        " from the ended jobs error=state store busy: " + _TIMED_OUT,
    )
    assert_equal(sizes.teach(r.jobs, second, _at(0)), Taught.read(3))


def test_a_start_over_postgres_whose_take_over_times_out_loads_the_sizes_at_its_next_try(
    server: TestServer,
) raises:
    var config = PostgresConfig.parse(server.config_url(_DB))
    _ = apply(config.copy(), embedded(), latest())
    var clock = ManualClock()
    var serving = ArcPointer[_Pg](_Pg.open(config.copy()).with_clock(clock.copy()))
    var jobs = JobStore[_Pg, RandomIds].new(serving.copy(), RandomIds())
    var before = _kept_by_a_first_server(jobs, clock)
    var limits = Timeouts.default()
    limits.statement = Optional[UInt64](UInt64(200_000_000))
    var other = ArcPointer[_Pg](
        _Pg.open(config.copy().with_timeouts(limits.copy())).with_clock(clock.copy())
    )
    var starting = JobStore[_Pg, RandomIds].new(other.copy(), RandomIds())
    # Another session holds the commit head, so the start's take-over of the
    # stored head waits on it past the statement timeout.
    var holding = serving[].begin(Txn().put("held", "1", Cond.any()))
    var pause = _LetGo(holding^)
    var second = on_host_a()
    _ = second.log.taken()
    var sizes = begin(starting, second, _at(0), pause.copy())
    var lines = second.log.taken()
    var text = String("\n").join(lines)
    var refused = all_said(lines, "read again")
    assert_true(len(refused) > 0, text)
    var first = refused[0].copy()
    assert_true(
        first.find("error=state store busy: ").or_else(-1) >= 0
        and first.find("canceling statement due to statement timeout").or_else(-1) >= 0
        and first.endswith(" tries=1 wait_secs=1"),
        text,
    )
    assert_equal(pause.waits.waits()[0], FIRST_PAUSE)
    assert_equal(len(all_said(lines, "were loaded")), 1, text)
    assert_equal(
        sizes.teach(starting, second, _at(0)),
        Taught.Nothing,
        "nothing taught from the ended jobs",
    )
    var after = naming_nothing(starting, "after")
    var placed = sizes_pass(starting, second, _at(0))
    assert_equal(len(placed), 1)
    assert_true(placed[0] == after)
    assert_true(_booked(starting, after) == _booked(starting, before))


def main() raises:
    test_a_start_reads_the_kept_sizes_again_while_the_store_is_busy_and_loads_them()
    test_a_load_refused_after_its_take_over_is_read_again_and_writes()
    test_a_start_whose_store_stays_busy_stops_at_its_bound_and_teaches_from_the_ended_jobs()
    var server = TestServer.start()
    server.create_database(_DB)
    test_a_start_over_postgres_whose_take_over_times_out_loads_the_sizes_at_its_next_try(server)
    print("test_job_sizes_busy: PASS")
