# Ported from crates/js-sched-placer/src/telemetry_tests.rs
#
# The reading of the engine and of the placer: an_engine_with_no_host_reads_as_nothing,
# a_host_up_with_readings_shows_its_capacity_and_its_load_and_a_host_with_no_worker_is_absent
# and the_placer_gives_the_telemetry_of_its_engine.
#
# Differences from Rust:
#
#   - `Telemetry` is compared field by field (it has no `__eq__`): the counters,
#     the fit and the checks by value, the hosts by their keys and figures.
#   - `engine.host_up`, `heard`, `telemetry` and `load_of` are the free functions
#     of engine_hosts.mojo; `engine.sched().capacity` and `load_counters` are
#     those of js_sched.scheduler.view.
#   - `SchedPlacer.default()` is `default_placer()`; `placer.engine().telemetry()`
#     takes the guard first.

from std.testing import assert_equal, assert_false, assert_true

from js_placer.engine import Engine, Settings
from js_placer.engine_hosts import heard, host_up, load_of, telemetry
from js_placer.placer import default_placer
from js_placer.telemetry import CurveChecks, RatioHistogram, RunFit, fit_bounds_permille
from js_placer.testing import at, host
from js_sched.scheduler.view import capacity, load_counters
from js_sched import LoadCounters
from js_types import HostId, Resources, Shape, TextMap
from js_types.sched import WorkerId
from js_types.sched.usage import NodeLoad


def _shape(arch: Bool) raises -> Shape:
    """A shape of 8 cores and 16 GiB, with an `arch` when `arch` says so (without
    one it has no scheduler form, and its host is no worker)."""
    var caps = TextMap()
    if arch:
        _ = caps.insert("arch", "x86_64")
    return Shape.new(Resources.new(8000, UInt64(16) << 30, 0, Optional[String]()), caps^)


def _reading(seq: UInt64) -> NodeLoad:
    """A load reading of a host, the `seq`-th of its agent, of a host that used 500
    millicores."""
    var load = NodeLoad.default()
    load.seq = seq
    load.mono_usec = seq * 5_000_000
    load.cpu_usage_usec = seq * 2_500_000
    load.memory_working_set_bytes = UInt64(1) << 30
    return load^



# Behaviour: an observation exactly at a bound is in that bound's bucket, one thousandth above
# it in the next, 0 in the first and one above the last bound in the last bucket (the one
# past the nine bounds); each is counted once, and the sum is the sum of the observations.
# Catches a bound that is exclusive, and a value placed a bucket off.
def test_an_observation_is_in_the_bucket_of_the_first_bound_it_does_not_pass() raises:
    var bounds = fit_bounds_permille()
    for index in range(len(bounds)):
        var bound = bounds[index]
        var exact = RatioHistogram()
        exact.observe(bound)
        assert_equal(exact.counts[index], UInt64(1), "at " + String(bound))
        assert_equal(exact.count(), UInt64(1), "at " + String(bound))
        var above = RatioHistogram()
        above.observe(bound + 1)
        assert_equal(above.counts[index + 1], UInt64(1), "above " + String(bound))
        assert_equal(above.count(), UInt64(1), "above " + String(bound))
    var ratios = RatioHistogram()
    ratios.observe(0)
    ratios.observe(5000)
    ratios.observe(5001)
    var expected = List[UInt64]()
    for value in [1, 0, 0, 0, 0, 0, 0, 0, 1, 1]:
        expected.append(UInt64(value))
    assert_true(ratios.counts == expected)
    assert_equal(ratios.count(), UInt64(3))
    assert_equal(ratios.sum_permille, UInt64(10_001))


# Behaviour: the sum stops at `u64::MAX` and the count goes on. Catches a sum that wraps to a
# small one.
def test_the_sum_of_a_histogram_stops_at_the_largest_number() raises:
    var ratios = RatioHistogram()
    ratios.observe(UInt64.MAX)
    ratios.observe(7)
    assert_equal(ratios.sum_permille, UInt64.MAX)
    assert_equal(ratios.counts[9], UInt64(1))
    assert_equal(ratios.count(), UInt64(2))


# Behaviour: an engine over no host reads as the telemetry of nothing: no counter, no host, no
# fit, no check. Catches a telemetry that starts with figures.
def test_an_engine_with_no_host_reads_as_nothing() raises:
    var engine = Engine.build(Settings(), at(0))
    var read = telemetry(engine)
    assert_equal(len(read.hosts), 0)
    assert_false(Bool(read.profiles))
    assert_true(read.counters == LoadCounters())
    assert_true(read.fit == RunFit())
    assert_true(read.checks == CurveChecks())


# Behaviour: a host that said hello and gave two readings shows the CPU and the bookable
# memory the scheduler holds for it and the load view it charges it by, and the counters are
# the scheduler's, with the two readings accepted; a host whose shape has no scheduler form
# is no worker and is absent. Catches a capacity read in another unit, a view of another
# host, and a host with no worker listed.
def test_a_host_up_with_readings_shows_its_capacity_and_its_load_and_a_host_with_no_worker_is_absent() raises:
    var engine = Engine.build(Settings(), at(0))
    host_up(engine, host("a"), _shape(True), at(0))
    host_up(engine, host("b"), _shape(True), at(0))
    host_up(engine, host("none"), _shape(False), at(0))
    heard(engine, host("a"), Optional[NodeLoad](_reading(1)), at(5_000))
    heard(engine, host("a"), Optional[NodeLoad](_reading(2)), at(10_000))
    var read = telemetry(engine)
    assert_equal(len(read.hosts), 2)
    assert_true(read.hosts.key_at(0) == host("a"))
    assert_true(read.hosts.key_at(1) == host("b"))
    var held = capacity(engine.sched, WorkerId.new("a")).value().copy()
    var a = read.hosts.get(host("a")).value().copy()
    assert_equal(a.cpu_capacity_millis, UInt64(8000))
    assert_equal(a.memory_capacity_bytes, held.memory_bytes)
    assert_true(a.memory_capacity_bytes > 0)
    assert_true(a.load == load_of(engine, "a").value())
    var b = read.hosts.get(host("b")).value().copy()
    assert_true(b.load == load_of(engine, "b").value())
    assert_true(b.load != a.load)
    assert_true(read.counters == load_counters(engine.sched))
    assert_true(read.counters.readings_accepted > 0)


# Behaviour: the placer's telemetry is its engine's: a host up and a reading it was told show
# in it, with the capacity of the host's shape. Catches a placer that reads another engine or
# none.
def test_the_placer_gives_the_telemetry_of_its_engine() raises:
    var placer = default_placer()
    assert_equal(len(placer.telemetry().hosts), 0)
    placer.host_up(host("h1"), _shape(True))
    placer.heard(host("h1"), Optional[NodeLoad](_reading(1)))
    var read = placer.telemetry()
    var `guard` = placer.engine()
    var engines = telemetry(`guard`.cell[].engine)
    `guard`.release()
    assert_equal(len(read.hosts), len(engines.hosts))
    assert_true(read.counters == engines.counters)
    assert_true(read.fit == engines.fit)
    assert_true(read.checks == engines.checks)
    assert_equal(read.hosts.get(host("h1")).value().cpu_capacity_millis, engines.hosts.get(host("h1")).value().cpu_capacity_millis)
    assert_equal(read.hosts.get(host("h1")).value().memory_capacity_bytes, engines.hosts.get(host("h1")).value().memory_capacity_bytes)
    assert_true(read.hosts.get(host("h1")).value().load == engines.hosts.get(host("h1")).value().load)
    assert_equal(read.hosts.get(host("h1")).value().cpu_capacity_millis, UInt64(8000))
    assert_equal(len(read.hosts), 1)


def main() raises:
    test_an_observation_is_in_the_bucket_of_the_first_bound_it_does_not_pass()
    test_the_sum_of_a_histogram_stops_at_the_largest_number()
    test_an_engine_with_no_host_reads_as_nothing()
    test_a_host_up_with_readings_shows_its_capacity_and_its_load_and_a_host_with_no_worker_is_absent()
    test_the_placer_gives_the_telemetry_of_its_engine()
    print("test_telemetry: PASS")
