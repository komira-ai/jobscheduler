# =============================================================================
# test_gate.mojo: the places of the calls on the job tables
# (js_job_service.gate, js_job_service.tables).
#
# The port of the gate cases of crates/js-lease-server/src/job_api/
# blocking_tests.rs: `a_stalled_store_holds_no_more_calls_than_the_gate_has_
# places` (the places a gate has are all the calls that reach the store, and
# every other call answers `store-unavailable` or `state-write-failed` without
# reaching it), `a_call_with_no_place_free_answers_unavailable` and
# `a_waiting_call_runs_when_a_place_comes_back` (a call that finds every place
# taken waits for one, and runs as soon as one is given back). The Rust cases
# of a call dropped while it waits, and of the calls running off the runtime's
# worker, are about the runtime's pool for blocking calls, which this service
# does not have (decision D-g of step J28).
#
# Differences from the Rust tests: a call waits on the service's clock, so the
# clocks here (`_Steps`) read what the case needs at each reading (the time
# does not pass by itself), and the place a call waits for is given back by the
# clock's own reading, which is where the wait looks at the time.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from atomic_alias import AtomicI64
from clock import Clock, ManualClock
from connect import GRPC_STATUS_UNAVAILABLE

from js_job_service.gate import Gate, Place, STORE_CALLS, STORE_CALL_WAIT_NS
from js_job_service.status import CallStatus
from js_job_service.tables import duration_text
from js_job_service.testing import (
    Fixed,
    Rig,
    START_NS,
    expect,
    ops,
    submit_request,
    wire,
)
from js_proto.service import CancelJobRequest, GetJobRequest
from js_state import Fake, Flaw


struct _Cell(Movable):
    """What a stepped clock shares: its readings so far, and the place it
    gives back at one of them."""

    var reads: AtomicI64
    var held: Optional[Place]

    def __init__(out self, var held: Optional[Place]):
        self.reads = AtomicI64(Int64(0))
        self.held = held^


struct _Steps(Clock, Copyable, Movable):
    """A clock that reads 0, except that its `release_at`th reading gives back
    the place it holds, and its readings from the `jump_at`th on read 100 s.
    A 0 for either: never."""

    var _cell: ArcPointer[_Cell]
    var release_at: Int
    var jump_at: Int

    def __init__(
        out self, var held: Optional[Place], release_at: Int, jump_at: Int
    ):
        self._cell = ArcPointer[_Cell](_Cell(held^))
        self.release_at = release_at
        self.jump_at = jump_at

    def now_ns(self) -> UInt64:
        var n = Int(self._cell[].reads.fetch_add(Int64(1))) + 1
        if n == self.release_at:
            self._cell[].held = None
        if self.jump_at > 0 and n >= self.jump_at:
            return 100_000_000_000
        return 0

    def readings(self) -> Int:
        return Int(self._cell[].reads.load())


def _rig() raises -> Rig[Fake]:
    var clock = ManualClock(START_NS)
    var store = ArcPointer[Fake](Fake.with_flaw(clock.copy(), Flaw.NONE))
    return Rig[Fake](store^, clock^, Fixed(True))


def test_a_gate_gives_its_places_and_no_more() raises:
    """A gate of two places gives two and then none to a call that waits no
    time for one; the places it gave are counted until they are dropped."""
    var gate = Gate(2, 0)
    var clock = ManualClock()
    var first = gate.take(clock)
    var second = gate.take(clock)
    assert_true(Bool(first))
    assert_true(Bool(second))
    assert_equal(gate.in_use(), 2)
    assert_false(Bool(gate.take(clock)))
    assert_equal(gate.in_use(), 2)
    first.value().held()
    second.value().held()
    first = None
    assert_equal(gate.in_use(), 1)
    second.value().held()
    second = None
    assert_equal(gate.in_use(), 0)


def test_the_places_and_the_wait_are_the_defaults_of_the_service() raises:
    """The service's gate has 32 places and a wait of 10 s, as the Rust service
    has (`STORE_CALLS`, `STORE_CALL_WAIT`)."""
    var rig = _rig()
    assert_equal(STORE_CALLS, 32)
    assert_equal(STORE_CALL_WAIT_NS, UInt64(10_000_000_000))
    assert_equal(rig.service.tables.gate.size, 32)
    assert_equal(rig.service.tables.gate.wait_ns, UInt64(10_000_000_000))


def test_a_place_given_back_is_taken_again() raises:
    """A place that was dropped is free again for the next call."""
    var gate = Gate(1, 0)
    var clock = ManualClock()
    var held = gate.take(clock)
    assert_false(Bool(gate.take(clock)))
    held.value().held()
    held = None
    var again = gate.take(clock)
    assert_true(Bool(again))
    assert_equal(gate.in_use(), 1)
    again.value().held()


def test_a_wait_too_long_to_count_in_nanoseconds_has_no_limit() raises:
    """A wait that added to the clock's time would pass the largest time the
    clock can read is a wait with no limit, not a deadline already past: a call
    that finds a place free takes it."""
    var gate = Gate(1, UInt64.MAX)
    var clock = ManualClock(5)
    assert_true(Bool(gate.take(clock)))


def test_a_call_with_no_place_free_waits_for_one_and_runs_when_it_comes_back() raises:
    """A call that finds every place taken waits, and runs as soon as a place
    is given back: the clock gives the place back at the call's third reading
    (its deadline, then its first look at the wait, then the wait that follows
    a signal that did not give it a place), the call takes it, and no reading
    passes the deadline. Catches a wait that gives up before its time and a
    place given back that does not wake the call waiting for it."""
    var gate = Gate(1, 10_000_000_000)
    var held = gate.take(ManualClock())
    assert_true(Bool(held))
    # A signal left over from a place given back earlier: the wait ends on it
    # and the call looks for a place again, which is still held.
    gate._cell[].freed.notify()
    var steps = _Steps(held^, 3, 0)
    var got = gate.take(steps)
    assert_true(Bool(got))
    assert_equal(steps.readings(), 3)
    assert_equal(gate.in_use(), 1)
    got.value().held()


def test_a_call_whose_wait_is_up_gets_no_place() raises:
    """A call that finds every place taken waits until its deadline on the
    clock and then gets none: the clock reads the deadline at the third
    reading, and the call has looked for a place at each one before it."""
    var gate = Gate(1, 10_000_000_000)
    var held = gate.take(ManualClock())
    assert_true(Bool(held))
    gate._cell[].freed.notify()
    var steps = _Steps(None, 0, 3)
    assert_false(Bool(gate.take(steps)))
    assert_equal(steps.readings(), 3)
    assert_equal(gate.in_use(), 1)
    held.value().held()


def test_a_duration_is_written_as_rusts_debug_writes_it() raises:
    """The wait a failed call logs is written as Rust's `Debug` writes a
    duration: `0ns`, whole seconds, whole milliseconds, else nanoseconds."""
    assert_equal(duration_text(0), "0ns")
    assert_equal(duration_text(10_000_000_000), "10s")
    assert_equal(duration_text(250_000_000), "250ms")
    assert_equal(duration_text(1_500), "1500ns")


def test_a_call_with_no_place_free_answers_unavailable() raises:
    """With the one place taken, a read answers UNAVAILABLE `store-unavailable`
    and a write UNAVAILABLE `state-write-failed`, neither reaching the store;
    with the place back both are served. The job stays as it was."""
    var rig = _rig()
    _ = rig.service.submit_job(ops(), submit_request(wire("job-g")))
    rig.with_places(1, 0)
    var held = rig.service.tables.gate.take(ManualClock())
    assert_true(Bool(held))

    var read = Optional[CallStatus]()
    try:
        _ = rig.service.get_job(ops(), GetJobRequest(job_id="job-g"))
    except e:
        read = Optional[CallStatus](e^)
    expect(read, GRPC_STATUS_UNAVAILABLE, "store-unavailable")

    var write = Optional[CallStatus]()
    try:
        _ = rig.service.cancel_job(ops(), CancelJobRequest(job_id="job-g"))
    except e:
        write = Optional[CallStatus](e^)
    expect(write, GRPC_STATUS_UNAVAILABLE, "state-write-failed")

    held.value().held()
    held = None
    var answered = rig.service.get_job(ops(), GetJobRequest(job_id="job-g"))
    assert_equal(answered.job.value().id, "job-g")
    assert_equal(answered.job.value().state.value, 1)


def test_a_stalled_store_holds_no_more_calls_than_the_gate_has_places() raises:
    """Of ten reads against a service whose three places are all held, none
    reaches the store: each answers UNAVAILABLE `store-unavailable` at once;
    once the places are back, the reads are served. The service's log says why
    each failed."""
    var rig = _rig()
    _ = rig.service.submit_job(ops(), submit_request(wire("job-g")))
    rig.with_places(3, 0)
    var a = rig.service.tables.gate.take(ManualClock())
    var b = rig.service.tables.gate.take(ManualClock())
    var c = rig.service.tables.gate.take(ManualClock())
    assert_equal(rig.service.tables.gate.in_use(), 3)
    var unavailable = 0
    for _ in range(10):
        try:
            _ = rig.service.get_job(ops(), GetJobRequest(job_id="job-g"))
        except e:
            if e.code == GRPC_STATUS_UNAVAILABLE and e.message == "store-unavailable":
                unavailable += 1
    assert_equal(unavailable, 10)
    a.value().held()
    b.value().held()
    c.value().held()
    a = None
    b = None
    c = None
    for _ in range(3):
        _ = rig.service.get_job(ops(), GetJobRequest(job_id="job-g"))
    assert_equal(rig.service.tables.gate.in_use(), 0)


def main() raises:
    test_a_gate_gives_its_places_and_no_more()
    test_the_places_and_the_wait_are_the_defaults_of_the_service()
    test_a_place_given_back_is_taken_again()
    test_a_wait_too_long_to_count_in_nanoseconds_has_no_limit()
    test_a_call_with_no_place_free_waits_for_one_and_runs_when_it_comes_back()
    test_a_call_whose_wait_is_up_gets_no_place()
    test_a_duration_is_written_as_rusts_debug_writes_it()
    test_a_call_with_no_place_free_answers_unavailable()
    test_a_stalled_store_holds_no_more_calls_than_the_gate_has_places()
    print("test_gate: PASS")
