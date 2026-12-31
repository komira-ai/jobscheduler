# =============================================================================
# test_sim_ag_cold_lease_late_peak.mojo: sim ag, a cold lease and a late peak.
# 88-thread hosts, 64 GiB each. A is at 70% of CPU now and its own predicted load
# reaches 108% (with the lease) at minute 10; B is at 80% flat. The cold lease is
# charged flat: 2 cores and 4 GiB at every slot, `L = 1`. Exercises: key 1 over
# every predicate slot.
#
# The row gives CPU figures only. On CPU alone the fit at `tau = 0` prefers the
# fuller host, B, so the control (scoring at `tau = 0` only picks A) needs A to be
# the better fit now: A is 50 GiB full in memory and B 10 GiB, which leaves B's
# memory stranded.
#
# The port of crates/js-sched/tests/sim_ag_cold_lease_late_peak.rs: the tests
# a_cold_lease_goes_to_b_because_a_is_108_percent_at_minute_ten,
# scoring_at_minute_zero_only_would_pick_a and
# with_key_1_constant_the_late_peak_is_not_seen_and_a_is_picked.
#
# Differences from the Rust tests: the fake is `js_sched.testing_score_fake`,
# whose curves are lists of one value per slot.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.load import SLOTS
from js_sched.testing_score_fake import (
    AtSlotZero,
    CORES_88,
    Fake,
    GIB,
    Host,
    flat_slots,
    key_1_constant,
    pick,
    pick_with,
)

comptime MEMORY: UInt64 = 64 * GIB
comptime FLAT_CPU: UInt64 = 2_000
comptime FLAT_MEMORY: UInt64 = 4 * GIB
# A's load without the lease at minute 10, so that with the lease it is 108% of 88
# cores.
comptime A_PEAK: UInt64 = CORES_88 * 108 // 100 - FLAT_CPU


def _a_cpu() -> List[UInt64]:
    var out = List[UInt64]()
    for slot in range(SLOTS):
        if slot == 10:
            out.append(A_PEAK)
        else:
            out.append(CORES_88 * 70 // 100)
    return out^


def _fake() -> Fake:
    var a = Host.empty(CORES_88, MEMORY)
    a.set_cpu_load(_a_cpu())
    a.set_mem_load(flat_slots(50 * GIB))
    a.set_cpu_new(flat_slots(FLAT_CPU))
    a.set_mem_new(flat_slots(FLAT_MEMORY))
    var b = Host.empty(CORES_88, MEMORY)
    b.set_cpu_load(flat_slots(CORES_88 * 80 // 100))
    b.set_mem_load(flat_slots(10 * GIB))
    b.set_cpu_new(flat_slots(FLAT_CPU))
    b.set_mem_new(flat_slots(FLAT_MEMORY))
    var fake = Fake(True)
    fake.add("a", a^)
    fake.add("b", b^)
    return fake^


def _order(first: String, second: String) -> List[String]:
    var out = List[String]()
    out.append(first)
    out.append(second)
    return out^


def test_a_cold_lease_goes_to_b_because_a_is_108_percent_at_minute_ten() raises:
    var fake = _fake()
    # Both pass the predicate (A peaks at 95.04 cores against the cap of 96.8).
    assert_true(fake.admits("a") and fake.admits("b"))
    var candidates = fake.admitted(_order("a", "b"))
    assert_equal(len(candidates), 2)
    # The previous rule, the load now: A is at 70%, B at 80%.
    assert_equal(fake.least_loaded_now(candidates), "a")
    assert_equal(pick(fake.copy(), candidates), "b")
    var reversed = fake.admitted(_order("b", "a"))
    assert_equal(pick(fake.copy(), reversed), "b")


def test_scoring_at_minute_zero_only_would_pick_a() raises:
    # Control: every slot read as slot 0. A is the better fit now and the peak is
    # not seen.
    var fake = _fake()
    var candidates = fake.admitted(_order("a", "b"))
    assert_equal(pick(AtSlotZero(fake.copy()), candidates), "a")


def test_with_key_1_constant_the_late_peak_is_not_seen_and_a_is_picked() raises:
    # The fit of a flat lease is the residual now (`L = 1`); only key 1 looks at
    # minute 10.
    var fake = _fake()
    var candidates = fake.admitted(_order("a", "b"))
    var scorer = key_1_constant()
    assert_equal(pick_with(scorer, fake.copy(), candidates), "a")


def main() raises:
    test_a_cold_lease_goes_to_b_because_a_is_108_percent_at_minute_ten()
    test_scoring_at_minute_zero_only_would_pick_a()
    test_with_key_1_constant_the_late_peak_is_not_seen_and_a_is_picked()
    print("test_sim_ag_cold_lease_late_peak: PASS")
