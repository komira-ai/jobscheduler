# =============================================================================
# test_refusal_reasons.mojo: why a host refused a request: the kind of the
# predicate that refused and the figures it compared, per host, through
# `take_refusals`, and the counts by kind in `LoadCounters`.
#
# The port of crates/js-sched/tests/refusal_reasons.rs: the tests
# a_host_refused_for_cpu_slack_reports_the_cpu_figures,
# a_measured_host_refused_for_cpu_reports_the_measurement,
# a_host_refused_by_predicted_memory_reports_the_memory_figures,
# a_host_refused_by_the_flat_guard_reports_booked_memory,
# a_host_refused_by_the_cold_cap_reports_the_cap,
# each_refusing_host_is_reported_with_its_own_reason,
# taking_the_refusals_empties_the_buffer,
# the_buffer_is_bounded_and_counts_what_it_drops,
# a_new_scheduler_has_no_refusals and each_kind_has_its_name.
#
# Differences from the Rust tests: the rig is `js_sched.testing_load`; the
# scheduler's methods are free functions of `js_sched.scheduler.*`; the names of
# the hosts of the bounded-buffer test are `h` and four digits, written by hand.
#
# Catches: a refusal that names the wrong kind or the wrong figures (charged, new,
# limit, measurement), a counter by kind that counts another kind, a refusal kept
# for one host only, a buffer that is not emptied by a take, one that grows past
# `MAX_KEPT_REFUSALS` or does not count what it drops, a kind spelled differently
# from the name logs and metrics use.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.input import Event
from js_sched.refusal import (
    HostRefusal,
    MAX_KEPT_REFUSALS,
    Refusal,
    RefusalKind,
    Refusals,
)
from js_sched.scheduler.core import Scheduler
from js_sched.scheduler.view import load_counters, take_refusals
from js_sched.testing_load import GIB, Rig, cold, leases, w, warm
from js_types.sched import Resources


def _node() -> Resources:
    """An 8-core worker with 32 GiB."""
    return Resources.new(8_000, 32 * GIB)


def _wide() -> Resources:
    """A host with cores to spare and 32 GiB."""
    return Resources.new(100_000, 32 * GIB)


def _only(refusals: Refusals) raises -> HostRefusal:
    assert_equal(refusals.dropped, UInt64(0))
    assert_equal(len(refusals.kept), 1)
    return refusals.kept[0].copy()


def _refusal(kind: RefusalKind, counted: UInt64, new: UInt64, limit: UInt64) -> Refusal:
    return Refusal.of(kind, counted, new, limit)


def test_a_host_refused_for_cpu_slack_reports_the_cpu_figures() raises:
    var r = Rig.on()
    r.up("a", _node())
    for _ in range(4):
        _ = r.action(2_000, GIB, Optional(warm(2_000, 0)))
    assert_equal(len(r.tick()), 4)
    assert_true(take_refusals(r.s) == Refusals(), "nothing refused yet")
    _ = r.action(2_000, GIB, Optional(warm(2_000, 0)))
    assert_equal(len(r.tick()), 0)
    var refused = _only(take_refusals(r.s))
    assert_true(refused.worker == w("a"))
    assert_true(refused.refusal == _refusal(RefusalKind.Cpu, 8_000, 2_000, 8_800))
    var c = load_counters(r.s)
    assert_equal(c.refused_cpu, UInt64(1))
    assert_equal(c.blocked, UInt64(1))
    assert_equal(c.refused_predicted_memory + c.refused_booked_memory + c.refused_cold_cap, UInt64(0))


def test_a_measured_host_refused_for_cpu_reports_the_measurement() raises:
    var r = Rig.on()
    r.up("a", _node())
    for _ in range(8):
        _ = r.action(1_000, GIB, Optional(warm(500, 0)))
    var held = leases(r.tick())
    assert_equal(len(held), 8)
    r.window("a", 0, 0, held)
    r.window("a", 9_000, 0, held)
    _ = r.action(1_000, GIB, Optional(warm(1_000, 0)))
    assert_equal(len(r.tick()), 0)
    var want = _refusal(RefusalKind.Cpu, 9_000, 1_000, 8_800).measured(Optional[UInt64](UInt64(9_000)))
    assert_true(_only(take_refusals(r.s)).refusal == want)


def test_a_host_refused_by_predicted_memory_reports_the_memory_figures() raises:
    var r = Rig.on()
    r.up("a", _wide())
    for _ in range(9):
        _ = r.action(250, 8 * GIB, Optional(warm(250, 4 * GIB)))
    assert_equal(len(r.tick()), 8)
    var refused = _only(take_refusals(r.s))
    assert_true(refused.worker == w("a"))
    assert_true(refused.refusal == _refusal(RefusalKind.PredictedMemory, 32 * GIB, 4 * GIB, 32 * GIB))
    var c = load_counters(r.s)
    assert_equal(c.refused_predicted_memory, UInt64(1))
    assert_equal(c.refused_cpu, UInt64(0))


def test_a_host_refused_by_the_flat_guard_reports_booked_memory() raises:
    var config = LoadConfig()
    config.s_mem_permille = 500
    var r = Rig(config)
    r.up("a", Resources.new(100_000, 32 * GIB))
    _ = r.action(1_000, 8 * GIB, Optional(warm(1_000, 20 * GIB)))
    assert_equal(len(r.tick()), 1)
    _ = r.action(1_000, 8 * GIB, Optional(warm(1_000, 16 * GIB)))
    assert_equal(len(r.tick()), 0)
    assert_true(
        _only(take_refusals(r.s)).refusal == _refusal(RefusalKind.BookedMemory, 20 * GIB, 16 * GIB, 32 * GIB)
    )
    var c = load_counters(r.s)
    assert_equal(c.refused_booked_memory, UInt64(1))
    assert_equal(c.refused_predicted_memory, UInt64(0))


def test_a_host_refused_by_the_cold_cap_reports_the_cap() raises:
    var r = Rig.on()
    r.up("a", _node())
    for _ in range(2):
        _ = r.action(500, GIB, Optional(cold(500, GIB)))
    assert_equal(len(r.tick()), 1)
    assert_true(_only(take_refusals(r.s)).refusal == _refusal(RefusalKind.ColdCap, 1, 1, 1))
    var c = load_counters(r.s)
    assert_equal(c.refused_cold_cap, UInt64(1))
    assert_equal(c.cold_deferred, UInt64(1))
    assert_equal(c.blocked, UInt64(1))


def test_each_refusing_host_is_reported_with_its_own_reason() raises:
    var r = Rig.on()
    r.up("cpu", _node())
    r.up("mem", _wide())
    _ = r.feed(Event.Cordon(w("mem")))
    for _ in range(4):
        _ = r.action(2_000, GIB, Optional(warm(2_000, 0)))
    assert_equal(len(r.tick()), 4)
    _ = r.feed(Event.Uncordon(w("mem")))
    _ = r.feed(Event.Cordon(w("cpu")))
    for _ in range(8):
        _ = r.action(250, GIB, Optional(warm(250, 4 * GIB)))
    assert_equal(len(r.tick()), 8)
    _ = r.feed(Event.Uncordon(w("cpu")))
    _ = take_refusals(r.s)
    _ = r.action(2_000, GIB, Optional(warm(2_000, 4 * GIB)))
    assert_equal(len(r.tick()), 0)
    var kept = take_refusals(r.s).kept.copy()
    assert_equal(len(kept), 2)
    assert_equal(kept[0].worker.as_str(), String("cpu"))
    assert_true(kept[0].refusal.kind == RefusalKind.Cpu)
    assert_equal(kept[1].worker.as_str(), String("mem"))
    assert_true(kept[1].refusal.kind == RefusalKind.PredictedMemory)


def test_taking_the_refusals_empties_the_buffer() raises:
    var r = Rig.on()
    r.up("a", _wide())
    for _ in range(9):
        _ = r.action(250, 8 * GIB, Optional(warm(250, 4 * GIB)))
    _ = r.tick()
    assert_equal(len(take_refusals(r.s).kept), 1)
    assert_true(take_refusals(r.s) == Refusals())


def _host_name(n: Int) -> String:
    """`h` and `n` in four digits."""
    var digits = String(n)
    while digits.byte_length() < 4:
        var joined = "0" + digits
        digits = joined^
    return "h" + digits


def test_the_buffer_is_bounded_and_counts_what_it_drops() raises:
    var r = Rig.on()
    var hosts = MAX_KEPT_REFUSALS + 50
    for n in range(hosts):
        r.up(_host_name(n), Resources.new(100_000, 4 * GIB))
    for _ in range(hosts):
        _ = r.action(1, GIB, Optional(warm(1, 4 * GIB)))
    var placed = 0
    while placed < hosts:
        var round = len(r.tick())
        assert_true(round > 0, "a round places some")
        placed += round
    _ = take_refusals(r.s)
    var before = load_counters(r.s).refused_predicted_memory
    _ = r.action(1, GIB, Optional(warm(1, 4 * GIB)))
    assert_equal(len(r.tick()), 0)
    var refusals = take_refusals(r.s)
    assert_equal(len(refusals.kept), MAX_KEPT_REFUSALS)
    assert_equal(refusals.dropped, UInt64(50))
    assert_equal(load_counters(r.s).refused_predicted_memory - before, UInt64(hosts))


def test_a_new_scheduler_has_no_refusals() raises:
    var s = Scheduler(1)
    assert_true(take_refusals(s) == Refusals())


def test_each_kind_has_its_name() raises:
    var want: List[String] = [
        "cpu",
        "predicted-memory",
        "booked-memory",
        "cold-cap",
        "cpu-curve",
        "booked-open-files",
        "memory-curve",
    ]
    var kinds = RefusalKind.all()
    assert_equal(len(kinds), len(want))
    for i in range(len(want)):
        assert_equal(String(kinds[i].as_str()), want[i])


def main() raises:
    test_a_host_refused_for_cpu_slack_reports_the_cpu_figures()
    test_a_measured_host_refused_for_cpu_reports_the_measurement()
    test_a_host_refused_by_predicted_memory_reports_the_memory_figures()
    test_a_host_refused_by_the_flat_guard_reports_booked_memory()
    test_a_host_refused_by_the_cold_cap_reports_the_cap()
    test_each_refusing_host_is_reported_with_its_own_reason()
    test_taking_the_refusals_empties_the_buffer()
    test_the_buffer_is_bounded_and_counts_what_it_drops()
    test_a_new_scheduler_has_no_refusals()
    test_each_kind_has_its_name()
    print("test_refusal_reasons: PASS")
