# =============================================================================
# test_sim_k_stuck_signal.mojo: sim k of the placement-by-load design: a node's
# CPU signal that cannot be believed.
#
# The plausibility check compares the CPU time the results of leases admitted and
# ended inside a span of readings report with the growth of the node's counter
# over the span, the span reaching back until those leases used 60 core-seconds,
# at most an hour; a node with no lease that reads more than half its cores for
# three windows is marked too. Over the fluid model of `js_sched.testing_world`,
# where each finished lease reports its CPU time and a node's counter can be stuck
# or count CPU no lease used. Logical ticks only; the bound is checked against the
# model's true demand.
#
# The port of crates/js-sched/tests/sim_k_stuck_signal.rs: the tests
# k_a_stuck_counter_is_flagged_within_five_windows_and_believed_again_once_it_moves,
# k_long_leases_beside_short_ones_on_a_healthy_counter_are_never_flagged,
# k_a_node_with_only_leases_longer_than_the_span_is_unchecked_and_reported,
# k_an_idle_node_reading_over_half_its_cores_for_three_windows_is_flagged and
# k_a_node_running_a_whole_machine_lease_is_not_idle.
#
# Differences from the Rust tests: a node's fields are set through its entry of
# `World.nodes`; `warm` is `js_sched.testing_load.warm` with no memory.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.admission.counters import Prediction
from js_sched.admission.state import LoadView
from js_sched.scheduler.view import load_counters, load_view
from js_sched.testing_load import GIB, w, warm
from js_sched.testing_world import Spec, W, World
from js_types.sched import LeaseKind


def _world() raises -> World:
    """A 16-core node, `a`, that has sent its first reading, in a world whose
    leases report their CPU time."""
    var world = World(LoadConfig())
    world.lease_cpu = True
    world.linux("a", 16, 64)
    world.baseline("a")
    return world^


def _view(world: World) -> LoadView:
    return load_view(world.s, w("a")).value().copy()


def _window(n: UInt64) -> UInt64:
    """The reading's tick of window `n` (from 1): the agent reads at the last
    tick of each."""
    return n * W - 1


# The cores the predicate allows on `a`, `(1 + s_cpu) C`, in millicores.
comptime LIMIT: UInt64 = 17_600


def _node_at(world: World) -> Int:
    return world.nodes.index_of("a")


def test_k_a_stuck_counter_is_flagged_within_five_windows_and_believed_again_once_it_moves() raises:
    # Sim k (stuck low). Catches: a counter stuck at 0 while leases run believed
    # (no check, or one that never counts a lease), and a node flagged for good
    # once its reader is fixed.
    #
    # Leases of 4 cores for two windows run on a node whose counter does not move.
    # The first leases are admitted with the baseline and never count (they may
    # have run before it); the next batch is admitted after the second reading
    # (tick 10), ends at tick 19, and the reading after that, the fifth window's,
    # compares 160 core-seconds with no growth: flagged there. From then the node
    # is charged its leases' predicted sum, and the true demand stays within
    # `(1 + s_cpu) C`. Before it, the fresh readings were believed. Once the
    # counter moves again, the first batch admitted after a reading of the
    # repaired counter agrees within three windows, and the node is charged by
    # measurement again.
    var world = _world()
    world.nodes.value_mut(_node_at(world)).counter_stuck = True
    _ = world.submit_many(200, Spec.flat("short", 4_000, 2 * W, warm(4_000, 0)))
    var flagged = Optional[UInt64]()
    while world.tick < 60:
        world.step()
        var tick = world.tick - 1
        var v = _view(world)
        if v.implausible_lease_cpu and not flagged:
            flagged = Optional[UInt64](tick)
        if flagged:
            assert_true(v.fallback, "charged by prediction at tick " + String(tick))
            assert_equal(
                v.left_cpu_millis,
                v.predicted_cpu_millis + v.vm_cpu_millis,
                "the predicted sum at tick " + String(tick),
            )
        elif tick >= _window(1):
            assert_false(v.fallback, "believed at tick " + String(tick))
    assert_true(Bool(flagged), "the stuck counter is flagged")
    var at = flagged.value()
    assert_true(at <= _window(5), "flagged at tick " + String(at))
    assert_true(world.peak_demand("a") <= LIMIT)
    assert_equal(load_counters(world.s).signal_implausible_lease_cpu, UInt64(1))
    assert_equal(load_counters(world.s).fallback_implausible, UInt64(1))

    world.nodes.value_mut(_node_at(world)).counter_stuck = False
    var repaired = world.tick
    var agreed = Optional[UInt64]()
    var measured_again = False
    while world.tick < repaired + 8 * W:
        world.step()
        var v = _view(world)
        if not v.implausible_lease_cpu and not agreed:
            agreed = Optional[UInt64](world.tick - 1)
        var measured = Bool(v.measured_cpu_millis) and v.measured_cpu_millis.value() > 0
        measured_again = measured_again or (Bool(agreed) and not v.fallback and measured)
    assert_true(Bool(agreed), "the repaired counter agrees")
    var agreed_at = agreed.value()
    assert_true(agreed_at <= repaired + 3 * W, "agreed at tick " + String(agreed_at))
    assert_true(measured_again, "charged by a measurement of the busy node again")
    assert_false(_view(world).fallback)
    assert_equal(load_counters(world.s).fallback_implausible, UInt64(0))
    assert_true(world.peak_demand("a") <= LIMIT)


def test_k_long_leases_beside_short_ones_on_a_healthy_counter_are_never_flagged() raises:
    # Sim k (long beside short). Catches: a lease counted in a span it was not
    # admitted in (a check that took every lease ending inside the span would land
    # a long lease's 400 core-seconds in a window whose counter grew 20, and fail
    # a healthy node). Two leases of 40 windows run beside a stream of short ones
    # on a healthy counter: the check compares (the short leases fill its spans),
    # and the node is never flagged, before or after the long leases end.
    var world = _world()
    # Past the first reading, so the long leases are admitted inside a span.
    world.run(_window(1) + 3)
    _ = world.submit_many(2, Spec.flat("long", 2_000, 40 * W, warm(2_000, 0)))
    _ = world.submit_many(100, Spec.flat("short", 2_000, 2 * W, warm(2_000, 0)))
    while world.tick < 120 * W:
        world.step()
        var v = _view(world)
        var tick = world.tick - 1
        assert_false(v.implausible_lease_cpu, "flagged at tick " + String(tick))
        assert_false(v.implausible_idle, "flagged idle at tick " + String(tick))
    assert_equal(world.stat("long").finished, UInt64(2))
    assert_equal(world.stat("short").finished, UInt64(100))
    var counters = load_counters(world.s)
    assert_true(counters.signal_checked_windows > 0, "the check never compared")
    assert_equal(counters.signal_implausible_lease_cpu, UInt64(0))


def test_k_a_node_with_only_leases_longer_than_the_span_is_unchecked_and_reported() raises:
    # Sim k (only long leases). Catches: a node whose leases all outlive the span
    # reported failed instead of unchecked, the unchecked time not reported, and a
    # span longer than an hour (these leases run 3700 ticks, admitted after the
    # first reading: a span from it that held them would be 3705 seconds long).
    # Every window is unchecked, the time is counted to the window, and the node is
    # never flagged.
    var world = _world()
    world.run(_window(1) + 3)
    _ = world.submit_many(4, Spec.flat("long", 2_000, 3_700, warm(2_000, 0)))
    while world.tick < 760 * W:
        world.step()
        var v = _view(world)
        assert_true(not v.implausible_lease_cpu and not v.implausible_idle)
    assert_equal(world.stat("long").finished, UInt64(4))
    var counters = load_counters(world.s)
    var windows = UInt64(760)
    var unchecked = windows * W * 1_000_000
    assert_equal(counters.signal_checked_windows, UInt64(0))
    assert_equal(counters.signal_unchecked_windows, windows)
    assert_equal(counters.signal_unchecked_usec, unchecked)
    assert_equal(_view(world).unchecked_usec, unchecked)


def test_k_an_idle_node_reading_over_half_its_cores_for_three_windows_is_flagged() raises:
    # Sim k (idle). Catches: an idle node whose counter reads more than half its
    # cores (a reader of the wrong group) believed, flagged before the third
    # window, flagged at exactly half, and kept flagged once an idle window reads
    # half. Its counter adds 8.2 cores a tick with no lease running: flagged at the
    # third window and charged by prediction; at 8 cores (half of 16) the next
    # window clears it.
    var world = _world()
    world.nodes.value_mut(_node_at(world)).counter_extra_millis = 8_200
    world.run(_window(2) + 1)
    assert_false(_view(world).implausible_idle, "two windows are not three")
    world.run(W)
    var v = _view(world)
    assert_true(v.implausible_idle and v.fallback)
    var counters = load_counters(world.s)
    assert_equal(counters.signal_implausible_idle, UInt64(1))
    assert_equal(counters.fallback_implausible, UInt64(1))
    world.nodes.value_mut(_node_at(world)).counter_extra_millis = 8_000
    world.run(W)
    var cleared = _view(world)
    assert_true(not cleared.implausible_idle and not cleared.fallback)


def test_k_a_node_running_a_whole_machine_lease_is_not_idle() raises:
    # Sim k (whole machine). Catches: the idle rule reading the ledger alone,
    # which charges no whole-machine lease: a node running one on all its cores
    # would read as idle and busy, and be flagged at the third window.
    var world = _world()
    var whole = Spec.flat("whole", 16_000, 8 * W, warm(16_000, 0))
    whole.kind = LeaseKind.WholeMachine
    whole.request_cpu = 16_000
    whole.limit = 64 * GIB
    whole.hint = Optional[Prediction]()
    _ = world.submit(whole)
    world.run(8 * W)
    assert_equal(world.stat("whole").started, UInt64(1))
    assert_true(world.peak_demand("a") >= 16_000)
    assert_false(_view(world).implausible_idle)
    assert_equal(load_counters(world.s).signal_implausible_idle, UInt64(0))


def main() raises:
    test_k_a_stuck_counter_is_flagged_within_five_windows_and_believed_again_once_it_moves()
    test_k_long_leases_beside_short_ones_on_a_healthy_counter_are_never_flagged()
    test_k_a_node_with_only_leases_longer_than_the_span_is_unchecked_and_reported()
    test_k_an_idle_node_reading_over_half_its_cores_for_three_windows_is_flagged()
    test_k_a_node_running_a_whole_machine_lease_is_not_idle()
    print("test_sim_k_stuck_signal: PASS")
