# =============================================================================
# test_score.mojo: the score's keys: slack (key 1), the memory miss (key 2) and
# the fit (key 5), on the design's example and at their edges.
#
# Ports, under their Rust names, eighteen tests of
# crates/js-sched/src/load/tests.rs:
# `the_design_example_goes_to_the_host_with_the_idle_gap`,
# `the_design_example_residuals_in_parts_per_million`,
# `the_design_example_keys`,
# `a_lighter_load_now_does_not_win_over_a_better_fit`,
# `near_overshoot_costs_more_than_far_overshoot`,
# `the_overshoot_zone_is_used_only_when_a_host_fits_inside_100_percent`,
# `overshoot_within_the_tolerance_is_ignored`, `the_tolerance_is_a_flag`,
# `memory_overshoot_counts_as_slack_too`,
# `the_h_plus_slot_is_scored_by_the_safety_keys_with_weight_one`,
# `the_fit_looks_only_at_the_leading_minutes_of_the_lease`,
# `the_life_in_minutes_is_clamped_to_one_through_the_horizon`,
# `the_fit_squares_the_binding_leftover_and_counts_the_stranded_one_by_balance`,
# `the_balance_range_stops_at_four`, `a_warm_key_must_fit_one_point_three_times`,
# `a_cold_key_must_fit_one_point_six_three_times`,
# `a_retry_must_fit_one_point_six_three_times` and
# `memory_unsafe_looks_at_every_slot_including_h_plus`. No other test is added.
# The Rust fake keeps its hosts in a map; here they are a list searched by name,
# and the Rust closures that fill a curve are the builders of `_Host`.
#
# Catches: a residual that rounds to nearest or reads the wrong side of the
# capacity; a slack that ignores the weights, the tolerance, the memory
# resource or the H+ slot; a tolerance that is fixed instead of a flag; a fit
# that looks past the lease's leading minutes, does not clamp its life to 1
# through the horizon, does not square the binding leftover or does not count
# the stranded one by the balance; a balance range that does not stop at four;
# a memory factor of the wrong size for a warm, cold or retried key, or a
# memory check that skips a slot or the H+ slot; a lighter load now outranking
# a better fit.
# =============================================================================

from std.os import abort
from std.testing import assert_equal, assert_false, assert_true

from js_sched.load import Charge, H_PLUS, HORIZON, SLOTS
from js_sched.score import (
    HostFacts,
    LeaseFacts,
    PredictedLoad,
    ScoreConfig,
    ScoreKey,
    residual,
    weight,
)
from js_sched.scorer import Scorer
from js_types.sched import LeaseId, WorkerId

comptime BIG_MEMORY: UInt64 = 1 << 40


@fieldwise_init
struct _Host(Copyable, Movable):
    """A worker's facts and its load and the lease's charge at every slot."""

    var facts: HostFacts
    var load_c: List[Charge]
    var new_c: List[Charge]

    @staticmethod
    def empty(cpu: UInt64, memory: UInt64) -> Self:
        """A worker of `cpu` millicores and `memory` bytes, carrying and asked
        for nothing."""
        var load_c = List[Charge]()
        var new_c = List[Charge]()
        for _ in range(SLOTS):
            load_c.append(Charge.default())
            new_c.append(Charge.default())
        return Self(
            facts=HostFacts(
                cpu_capacity_millis=cpu,
                memory_capacity_bytes=memory,
                fit_minutes=1,
                fallback=False,
                measured_above_predicted=False,
                same_key_millis=0,
                new_key_millis=0,
                uncovered_leases=0,
                booked_with_lease=Charge.default(),
            ),
            load_c=load_c^,
            new_c=new_c^,
        )

    def cpu_load_all(self, v: UInt64) -> Self:
        """The CPU load `v` at every slot."""
        var out = self.copy()
        for s in range(SLOTS):
            out.load_c[s].cpu_millis = v
        return out^

    def cpu_load_at(self, slot: Int, v: UInt64) -> Self:
        """The CPU load `v` at `slot` and 0 at every other."""
        var out = self.copy()
        for s in range(SLOTS):
            out.load_c[s].cpu_millis = v if s == slot else UInt64(0)
        return out^

    def cpu_load_until(self, last_slot: Int, v_le: UInt64, v_after: UInt64) -> Self:
        """The CPU load `v_le` up to `last_slot` and `v_after` after it."""
        var out = self.copy()
        for s in range(SLOTS):
            out.load_c[s].cpu_millis = v_le if s <= last_slot else v_after
        return out^

    def cpu_new_range(self, first: Int, last: Int, v_in: UInt64, v_out: UInt64) -> Self:
        """The CPU charge `v_in` from `first` to `last` and `v_out` at every
        other slot."""
        var out = self.copy()
        for s in range(SLOTS):
            out.new_c[s].cpu_millis = v_in if (s >= first and s <= last) else v_out
        return out^

    def mem_load_at(self, slot: Int, v: UInt64) -> Self:
        """The memory load `v` at `slot` and 0 at every other."""
        var out = self.copy()
        for s in range(SLOTS):
            out.load_c[s].memory_bytes = v if s == slot else UInt64(0)
        return out^

    def mem_new_at(self, slot: Int, v: UInt64) -> Self:
        """The memory charge `v` at `slot` and 0 at every other."""
        var out = self.copy()
        for s in range(SLOTS):
            out.new_c[s].memory_bytes = v if s == slot else UInt64(0)
        return out^

    def life(self, minutes: UInt8) -> Self:
        """The lease's life in minutes."""
        var out = self.copy()
        out.facts.fit_minutes = minutes
        return out^


@fieldwise_init
struct _Fake(PredictedLoad, Copyable, Movable):
    """The predicted load of named hosts, searched by name."""

    var facts_lease: LeaseFacts
    var names: List[String]
    var hosts: List[_Host]

    def _index(self, worker: WorkerId) -> Int:
        for i in range(len(self.names)):
            if self.names[i] == worker.as_str():
                return i
        abort("_Fake: no such host: " + worker.as_str())

    def lease(self) -> LeaseFacts:
        return self.facts_lease

    def load(self, worker: WorkerId, slot: Int) -> Charge:
        return self.hosts[self._index(worker)].load_c[slot]

    def charge(self, worker: WorkerId, slot: Int) -> Charge:
        return self.hosts[self._index(worker)].new_c[slot]

    def host(self, worker: WorkerId) -> HostFacts:
        return self.hosts[self._index(worker)].facts


def _lease_facts() -> LeaseFacts:
    return LeaseFacts(lease=LeaseId.new(1, 2), cold=False, retry=False)


def _fake1(n1: String, h1: _Host) -> _Fake:
    var names = List[String]()
    var hosts = List[_Host]()
    names.append(n1)
    hosts.append(h1.copy())
    return _Fake(facts_lease=_lease_facts(), names=names^, hosts=hosts^)


def _fake2(n1: String, h1: _Host, n2: String, h2: _Host) -> _Fake:
    var names = List[String]()
    var hosts = List[_Host]()
    names.append(n1)
    hosts.append(h1.copy())
    names.append(n2)
    hosts.append(h2.copy())
    return _Fake(facts_lease=_lease_facts(), names=names^, hosts=hosts^)


def _fake3(n1: String, h1: _Host, n2: String, h2: _Host, n3: String, h3: _Host) -> _Fake:
    var names = List[String]()
    var hosts = List[_Host]()
    names.append(n1)
    hosts.append(h1.copy())
    names.append(n2)
    hosts.append(h2.copy())
    names.append(n3)
    hosts.append(h3.copy())
    return _Fake(facts_lease=_lease_facts(), names=names^, hosts=hosts^)


def _key(fake: _Fake, name: String) -> ScoreKey:
    var scorer = Scorer.default()
    return scorer.key(fake, WorkerId.new(name))


def _pick(fake: _Fake, order: List[String]) -> String:
    var candidates = List[WorkerId]()
    for i in range(len(order)):
        candidates.append(WorkerId.new(order[i]))
    var scorer = Scorer.default()
    var chosen = scorer.choose(fake, candidates)
    if not chosen:
        abort("_pick: no candidate chosen")
    return chosen.value().as_str()


def _order(a: String, b: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    out.append(b)
    return out^


# The design's example: two 88-thread hosts. A runs 60 cores in minutes 0 to 4
# (dilated) and 10 after; B runs a flat 30. The new lease is 24 cores when quiet
# and 60 in minutes 5 to 15.
def _example() -> _Fake:
    var a = _Host.empty(88_000, BIG_MEMORY).cpu_load_until(4, 60_000, 10_000).cpu_new_range(
        5, 15, 60_000, 24_000
    ).life(16)
    var b = _Host.empty(88_000, BIG_MEMORY).cpu_load_all(30_000).cpu_new_range(
        5, 15, 60_000, 24_000
    ).life(16)
    return _fake2("a", a, "b", b)


def test_the_design_example_goes_to_the_host_with_the_idle_gap() raises:
    # Catches: a choice that depends on the candidates' order, or that picks the
    # host that is emptier now (B) over the one with the idle gap (A).
    var fake = _example()
    assert_equal(_pick(fake, _order("a", "b")), "a")
    assert_equal(_pick(fake, _order("b", "a")), "a")


def test_the_design_example_residuals_in_parts_per_million() raises:
    # Rounded down: the design's text rounds to nearest (45,455 and 386,364).
    # Catches: a residual rounded to nearest, or an overshoot reported as a
    # leftover.
    var r1 = residual(88_000, 60_000, 24_000)
    assert_equal(r1[0], UInt128(45_454))
    assert_equal(r1[1], UInt128(0))
    var r2 = residual(88_000, 10_000, 60_000)
    assert_equal(r2[0], UInt128(204_545))
    assert_equal(r2[1], UInt128(0))
    var r3 = residual(88_000, 30_000, 24_000)
    assert_equal(r3[0], UInt128(386_363))
    assert_equal(r3[1], UInt128(0))
    var r4 = residual(88_000, 30_000, 60_000)
    assert_equal(r4[0], UInt128(0))
    assert_equal(r4[1], UInt128(22_727))


def _example_fit(le4: UInt128, after: UInt128) -> UInt128:
    """The fit over the lease's 16 minutes; memory is untouched, so the
    leftover of that resource is the whole of it and the difference to the
    binding one is stranded."""
    var total = UInt128(0)
    for slot in range(16):
        var x = le4 if slot <= 4 else after
        total += weight(slot) * (2 * x * x + (1_000_000 - x) * (1_000_000 - x))
    return total


def test_the_design_example_keys() raises:
    # Catches: a slack that charges A, or that leaves out the weights or the
    # tolerance for B; a fit that does not follow the weighted formula over the
    # lease's 16 minutes.
    var fake = _example()
    var a = _key(fake, "a")
    var b = _key(fake, "b")
    # A is never above 88 cores.
    assert_equal(a.slack(), UInt128(0))
    # B is 22,727 ppm over at minutes 5 to 15, 12,727 above the tolerance,
    # weights 26 to 16.
    var weights = UInt128(0)
    for s in range(16, 27):
        weights += UInt128(s)
    assert_equal(b.slack(), weights * 12_727)
    assert_equal(a.fit(), _example_fit(45_454, 204_545))
    assert_equal(b.fit(), _example_fit(386_363, 0))


def test_a_lighter_load_now_does_not_win_over_a_better_fit() raises:
    # The example host that is emptier now (B, 30 of 88 cores against A's 60)
    # loses.
    # Catches: a ranking by the load at minute 0.
    var fake = _example()
    assert_true(fake.hosts[1].load_c[0].cpu_millis < fake.hosts[0].load_c[0].cpu_millis)
    assert_true(_key(fake, "a") < _key(fake, "b"))


def test_near_overshoot_costs_more_than_far_overshoot() raises:
    # Both are 5% over at one slot; the one at minute 2 weighs 29, the one at
    # minute 20, 11.
    # Catches: a slack that weighs every minute alike.
    var near = _Host.empty(100_000, BIG_MEMORY).cpu_load_at(2, 105_000)
    var far = _Host.empty(100_000, BIG_MEMORY).cpu_load_at(20, 105_000)
    var fake = _fake2("near", near, "far", far)
    assert_equal(_key(fake, "near").slack(), UInt128(29 * (50_000 - 10_000)))
    assert_equal(_key(fake, "far").slack(), UInt128(11 * (50_000 - 10_000)))
    assert_equal(_pick(fake, _order("near", "far")), "far")


def test_the_overshoot_zone_is_used_only_when_a_host_fits_inside_100_percent() raises:
    # Catches: a host that overshoots at one slot chosen over one that stays
    # inside its capacity.
    var over = _Host.empty(100_000, BIG_MEMORY).cpu_load_at(29, 105_000)
    var inside = _Host.empty(100_000, BIG_MEMORY).cpu_load_all(99_000)
    var fake = _fake2("over", over, "inside", inside)
    assert_equal(_pick(fake, _order("over", "inside")), "inside")
    assert_equal(_key(fake, "inside").slack(), UInt128(0))


def test_overshoot_within_the_tolerance_is_ignored() raises:
    # 1% over is exactly the default tolerance: no slack; a little more is
    # slack.
    # Catches: a tolerance that is exclusive, or one that charges the whole
    # overshoot instead of what is above it.
    var at_tol = _Host.empty(100_000, BIG_MEMORY).cpu_load_at(0, 101_000)
    var above = _Host.empty(100_000, BIG_MEMORY).cpu_load_at(0, 101_100)
    var fake = _fake2("at", at_tol, "above", above)
    assert_equal(_key(fake, "at").slack(), UInt128(0))
    assert_equal(_key(fake, "above").slack(), UInt128(31 * 1_000))


def test_the_tolerance_is_a_flag() raises:
    # Catches: a tolerance fixed in the code.
    var host = _Host.empty(100_000, BIG_MEMORY).cpu_load_at(0, 101_000)
    var fake = _fake1("h", host)
    var strict = ScoreConfig.new(1, 0, 250_000).value()
    var scorer = Scorer.new(strict)
    var k = scorer.key(fake, WorkerId.new("h"))
    assert_equal(k.slack(), UInt128(31 * 10_000))


def test_memory_overshoot_counts_as_slack_too() raises:
    # Catches: a slack that reads CPU only.
    var host = _Host.empty(100_000, 1_000).mem_load_at(3, 1_100)
    var fake = _fake1("h", host)
    # 10% over in memory at minute 3 (weight 28), 90,000 above the 10,000
    # tolerance.
    assert_equal(_key(fake, "h").slack(), UInt128(28 * 90_000))


def test_the_h_plus_slot_is_scored_by_the_safety_keys_with_weight_one() raises:
    # Catches: an H+ slot left out of the slack, or weighed as a minute.
    var host = _Host.empty(100_000, BIG_MEMORY).cpu_load_at(H_PLUS, 105_000)
    var fake = _fake1("h", host)
    assert_equal(_key(fake, "h").slack(), UInt128(40_000))
    assert_equal(weight(H_PLUS), UInt128(1))
    assert_equal(weight(0), UInt128(31))
    assert_equal(weight(HORIZON), UInt128(1))


def test_the_fit_looks_only_at_the_leading_minutes_of_the_lease() raises:
    # The hosts differ at minute 10 and at H+, below 100%, so slack is 0 for
    # both.
    # Catches: a fit that reads minutes past the lease's life, or the H+ slot.
    var quiet = _Host.empty(100_000, BIG_MEMORY)
    var busy10 = _Host.empty(100_000, BIG_MEMORY).cpu_load_at(10, 50_000)
    var busy_h = _Host.empty(100_000, BIG_MEMORY).cpu_load_at(H_PLUS, 50_000)
    var fake = _fake3("q", quiet, "b10", busy10, "bh", busy_h)
    assert_equal(_key(fake, "q").fit(), _key(fake, "bh").fit())
    assert_equal(_key(fake, "q").fit(), _key(fake, "b10").fit())

    var fake_long = _fake3(
        "q",
        _Host.empty(100_000, BIG_MEMORY).life(11),
        "b10",
        _Host.empty(100_000, BIG_MEMORY).cpu_load_at(10, 50_000).life(11),
        "bh",
        _Host.empty(100_000, BIG_MEMORY).cpu_load_at(H_PLUS, 50_000).life(11),
    )
    assert_true(_key(fake_long, "q").fit() != _key(fake_long, "b10").fit())
    assert_equal(_key(fake_long, "q").fit(), _key(fake_long, "bh").fit())


def _fit_at_life(life: UInt8) -> UInt128:
    var h = _Host.empty(100_000, BIG_MEMORY).cpu_load_all(50_000).life(life)
    return _key(_fake1("h", h), "h").fit()


def test_the_life_in_minutes_is_clamped_to_one_through_the_horizon() raises:
    # Catches: a life of 0 that scores no slot, or a life past the horizon that
    # reads more than minutes 0 to 29 of the fit.
    assert_equal(_fit_at_life(0), _fit_at_life(1))
    assert_equal(_fit_at_life(UInt8(HORIZON)), _fit_at_life(255))
    assert_true(_fit_at_life(1) != _fit_at_life(2))
    assert_true(_fit_at_life(29) != _fit_at_life(30))
    # Minutes 0 to 29 with weights 31 down to 2: the same leftover in every
    # slot.
    var x = UInt128(500_000)
    var per_slot = 2 * x * x + (1_000_000 - x) * (1_000_000 - x)
    var weights = UInt128(0)
    for w in range(2, 32):
        weights += UInt128(w)
    assert_equal(_fit_at_life(30), weights * per_slot)


def test_the_fit_squares_the_binding_leftover_and_counts_the_stranded_one_by_balance() raises:
    # Slot 0 only (life 1): CPU leftover 40%, memory leftover 10%; memory binds.
    # Catches: a fit that does not square the leftover, that squares the wrong
    # resource, or that weighs the stranded one by something other than the
    # balance.
    var host = _Host.empty(1_000, 1_000).cpu_load_at(0, 600).mem_load_at(0, 900).life(1)
    var fake = _fake1("h", host)
    var binding = UInt128(2) * 100_000 * 100_000
    var stranded = UInt128(300_000) * 300_000

    var c0 = ScoreConfig.new(0, 10_000, 250_000).value()
    var s0 = Scorer.new(c0)
    assert_equal(s0.key(fake, WorkerId.new("h")).fit(), 31 * binding)
    var c1 = ScoreConfig.new(1, 10_000, 250_000).value()
    var s1 = Scorer.new(c1)
    assert_equal(s1.key(fake, WorkerId.new("h")).fit(), 31 * (binding + stranded))
    var c4 = ScoreConfig.new(4, 10_000, 250_000).value()
    var s4 = Scorer.new(c4)
    assert_equal(s4.key(fake, WorkerId.new("h")).fit(), 31 * (binding + 4 * stranded))


def test_the_balance_range_stops_at_four() raises:
    # Catches: a balance above four accepted, or four refused, or a default
    # that is not balance 1, tolerance 1% and key share 25%.
    assert_true(Bool(ScoreConfig.new(4, 0, 0)))
    assert_false(Bool(ScoreConfig.new(5, 0, 0)))
    var d = ScoreConfig.default()
    assert_true(d == ScoreConfig.new(1, 10_000, 250_000).value())


def _memory_unsafe(cold: Bool, lm: UInt64, nm: UInt64, slot: Int) -> Bool:
    var host = _Host.empty(100_000, 1_000).mem_load_at(slot, lm).mem_new_at(slot, nm)
    var fake = _fake1("h", host)
    fake.facts_lease.cold = cold
    return _key(fake, "h").memory_unsafe()


def test_a_warm_key_must_fit_one_point_three_times() raises:
    # ceil(769 * 1.3) = 1000, ceil(770 * 1.3) = 1001.
    # Catches: a warm factor above or below 1.3, or a load that is padded too.
    assert_false(_memory_unsafe(False, 0, 769, 0))
    assert_true(_memory_unsafe(False, 0, 770, 0))
    # The load adds as is.
    assert_false(_memory_unsafe(False, 100, 692, 0))
    assert_true(_memory_unsafe(False, 101, 692, 0))


def test_a_cold_key_must_fit_one_point_six_three_times() raises:
    # ceil(613 * 1.63) = 1000, ceil(614 * 1.63) = 1001.
    # Catches: a cold key held to the warm factor, or a cold factor off by one.
    assert_false(_memory_unsafe(True, 0, 613, 0))
    assert_true(_memory_unsafe(True, 0, 614, 0))


def _unsafe_as(cold: Bool, retry: Bool, nm: UInt64) -> Bool:
    var host = _Host.empty(100_000, 1_000).mem_new_at(0, nm)
    var fake = _fake1("h", host)
    fake.facts_lease.cold = cold
    fake.facts_lease.retry = retry
    return _key(fake, "h").memory_unsafe()


# Catches: a retry of a warm key held to the warm factor (its last run missed,
# so it is held to the cold one): 614 bytes fit 1.3 times in 1,000 but not 1.63
# times.
def test_a_retry_must_fit_one_point_six_three_times() raises:
    assert_false(_unsafe_as(False, False, 614))
    assert_false(_unsafe_as(False, True, 613))
    assert_true(_unsafe_as(False, True, 614))
    assert_true(_unsafe_as(True, True, 614))


def test_memory_unsafe_looks_at_every_slot_including_h_plus() raises:
    # Catches: a memory check that stops at some minute or skips the H+ slot.
    assert_true(_memory_unsafe(False, 0, 770, 17))
    assert_true(_memory_unsafe(False, 0, 770, H_PLUS))
    assert_false(_memory_unsafe(False, 0, 769, H_PLUS))


def main() raises:
    test_the_design_example_goes_to_the_host_with_the_idle_gap()
    test_the_design_example_residuals_in_parts_per_million()
    test_the_design_example_keys()
    test_a_lighter_load_now_does_not_win_over_a_better_fit()
    test_near_overshoot_costs_more_than_far_overshoot()
    test_the_overshoot_zone_is_used_only_when_a_host_fits_inside_100_percent()
    test_overshoot_within_the_tolerance_is_ignored()
    test_the_tolerance_is_a_flag()
    test_memory_overshoot_counts_as_slack_too()
    test_the_h_plus_slot_is_scored_by_the_safety_keys_with_weight_one()
    test_the_fit_looks_only_at_the_leading_minutes_of_the_lease()
    test_the_life_in_minutes_is_clamped_to_one_through_the_horizon()
    test_the_fit_squares_the_binding_leftover_and_counts_the_stranded_one_by_balance()
    test_the_balance_range_stops_at_four()
    test_a_warm_key_must_fit_one_point_three_times()
    test_a_cold_key_must_fit_one_point_six_three_times()
    test_a_retry_must_fit_one_point_six_three_times()
    test_memory_unsafe_looks_at_every_slot_including_h_plus()
    print("test_score: PASS")
