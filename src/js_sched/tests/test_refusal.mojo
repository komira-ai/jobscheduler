# =============================================================================
# test_refusal.mojo: why the load predicate refused a host a request, and the
# bounded buffer of those refusals.
#
# crates/js-sched/src/refusal.rs has no test of its own. These tests run every
# item of it: the name of each `RefusalKind`, `RefusalKind.all()` and the
# order of the kinds, `Refusal.of` and `Refusal.measured`, the equality of
# `Refusal`, `CurveTerms`, `HostRefusal` and `Refusals` field by field, and
# `RefusalLog` (a push, the drop past `MAX_KEPT_REFUSALS`, a take that empties
# the log).
#
# Catches: a kind spelled wrongly or listed out of order; a kind that does not
# order by declaration; a `new` that sets the measurement or the terms; a
# `measured` that changes another field; an equality that ignores a field; a
# log that keeps more than the cap, drops one too early or too late, loses the
# count of the dropped, keeps its contents after a take, or reorders them.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.refusal import (
    CurveTerms,
    HostRefusal,
    MAX_KEPT_REFUSALS,
    Refusal,
    RefusalKind,
    RefusalLog,
    Refusals,
)
from js_types.sched import WorkerId


def _w(name: String) -> WorkerId:
    return WorkerId.new(name)


def _r(n: UInt64) -> Refusal:
    return Refusal.of(RefusalKind.Cpu, n, 1, 2)


# Catches: a kind spelled differently from the logs and metrics of the Rust
# release.
def test_each_kind_is_spelled_as_logs_and_metrics_spell_it() raises:
    assert_equal(RefusalKind.Cpu.as_str(), "cpu")
    assert_equal(RefusalKind.PredictedMemory.as_str(), "predicted-memory")
    assert_equal(RefusalKind.BookedMemory.as_str(), "booked-memory")
    assert_equal(RefusalKind.ColdCap.as_str(), "cold-cap")
    assert_equal(RefusalKind.CpuCurve.as_str(), "cpu-curve")
    assert_equal(RefusalKind.BookedOpenFiles.as_str(), "booked-open-files")
    assert_equal(RefusalKind.MemoryCurve.as_str(), "memory-curve")


# Catches: a kind that writes something other than its name.
def test_a_kind_writes_its_name() raises:
    assert_equal(String(RefusalKind.Cpu), "cpu")
    assert_equal(String(RefusalKind.MemoryCurve), "memory-curve")


# Catches: a kind missing from `all()`, listed twice, or out of order.
def test_all_lists_every_kind_in_declaration_order() raises:
    var all = RefusalKind.all()
    assert_equal(len(all), 7)
    assert_true(all[0] == RefusalKind.Cpu)
    assert_true(all[1] == RefusalKind.PredictedMemory)
    assert_true(all[2] == RefusalKind.BookedMemory)
    assert_true(all[3] == RefusalKind.ColdCap)
    assert_true(all[4] == RefusalKind.CpuCurve)
    assert_true(all[5] == RefusalKind.BookedOpenFiles)
    assert_true(all[6] == RefusalKind.MemoryCurve)


# Catches: two kinds taken for equal, or kinds that do not order by
# declaration.
def test_kinds_are_equal_only_with_themselves_and_order_by_declaration() raises:
    var all = RefusalKind.all()
    for i in range(len(all)):
        for j in range(len(all)):
            assert_equal(all[i] == all[j], i == j)
            assert_equal(all[i] != all[j], i != j)
            assert_equal(all[i] < all[j], i < j)
            assert_equal(all[i] <= all[j], i <= j)
            assert_equal(all[i] > all[j], i > j)
            assert_equal(all[i] >= all[j], i >= j)


# Catches: `Refusal.of` that swaps a figure or sets the measurement or the
# terms.
def test_a_new_refusal_carries_its_figures_and_no_measurement_or_terms() raises:
    var r = Refusal.of(RefusalKind.ColdCap, 3, 1, 4)
    assert_true(r.kind == RefusalKind.ColdCap)
    assert_equal(r.counted, UInt64(3))
    assert_equal(r.new, UInt64(1))
    assert_equal(r.limit, UInt64(4))
    assert_false(Bool(r.measured_cpu_millis))
    assert_false(Bool(r.terms))


# Catches: `measured` that changes another field or keeps the old measurement.
def test_measured_sets_only_the_measurement() raises:
    var r = Refusal.of(RefusalKind.Cpu, 7, 8, 9)
    var m = r.measured(Optional[UInt64](UInt64(2500)))
    assert_true(m.kind == RefusalKind.Cpu)
    assert_equal(m.counted, UInt64(7))
    assert_equal(m.new, UInt64(8))
    assert_equal(m.limit, UInt64(9))
    assert_true(Bool(m.measured_cpu_millis))
    assert_equal(m.measured_cpu_millis.value(), UInt64(2500))
    assert_false(Bool(m.terms))
    # The original is unchanged, and a measurement can be cleared again.
    assert_false(Bool(r.measured_cpu_millis))
    var cleared = m.measured(Optional[UInt64]())
    assert_false(Bool(cleared.measured_cpu_millis))
    assert_true(cleared == r)


# Catches: a refusal equality that ignores a field.
def test_refusals_are_equal_only_when_every_field_is() raises:
    var base = Refusal.of(RefusalKind.Cpu, 1, 2, 3)
    assert_true(base == Refusal.of(RefusalKind.Cpu, 1, 2, 3))
    assert_false(base != Refusal.of(RefusalKind.Cpu, 1, 2, 3))
    assert_true(base != Refusal.of(RefusalKind.ColdCap, 1, 2, 3))
    assert_true(base != Refusal.of(RefusalKind.Cpu, 9, 2, 3))
    assert_true(base != Refusal.of(RefusalKind.Cpu, 1, 9, 3))
    assert_true(base != Refusal.of(RefusalKind.Cpu, 1, 2, 9))
    assert_false(base == Refusal.of(RefusalKind.Cpu, 1, 2, 9))
    var some = base.measured(Optional[UInt64](UInt64(5)))
    assert_true(some != base)
    assert_true(some == base.measured(Optional[UInt64](UInt64(5))))
    assert_true(some != base.measured(Optional[UInt64](UInt64(6))))
    var with_terms = base
    with_terms.terms = Optional[CurveTerms](
        CurveTerms(offset_ms=UInt64(10), correction=Int128(-4))
    )
    assert_true(with_terms != base)
    assert_true(with_terms == with_terms)
    var other_terms = base
    other_terms.terms = Optional[CurveTerms](
        CurveTerms(offset_ms=UInt64(11), correction=Int128(-4))
    )
    assert_true(with_terms != other_terms)


# Catches: a curve-terms equality that ignores the offset or the correction.
def test_curve_terms_are_equal_only_when_both_fields_are() raises:
    var a = CurveTerms(offset_ms=UInt64(10), correction=Int128(-4))
    assert_true(a == CurveTerms(offset_ms=UInt64(10), correction=Int128(-4)))
    assert_true(a != CurveTerms(offset_ms=UInt64(11), correction=Int128(-4)))
    assert_true(a != CurveTerms(offset_ms=UInt64(10), correction=Int128(4)))
    assert_false(a == CurveTerms(offset_ms=UInt64(10), correction=Int128(5)))


# Catches: a host-refusal equality that ignores the worker or the refusal.
def test_host_refusals_are_equal_only_when_worker_and_refusal_are() raises:
    var a = HostRefusal(worker=_w("a"), refusal=_r(1))
    assert_true(a == HostRefusal(worker=_w("a"), refusal=_r(1)))
    assert_true(a != HostRefusal(worker=_w("b"), refusal=_r(1)))
    assert_true(a != HostRefusal(worker=_w("a"), refusal=_r(2)))
    assert_false(a == HostRefusal(worker=_w("b"), refusal=_r(2)))


# Catches: refusals that start non-empty, or an equality that ignores what is
# kept or the dropped count.
def test_refusals_start_empty_and_compare_by_kept_and_dropped() raises:
    var empty = Refusals()
    assert_equal(len(empty.kept), 0)
    assert_equal(empty.dropped, UInt64(0))
    assert_true(empty == Refusals())
    var with_dropped = Refusals()
    with_dropped.dropped = 1
    assert_true(with_dropped != empty)
    var with_kept = Refusals()
    with_kept.kept.append(HostRefusal(worker=_w("a"), refusal=_r(1)))
    assert_true(with_kept != empty)
    assert_true(with_kept == with_kept.copy())
    var other_kept = Refusals()
    other_kept.kept.append(HostRefusal(worker=_w("a"), refusal=_r(2)))
    assert_true(with_kept != other_kept)
    assert_false(with_kept == other_kept)


# Catches: a cap on kept refusals other than the Rust release's 1024.
def test_the_cap_on_kept_refusals_is_1024() raises:
    assert_equal(MAX_KEPT_REFUSALS, 1024)


# Catches: a log that reorders its refusals, or keeps them after a take.
def test_a_log_keeps_refusals_oldest_first_and_a_take_empties_it() raises:
    var log = RefusalLog()
    var none = log.take()
    assert_equal(len(none.kept), 0)
    assert_equal(none.dropped, UInt64(0))
    log.push(_w("a"), _r(1))
    log.push(_w("b"), _r(2))
    var got = log.take()
    assert_equal(len(got.kept), 2)
    assert_equal(got.dropped, UInt64(0))
    assert_true(got.kept[0] == HostRefusal(worker=_w("a"), refusal=_r(1)))
    assert_true(got.kept[1] == HostRefusal(worker=_w("b"), refusal=_r(2)))
    var again = log.take()
    assert_equal(len(again.kept), 0)
    assert_equal(again.dropped, UInt64(0))


# Catches: a log that keeps more than the cap, drops one too early, loses the
# dropped count, or keeps it after a take.
def test_a_log_drops_and_counts_refusals_past_the_cap() raises:
    var log = RefusalLog()
    for i in range(MAX_KEPT_REFUSALS - 1):
        log.push(_w("w"), _r(UInt64(i)))
    # One short of the cap: nothing dropped yet.
    var cap_minus_one = RefusalLog()
    for i in range(MAX_KEPT_REFUSALS - 1):
        cap_minus_one.push(_w("w"), _r(UInt64(i)))
    var short = cap_minus_one.take()
    assert_equal(len(short.kept), MAX_KEPT_REFUSALS - 1)
    assert_equal(short.dropped, UInt64(0))
    # The push that reaches the cap is kept; the ones after it are counted.
    log.push(_w("last"), _r(5000))
    log.push(_w("over1"), _r(5001))
    log.push(_w("over2"), _r(5002))
    var got = log.take()
    assert_equal(len(got.kept), MAX_KEPT_REFUSALS)
    assert_equal(got.dropped, UInt64(2))
    assert_true(got.kept[0] == HostRefusal(worker=_w("w"), refusal=_r(0)))
    assert_true(
        got.kept[MAX_KEPT_REFUSALS - 1]
        == HostRefusal(worker=_w("last"), refusal=_r(5000))
    )
    # A take resets both the buffer and the count.
    var after = log.take()
    assert_equal(len(after.kept), 0)
    assert_equal(after.dropped, UInt64(0))
    log.push(_w("fresh"), _r(1))
    var fresh = log.take()
    assert_equal(len(fresh.kept), 1)
    assert_equal(fresh.dropped, UInt64(0))


def main() raises:
    test_each_kind_is_spelled_as_logs_and_metrics_spell_it()
    test_a_kind_writes_its_name()
    test_all_lists_every_kind_in_declaration_order()
    test_kinds_are_equal_only_with_themselves_and_order_by_declaration()
    test_a_new_refusal_carries_its_figures_and_no_measurement_or_terms()
    test_measured_sets_only_the_measurement()
    test_refusals_are_equal_only_when_every_field_is()
    test_curve_terms_are_equal_only_when_both_fields_are()
    test_host_refusals_are_equal_only_when_worker_and_refusal_are()
    test_refusals_start_empty_and_compare_by_kept_and_dropped()
    test_the_cap_on_kept_refusals_is_1024()
    test_a_log_keeps_refusals_oldest_first_and_a_take_empties_it()
    test_a_log_drops_and_counts_refusals_past_the_cap()
    print("test_refusal: PASS")
