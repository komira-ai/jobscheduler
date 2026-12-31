# =============================================================================
# test_sim_ad_distrusted_hosts.mojo: sim ad, distrusted hosts. A fallback host
# (no usable measurement) and a host whose measured covered CPU exceeds the
# predicted sum of its covered leases (`M > P_c`) look fuller than a trusted host
# with the same leases, so best fit alone would pack them hardest. Key 3 puts
# them last.
#
# The port of crates/js-sched/tests/sim_ad_distrusted_hosts.rs: the tests
# a_fallback_host_loses_to_a_fresh_host_of_equal_predicted_load,
# a_host_measured_above_its_predictions_loses_to_one_at_or_below and
# between_trusted_hosts_the_fuller_still_takes_the_lease. Logical time only; no
# assertion reads a clock.
#
# Differences from the Rust tests: the rigs are `js_sched.testing_load` and
# `js_sched.testing_score_pool`; the two orders of the host names of a test are
# a loop over 0 and 1; the readings of `measure` are given as parallel lists of
# names and busy millicores.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.scheduler.view import load_counters, load_view
from js_sched.testing_load import GIB, Rig, w, warm
from js_sched.testing_score_pool import hold, host, place
from js_types.sched import LeaseId

# The lease on both hosts: four of 4 cores and 8 GiB, so 16 cores and 32 GiB
# predicted.
comptime HELD: Int = 4
comptime WORKING_SET: UInt64 = 32 * GIB


def _pair(first: String, second: String) raises -> Rig:
    """Two hosts named `first` and `second`, each holding the same four leases.
    They show the score's key 3, which reads how full a host looks, and keep the
    floor `f` of 750 they were written for: at 1000 a trusted host measured below
    its predictions is charged those predictions, as a fallback host is, and no
    host looks fuller than the other for being unmeasured."""
    var config = LoadConfig()
    config.cpu_floor_permille = 750
    var r = Rig(config)
    r.up(first, host(352))
    r.up(second, host(352))
    var others = List[String]()
    others.append(second)
    hold(r, first, others, HELD, warm(4_000, 8 * GIB))
    var others2 = List[String]()
    others2.append(first)
    hold(r, second, others2, HELD, warm(4_000, 8 * GIB))
    return r^


def _measure(mut r: Rig, names: List[String], busy: List[UInt64]):
    """Two windows of readings: `busy[i]` millicores over the covered leases of
    `names[i]`."""
    var held = List[List[LeaseId]]()
    for n in names:
        held.append(r.held(n))
    for _ in range(2):
        for i in range(len(names)):
            r.window(names[i], busy[i], WORKING_SET, held[i])


def _name(first_is_a: Bool, second: Bool) -> String:
    if first_is_a != second:
        return String("A")
    return String("B")


def test_a_fallback_host_loses_to_a_fresh_host_of_equal_predicted_load() raises:
    # Key 3, fallback. `fallback` has no reading and is charged its full 16
    # cores; `fresh` has a measurement of 14 cores and is charged that. The
    # predicted load is the same, the fallback host looks fuller, and best fit
    # alone would take it. The lease goes to the fresh host, whichever host is
    # named first.
    for round in range(2):
        var fallback = _name(round == 0, False)
        var fresh = _name(round == 0, True)
        var r = _pair(fallback, fresh)
        var names = List[String]()
        names.append(fresh)
        var busy = List[UInt64]()
        busy.append(14_000)
        _measure(r, names, busy)
        var f = load_view(r.s, w(fallback)).value().copy()
        var g = load_view(r.s, w(fresh)).value().copy()
        assert_true(f.fallback and not g.fallback)
        assert_equal(f.predicted_cpu_millis, g.predicted_cpu_millis)
        assert_equal(f.predicted_memory_bytes, g.predicted_memory_bytes)
        assert_true(
            f.left_cpu_millis > g.left_cpu_millis,
            "the fallback host looks fuller: "
            + String(f.left_cpu_millis)
            + " against "
            + String(g.left_cpu_millis),
        )
        assert_equal(place(r, warm(4_000, 8 * GIB)), fresh)
        assert_equal(load_counters(r.s).chose_distrusted, UInt64(0))


def test_a_host_measured_above_its_predictions_loses_to_one_at_or_below() raises:
    # Key 3, `M > P_c`. Two fresh hosts with 16 cores predicted each. On `above`
    # the measured covered CPU is 18 cores, above the predicted sum; on the other
    # it is 16 (equal is not above) or 14 (below). `above` is charged the more and
    # fits better, and the lease goes to the other host.
    for round in range(2):
        var above = _name(round == 0, False)
        var other = _name(round == 0, True)
        for pass_ in range(2):
            var measured = UInt64(16_000) if pass_ == 0 else UInt64(14_000)
            var r = _pair(above, other)
            var names = List[String]()
            names.append(above)
            names.append(other)
            var busy = List[UInt64]()
            busy.append(18_000)
            busy.append(measured)
            _measure(r, names, busy)
            var x = load_view(r.s, w(above)).value().copy()
            var y = load_view(r.s, w(other)).value().copy()
            assert_false(x.fallback)
            assert_false(y.fallback)
            assert_equal(x.predicted_cpu_millis, y.predicted_cpu_millis)
            assert_true(x.measured_cpu_millis.value() > 16_000)
            assert_true(y.measured_cpu_millis.value() <= 16_000)
            assert_true(
                x.left_cpu_millis > y.left_cpu_millis,
                "the measured-above host looks fuller",
            )
            assert_equal(
                place(r, warm(4_000, 8 * GIB)),
                other,
                "other measured " + String(measured),
            )


def test_between_trusted_hosts_the_fuller_still_takes_the_lease() raises:
    # The premise of the two tests above: with both hosts trusted the fuller one
    # takes the lease, so it is key 3 and not the measurement that moves the
    # lease. Measured 16 and 14 cores: the host at 16 takes it.
    for round in range(2):
        var full = _name(round == 0, False)
        var light = _name(round == 0, True)
        var r = _pair(full, light)
        var names = List[String]()
        names.append(full)
        names.append(light)
        var busy = List[UInt64]()
        busy.append(16_000)
        busy.append(14_000)
        _measure(r, names, busy)
        assert_equal(place(r, warm(4_000, 8 * GIB)), full)


def main() raises:
    test_a_fallback_host_loses_to_a_fresh_host_of_equal_predicted_load()
    test_a_host_measured_above_its_predictions_loses_to_one_at_or_below()
    test_between_trusted_hosts_the_fuller_still_takes_the_lease()
    print("test_sim_ad_distrusted_hosts: PASS")
