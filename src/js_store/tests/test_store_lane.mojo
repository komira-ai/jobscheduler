# =============================================================================
# test_store_lane.mojo: the store lane (js_store.lane).
#
# The lane of section 3.2 of docs/design/mojo-jobscheduler.md that replaces the
# blocking pool every store call of the Rust server runs on (`blocking()` in
# crates/js-lease-server/src/util.rs, over at most 8 sessions of
# crates/js-state/src/postgres/session.rs). The cases:
#   * a store call waits for a free session: while the sessions are held, the
#     calls past them wait in the queue, none of them has started, and the lane
#     has no more threads than sessions; once the sessions are let go, every
#     call runs, against the one store the lane was given, on those threads;
#   * the default session count is the store's 8, and a lane made with it has
#     8 threads;
#   * a call that raises hands its error back to its caller, and its session
#     serves the next call;
#   * a call past the most the lane was made to hold waiting is refused, and
#     adds no session; the queue has at least 2 places, for a lane made for
#     fewer;
#   * a session count, or a count of waiting calls, below 1 is refused by name.
#
# No case reads the time or sleeps: each wait for a session thread's progress
# is a bounded loop that raises, naming what it waited for, instead of hanging.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from async_rt.runtime.wake_primitives import cpu_pause
from atomic_alias import AtomicI32, AtomicI64
from clock import ManualClock
from containers.slab import Slab
from js_state import Cond, Fake, Flaw, Store, Txn

from js_store.lane import DEFAULT_SESSIONS, StoreCall, StoreLane, StoreWait

# How many times a bounded wait yields before it gives up: far more than any
# handoff between two threads takes, so reaching it means the handoff broke.
comptime _SPIN_LIMIT = 100_000_000


def _yield():
    """Gives the CPU to another thread: async_rt's `cpu_pause`, which yields
    the thread on every platform."""
    cpu_pause()


struct _Counts(Movable):
    """What the calls of one case share with the test: how many entered, how
    many finished, and the gate gated calls wait at."""

    var entered: AtomicI64
    var finished: AtomicI64
    var gate: AtomicI32  # 1 once the test lets gated calls finish

    def __init__(out self):
        self.entered = AtomicI64(Int64(0))
        self.finished = AtomicI64(Int64(0))
        self.gate = AtomicI32(Int32(0))


def _await_entered(counts: ArcPointer[_Counts], entered: Int64, what: String) raises:
    """Yields until `entered` calls have entered; raises naming `what` after
    `_SPIN_LIMIT` yields."""
    for _ in range(_SPIN_LIMIT):
        if counts[].entered.load() >= entered:
            return
        _yield()
    raise Error("hang guard: " + what)


struct _Put(StoreCall):
    """Counts itself in, waits at the gate when `gated`, raises when `fail`
    is set, else writes `key` and reads back how many keys the store holds."""

    var counts: ArcPointer[_Counts]
    var key: String
    var gated: Bool
    var fail: Bool
    var held: Int

    def __init__(
        out self,
        counts: ArcPointer[_Counts],
        key: String,
        gated: Bool = False,
        fail: Bool = False,
    ):
        self.counts = counts
        self.key = key
        self.gated = gated
        self.fail = fail
        self.held = -1

    def call[S: Store](mut self, store: S) raises:
        _ = self.counts[].entered.fetch_add(Int64(1))
        if self.gated:
            var spins = 0
            while self.counts[].gate.load() == 0:
                spins += 1
                if spins >= _SPIN_LIMIT:
                    raise Error("hang guard: the gate never opened")
                _yield()
        if self.fail:
            raise Error("disk gone")
        if not store.txn(Txn().put(self.key, "v", Cond.any())).is_ok():
            raise Error("the put of " + self.key + " was refused")
        self.held = len(store.scan_prefix("k/"))
        _ = self.counts[].finished.fetch_add(Int64(1))


def _fake() -> Fake:
    return Fake.with_flaw(ManualClock(), Flaw.NONE)


def test_a_store_call_waits_for_a_free_session_and_the_lane_does_not_grow() raises:
    """Two sessions, five calls: while two gated calls hold both sessions,
    the other three wait in the queue, exactly two calls have entered, and
    the lane has two threads. Once the gate opens all five run, against the
    one store the lane was given (the last to finish reads all five keys),
    and the lane still has two threads."""
    var counts = ArcPointer(_Counts())
    var lane = StoreLane[Fake, _Put](_fake(), sessions=2, waiting=8)
    assert_equal(lane.sessions(), 2)
    var waits = Slab[StoreWait[Fake, _Put]]()
    for i in range(5):
        waits.append(lane.submit(_Put(counts, "k/" + String(i), gated=True)))
    _await_entered(counts, Int64(2), "two calls to hold the two sessions")
    assert_equal(counts[].entered.load(), Int64(2))
    assert_equal(counts[].finished.load(), Int64(0))
    assert_equal(lane.sessions(), 2)
    var waiting = 0
    for i in range(5):
        if not waits[i].answered():
            waiting += 1
    assert_equal(waiting, 5)
    counts[].gate.store(Int32(1))
    var most = 0
    for i in range(5):
        var done = waits[i].wait()
        assert_equal(done.key, "k/" + String(i))
        if done.held > most:
            most = done.held
    assert_equal(counts[].entered.load(), Int64(5))
    assert_equal(counts[].finished.load(), Int64(5))
    assert_equal(most, 5)
    assert_equal(lane.sessions(), 2)


def test_a_lane_over_a_shared_store_writes_to_the_store_its_other_holders_read() raises:
    """A lane made over a store another holder keeps: a call's write through
    the lane is what the other holder reads, and a key the holder wrote is
    what the call counts (both go to the one store, not a copy of it)."""
    var counts = ArcPointer(_Counts())
    var shared = ArcPointer[Fake](_fake())
    if not shared[].txn(Txn().put("k/held", "v", Cond.any())).is_ok():
        raise Error("the holder's put was refused")
    var lane = StoreLane[Fake, _Put](shared=shared, sessions=1, waiting=2)
    var wait = lane.submit(_Put(counts, "k/lane"))
    var done = wait.wait()
    assert_equal(done.held, 2)
    assert_equal(len(shared[].scan_prefix("k/")), 2)
    assert_equal(lane.sessions(), 1)


def test_the_default_session_count_is_the_stores_eight() raises:
    """`DEFAULT_SESSIONS` is the Rust store's 8 sessions, and a lane made
    with it has 8 threads, one per session."""
    assert_equal(DEFAULT_SESSIONS, 8)
    var lane = StoreLane[Fake, _Put](_fake(), sessions=DEFAULT_SESSIONS, waiting=256)
    assert_equal(lane.sessions(), 8)


def test_a_call_that_raises_hands_its_error_back_and_its_session_serves_the_next() raises:
    """One session: a call that raises answers its caller with the error,
    naming the lane; the session stays, and the next call runs on it."""
    var counts = ArcPointer(_Counts())
    var lane = StoreLane[Fake, _Put](_fake(), sessions=1, waiting=4)
    var failing = lane.submit(_Put(counts, "k/0", fail=True))
    var text = String()
    try:
        _ = failing.wait()
    except e:
        text = String(e)
    assert_equal(text, "FixedLane js-store: disk gone")
    assert_true(failing.answered())
    assert_equal(lane.sessions(), 1)
    var next = lane.submit(_Put(counts, "k/1"))
    var done = next.wait()
    assert_equal(done.held, 1)
    assert_equal(lane.sessions(), 1)


def test_a_call_past_the_waiting_bound_is_refused_and_adds_no_session() raises:
    """One session and room for one waiting call, which the queue rounds up
    to its least, 2: with a call holding the session and two waiting, a
    fourth is refused by name, and the lane keeps its one session. The three
    it took all run once the gate opens, in the order they were made."""
    var counts = ArcPointer(_Counts())
    var lane = StoreLane[Fake, _Put](_fake(), sessions=1, waiting=1)
    var holding = lane.submit(_Put(counts, "k/0", gated=True))
    _await_entered(counts, Int64(1), "the first call to hold the session")
    var queued = lane.submit(_Put(counts, "k/1", gated=True))
    var last = lane.submit(_Put(counts, "k/2", gated=True))
    var text = String()
    try:
        _ = lane.submit(_Put(counts, "k/3"))
    except e:
        text = String(e)
    assert_equal(
        text,
        "js-store: the 2 places of the lane's queue each hold a call that waits for one of the store's 1 sessions",
    )
    assert_equal(lane.sessions(), 1)
    counts[].gate.store(Int32(1))
    assert_equal(holding.wait().held, 1)
    assert_equal(queued.wait().held, 2)
    assert_equal(last.wait().held, 3)
    assert_equal(counts[].entered.load(), Int64(3))
    assert_equal(lane.sessions(), 1)


def test_a_lane_of_fewer_than_one_session_or_waiting_call_is_refused() raises:
    """A session count of 0, or no room for a waiting call, is refused by
    name, and no lane starts."""
    var sessions = String()
    try:
        _ = StoreLane[Fake, _Put](_fake(), sessions=0, waiting=8)
    except e:
        sessions = String(e)
    assert_equal(sessions, "js-store: the store's session count must be at least 1, got 0")
    var waiting = String()
    try:
        _ = StoreLane[Fake, _Put](_fake(), sessions=2, waiting=0)
    except e:
        waiting = String(e)
    assert_equal(waiting, "js-store: the calls that may wait for a session must be at least 1, got 0")
    assert_false(sessions == waiting)


def main() raises:
    test_a_store_call_waits_for_a_free_session_and_the_lane_does_not_grow()
    test_a_lane_over_a_shared_store_writes_to_the_store_its_other_holders_read()
    test_the_default_session_count_is_the_stores_eight()
    test_a_call_that_raises_hands_its_error_back_and_its_session_serves_the_next()
    test_a_call_past_the_waiting_bound_is_refused_and_adds_no_session()
    test_a_lane_of_fewer_than_one_session_or_waiting_call_is_refused()
    print("test_store_lane: PASS")
