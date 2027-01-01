# =============================================================================
# test_place.mojo: the registry's calls into the placer while a pass holds the engine: each returns without waiting for the engine, and the engine is told of it, in order, when it is next taken.
#
# Covers js_placer/placer.mojo; the port of crates/js-sched-placer/src/place_tests.rs.
#
# Differences from Rust:
#
#   - A test holds the engine as a pass does, with a guard of `placer.engine()`,
#     and makes the registry's calls on the same thread: a call that waited for
#     the engine would never return. The guard is let go with `release` (Mojo
#     drops a value after its last use, so the point is written out).
#   - `a_call_after_a_pass_panicked_tells_the_engine_at_once`: Mojo has no panic to
#     catch and a spin lock has no poisoning. The test raises an error through a
#     function that holds the guard and catches it; the behaviour it protects is
#     the same, that a lock a failed pass held does not stop the calls after it,
#     which are told at once and kept for no one.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_placer.placer import SchedPlacer, default_placer
from js_placer.testing import host
from js_types import Resources, Shape, TextMap
from js_types.sched.usage import NodeLoad


def _shape() raises -> Shape:
    """A shape of 8 cores and 16 GiB, with an `arch`, which the scheduler needs."""
    var caps = TextMap()
    _ = caps.insert("arch", "x86_64")
    return Shape.new(Resources.new(8000, UInt64(16) << 30, 0, Optional[String]()), caps^)


def _reading(seq: UInt64) -> NodeLoad:
    """A load reading of a host, the `seq`-th of its agent."""
    var load = NodeLoad.default()
    load.seq = seq
    load.mono_usec = seq * 5_000_000
    load.cpu_usage_usec = seq * 2_500_000
    load.memory_working_set_bytes = UInt64(1) << 30
    return load^


def _placer_with_host() raises -> SchedPlacer[ManualClock]:
    """A placer that knows `h1`, told while its engine was free."""
    var placer = default_placer()
    placer.host_up(host("h1"), _shape())
    return placer^


# Behaviour: a heartbeat the registry tells while a pass holds the engine returns, and
# reaches the engine once the pass lets go: the engine then charges the host exactly as a
# placer told the same beat while its engine was free. A load reading that gives nothing up
# is counted as no change either way. Catches a heartbeat that waits for the pass, which holds
# the registry's lock, and with it every read call and heartbeat of the server, for as long as
# the pass decides; and a kept beat that is lost.
def test_a_heartbeat_told_while_a_pass_holds_the_engine_returns_and_reaches_it_after() raises:
    var held = _placer_with_host()
    var free = _placer_with_host()
    var before = held.engine_changes()
    var pass_ = held.engine()
    held.heard(host("h1"), Optional[NodeLoad](_reading(1)))
    pass_.release()
    free.heard(host("h1"), Optional[NodeLoad](_reading(1)))
    var charged = held.load_of("h1")
    assert_true(Bool(charged))
    assert_true(charged.value() == free.load_of("h1").value())
    assert_equal(held.engine_changes(), before, "a reading alone")
    assert_equal(free.engine_changes(), before, "a reading alone")


# Behaviour: the calls kept while a pass holds the engine reach it in the order the
# registry made them: a hello then a loss leave the engine without the host, and a hello
# after that brings it back. Catches kept calls told out of order, or only the last of
# them.
def test_calls_kept_while_a_pass_holds_the_engine_reach_it_in_their_order() raises:
    var placer = default_placer()
    var pass_ = placer.engine()
    placer.host_up(host("h1"), _shape())
    placer.host_gone(host("h1"))
    pass_.release()
    assert_equal(placer.hosts_kept(), 0)
    var again = placer.engine()
    placer.host_up(host("h1"), _shape())
    again.release()
    assert_equal(placer.hosts_kept(), 1)


# Behaviour: the edge of what the placer holds: while a pass holds the engine it answers that it
# holds work on every host, known or not, so the registry keeps a silent host it cannot ask
# about; once the engine is free it answers from the engine again (no work on either).
# Catches a placer that waits for the pass to answer, and one that answers "holds nothing"
# unasked, which would let the registry forget a host that has a job's allocation.
def test_while_a_pass_holds_the_engine_the_placer_holds_work_on_every_host() raises:
    var placer = _placer_with_host()
    var pass_ = placer.engine()
    assert_true(placer.holds_work_on(host("h1")))
    assert_true(placer.holds_work_on(host("unknown")))
    pass_.release()
    assert_false(placer.holds_work_on(host("h1")))
    assert_false(placer.holds_work_on(host("unknown")))


# Behaviour: how the calls kept while a pass holds the engine count: each is counted when the
# engine is next taken and told of it, by what it changes. A beat with nothing new, told to a
# free engine or kept, changes nothing a pass reads and is not counted; a hello kept while the
# engine is held is not counted while it waits, and is counted once the engine is taken again.
# Catches a beat with nothing new counted (a pass after every heartbeat that found the engine
# held), and a kept call that changes the engine left uncounted (a pass skipped for a host it
# has not seen).
def test_a_kept_call_counts_when_it_is_told_by_what_it_changes() raises:
    var placer = _placer_with_host()
    var before = placer.engine_changes()
    placer.heard(host("h1"), Optional[NodeLoad]())
    assert_equal(placer.engine_changes(), before, "told to a free engine")
    var pass_ = placer.engine()
    placer.heard(host("h1"), Optional[NodeLoad]())
    pass_.release()
    var taker = placer.engine()
    taker.release()
    assert_equal(placer.engine_changes(), before, "kept, then told")
    var second = placer.engine()
    placer.host_up(host("h2"), _shape())
    assert_equal(placer.engine_changes(), before, "kept, not yet told")
    second.release()
    var third = placer.engine()
    third.release()
    assert_equal(placer.engine_changes(), before + 1, "told when the engine was taken")
    assert_equal(placer.hosts_kept(), 2)


def _failing_pass(placer: SchedPlacer[ManualClock], fail: Bool) raises:
    """A pass that takes the engine and, when `fail`, raises an error while it holds it."""
    var pass_ = placer.engine()
    if fail:
        raise Error("a pass that fails while it holds the engine")
    pass_.release()


# Behaviour: a call finds an engine whose lock a failing pass held free, as the engine's other
# takers do: the heartbeat is told at once and the host keeps its worker. Catches a placer that
# keeps every call after a failed pass, so the engine never hears again.
def test_a_call_after_a_pass_panicked_tells_the_engine_at_once() raises:
    var placer = _placer_with_host()
    var ended = False
    try:
        _failing_pass(placer, True)
    except:
        ended = True
    assert_true(ended)
    placer.heard(host("h1"), Optional[NodeLoad](_reading(1)))
    assert_equal(len(placer.cell[].told), 0)
    assert_true(Bool(placer.load_of("h1")))


def main() raises:
    test_a_heartbeat_told_while_a_pass_holds_the_engine_returns_and_reaches_it_after()
    test_calls_kept_while_a_pass_holds_the_engine_reach_it_in_their_order()
    test_while_a_pass_holds_the_engine_the_placer_holds_work_on_every_host()
    test_a_kept_call_counts_when_it_is_told_by_what_it_changes()
    test_a_call_after_a_pass_panicked_tells_the_engine_at_once()
    print("test_place: PASS")
