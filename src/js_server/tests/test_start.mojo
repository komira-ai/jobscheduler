# =============================================================================
# test_start.mojo: the server's start and its lanes (js_server.server,
# js_server.lanes).
#
# Section 3.2 of docs/design/mojo-jobscheduler.md: the server starts the
# workers of the work-stealing runtime (the CPUs the process may use, from
# host_probe, where the Rust server takes tokio's default in
# crates/js-lease-server/src/program.rs), a store lane of the store's session
# count, a Listen lane of 1 and a Pass lane of 1, and writes their sizes to its
# start line. The cases:
#   * the start line names the size of each lane, word for word, with the
#     store's default of 8 sessions;
#   * the sizes on the line are read from the lanes the start made, not
#     copied from what it was asked for: a start with other counts writes
#     those, and each lane has that many threads;
#   * the line itself, from given sizes;
#   * a server with no store (`Server.without_store`) has an empty store slot
#     of 0 sessions, its line says `store 0`, and a call on the slot is
#     refused by name;
#   * a start with no session or no worker is refused by name, with the text
#     of the part that refuses it.
#
# Each start names its worker count, so no case depends on the CPUs of the
# host the test runs on.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_config.config import Limits
from js_state import Fake, Flaw, Store

from async_rt.runtime.io_lane import IoWork
from async_rt.work_stealing.step_io import StepIo
from async_rt.work_stealing.task_cell import StealableTask, TaskStep
from js_server.lanes import LaneSizes, start_line
from js_server.server import Server
from js_store.lane import DEFAULT_SESSIONS, StoreCall


struct _Task(StealableTask):
    """A task that finishes at once: the start spawns none."""

    comptime Output = Int

    var a: Int

    def __init__(out self, a: Int):
        self.a = a

    def step(mut self, mut io: StepIo) -> TaskStep[Int]:
        return TaskStep[Int].done(self.a)

    def __deinit__(deinit self):
        pass


struct _Call(StoreCall):
    """A store call that does nothing: the start makes none."""

    def __init__(out self):
        pass

    def call[S: Store](mut self, store: S) raises:
        pass


struct _Work(IoWork):
    """Work for the Listen and Pass lanes that does nothing."""

    def __init__(out self):
        pass

    def run(mut self) raises:
        pass


comptime _Started = Server[_Task, Fake, _Call, _Work]


def _fake() -> Fake:
    return Fake.with_flaw(ManualClock(), Flaw.NONE)


def test_the_start_line_names_the_size_of_each_lane() raises:
    """Three workers and the store's default sessions: the line names the
    workers, the store lane's 8 sessions, and the Listen and Pass lanes of
    one thread each."""
    var server = _Started(Limits.default(), _fake(), DEFAULT_SESSIONS, Optional[Int](3))
    assert_equal(
        server.start_line("1.2.3"),
        "js-lease-server: starting 1.2.3: workers 3, store 8, listen 1, pass 1",
    )


def test_the_sizes_on_the_line_are_read_from_the_lanes_the_start_made() raises:
    """Two workers and five sessions: the line names those, and each lane
    has that many threads."""
    var server = _Started(Limits.default(), _fake(), 5, Optional[Int](2))
    var sizes = server.sizes()
    assert_equal(sizes.workers, 2)
    assert_equal(sizes.store, 5)
    assert_equal(sizes.listen, 1)
    assert_equal(sizes.placement, 1)
    assert_equal(server.runtime.worker_count(), 2)
    assert_equal(server.store.sessions(), 5)
    assert_equal(server.listen.thread_count(), 1)
    assert_equal(server.placement.thread_count(), 1)
    assert_equal(server.listen.name(), "js-listen")
    assert_equal(server.placement.name(), "js-pass")
    assert_equal(
        server.start_line("2.0.0"),
        "js-lease-server: starting 2.0.0: workers 2, store 5, listen 1, pass 1",
    )


def test_a_server_over_a_shared_store_sizes_its_store_lane_as_given() raises:
    """A server over a store the job tables hold too: its store lane has the
    sessions it was given, and the line names them (js_store's lane test
    holds that the lane writes to the shared store itself)."""
    var shared = ArcPointer[Fake](_fake())
    var server = _Started.over_shared(Limits.default(), shared, DEFAULT_SESSIONS, Optional[Int](2))
    assert_true(server.store.present())
    assert_equal(server.store.sessions(), 8)
    assert_equal(
        server.start_line("3.1.0"),
        "js-lease-server: starting 3.1.0: workers 2, store 8, listen 1, pass 1",
    )


def test_the_line_of_given_sizes() raises:
    """The line, from sizes given to it."""
    assert_equal(
        start_line("0.9.1", LaneSizes(workers=16, store=8, listen=1, placement=1)),
        "js-lease-server: starting 0.9.1: workers 16, store 8, listen 1, pass 1",
    )


def test_a_server_with_no_store_has_no_store_lane_and_its_line_says_store_0() raises:
    """`without_store` starts the workers and the Listen and Pass lanes only:
    the store slot is empty with 0 sessions, the line names `store 0`, a
    store call is refused by name, and no worker is still refused by
    host_probe's text."""
    var server = _Started.without_store(Limits.default(), Optional[Int](3))
    var sizes = server.sizes()
    assert_equal(sizes.workers, 3)
    assert_equal(sizes.store, 0)
    assert_equal(sizes.listen, 1)
    assert_equal(sizes.placement, 1)
    assert_false(server.store.present())
    assert_equal(server.store.sessions(), 0)
    assert_equal(
        server.start_line("1.2.3"),
        "js-lease-server: starting 1.2.3: workers 3, store 0, listen 1, pass 1",
    )
    var refused = String()
    try:
        _ = server.store.submit(_Call())
    except e:
        refused = String(e)
    assert_equal(refused, "js-store: the server has no store")
    var started = _Started(Limits.default(), _fake(), 2, Optional[Int](1))
    assert_true(started.store.present())
    var workers = String()
    try:
        _ = _Started.without_store(Limits.default(), Optional[Int](0))
    except e:
        workers = String(e)
    assert_equal(workers, "host_probe: worker_threads must be at least 1 (worker_threads=0)")


def test_a_start_with_no_session_or_no_worker_is_refused_by_name() raises:
    """No session: the store lane's refusal. No worker: host_probe's."""
    var sessions = String()
    try:
        _ = _Started(Limits.default(), _fake(), 0, Optional[Int](2))
    except e:
        sessions = String(e)
    assert_equal(sessions, "js-store: the store's session count must be at least 1, got 0")
    var workers = String()
    try:
        _ = _Started(Limits.default(), _fake(), DEFAULT_SESSIONS, Optional[Int](0))
    except e:
        workers = String(e)
    assert_equal(workers, "host_probe: worker_threads must be at least 1 (worker_threads=0)")
    assert_false(sessions == workers)
    assert_true(workers.startswith("host_probe:"))


def main() raises:
    test_the_start_line_names_the_size_of_each_lane()
    test_the_sizes_on_the_line_are_read_from_the_lanes_the_start_made()
    test_a_server_over_a_shared_store_sizes_its_store_lane_as_given()
    test_the_line_of_given_sizes()
    test_a_server_with_no_store_has_no_store_lane_and_its_line_says_store_0()
    test_a_start_with_no_session_or_no_worker_is_refused_by_name()
    print("test_start: PASS")
