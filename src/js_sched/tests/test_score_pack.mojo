# =============================================================================
# test_score_pack.mojo: the pack limit, the rule between key 2 and key 3 of the
# score.
#
# Ports the 17 tests of crates/js-sched/src/load/tests/pack.rs under their Rust
# names: `exactly_at_the_limit_is_within_and_one_millicore_over_is_past`,
# `memory_is_the_binding_share_when_it_is_the_larger`,
# `a_resource_of_capacity_zero_has_share_zero`, `the_share_is_rounded_up`,
# `past_the_limit_the_least_full_host_comes_first`,
# `within_the_limit_beats_past_it_even_when_the_fit_is_worse`,
# `within_the_limit_the_fullest_host_is_still_packed`,
# `key_1_comes_before_the_pack_limit`, `key_2_comes_before_the_pack_limit`,
# `the_pack_limit_comes_before_key_3`,
# `the_pack_limit_is_reported_as_the_deciding_rule`,
# `equal_shares_past_the_limit_are_a_tie_break`,
# `with_pack_limit_sets_and_clamps`, `the_default_pack_limit_is_500_permille`,
# `the_score_config_of_a_load_config_carries_the_pack_limit`,
# `within_orders_before_past_and_past_by_share` and
# `a_share_beyond_64_bits_is_capped`. The Host and Fake helpers of load/tests.rs
# are written here as `_Host` and `_Fake`, the builders with explicit loops.
#
# Catches: a limit compared with `<` instead of `<=`; a share not rounded up; a
# resource of capacity zero dividing or deciding; past-limit workers packed by
# the fit; the pack limit placed after key 5 or after key 3, or before key 1 or
# key 2; the pack limit not reported as the deciding rule; equal shares past the
# limit not a tie-break; a pack limit not clamped to 1.0x or not read from the
# load config; a share beyond 64 bits wrapping instead of capping.
# =============================================================================

from std.os import abort
from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.load import Charge, DEFAULT_PACK_LIMIT_PERMILLE, SLOTS
from js_sched.score import (
    DecidedBy,
    HostFacts,
    LeaseFacts,
    Pack,
    PredictedLoad,
    ScoreConfig,
    ScoreKey,
)
from js_sched.scorer import Scorer
from js_types.sched import LeaseId, WorkerId

comptime CPU: UInt64 = 100_000
comptime MEMORY: UInt64 = 1_000_000


struct _Host(Copyable, Movable):
    """A worker: its facts, its predicted load and the new lease's charge."""

    var facts: HostFacts
    var loads: List[Charge]
    var news: List[Charge]

    def __init__(out self, cpu: UInt64, memory: UInt64):
        """A worker of `cpu` millicores and `memory` bytes, carrying and asked
        for nothing."""
        self.facts = HostFacts(
            cpu_capacity_millis=cpu,
            memory_capacity_bytes=memory,
            fit_minutes=1,
            fallback=False,
            measured_above_predicted=False,
            same_key_millis=0,
            new_key_millis=0,
            uncovered_leases=0,
            booked_with_lease=Charge.default(),
        )
        self.loads = List[Charge]()
        self.news = List[Charge]()
        for _ in range(SLOTS):
            self.loads.append(Charge.default())
            self.news.append(Charge.default())

    def cpu_load_all(self, v: UInt64) -> Self:
        var out = self.copy()
        for s in range(SLOTS):
            out.loads[s].cpu_millis = v
        return out^

    def mem_load_all(self, v: UInt64) -> Self:
        var out = self.copy()
        for s in range(SLOTS):
            out.loads[s].memory_bytes = v
        return out^

    def mem_new_all(self, v: UInt64) -> Self:
        var out = self.copy()
        for s in range(SLOTS):
            out.news[s].memory_bytes = v
        return out^


def _sized(cpu_capacity: UInt64, memory_capacity: UInt64, cpu: UInt64, memory: UInt64) -> _Host:
    """A worker of `cpu_capacity` millicores and `memory_capacity` bytes that
    has `cpu` millicores and `memory` bytes booked with the new lease. Its
    predicted load is nothing, so its fit is the same as another such
    worker's until a load is set."""
    var host = _Host(cpu_capacity, memory_capacity)
    host.facts.booked_with_lease = Charge(cpu_millis=cpu, memory_bytes=memory)
    return host^


def _booked(cpu: UInt64, memory: UInt64) -> _Host:
    """A worker of `CPU` millicores and `MEMORY` bytes with `cpu` and `memory`
    booked."""
    return _sized(CPU, MEMORY, cpu, memory)


struct _Fake(PredictedLoad, Copyable, Movable):
    var facts_lease: LeaseFacts
    var workers: List[WorkerId]
    var hosts: List[_Host]

    def __init__(out self):
        self.facts_lease = LeaseFacts(lease=LeaseId.new(1, 2), cold=False, retry=False)
        self.workers = List[WorkerId]()
        self.hosts = List[_Host]()

    def add(self, name: String, host: _Host) -> Self:
        var out = self.copy()
        out.workers.append(WorkerId.new(name))
        out.hosts.append(host.copy())
        return out^

    def _at(self, worker: WorkerId) -> Int:
        for i in range(len(self.workers)):
            if self.workers[i] == worker:
                return i
        abort("a worker the fake does not know")

    def lease(self) -> LeaseFacts:
        return self.facts_lease

    def load(self, worker: WorkerId, slot: Int) -> Charge:
        return self.hosts[self._at(worker)].loads[slot]

    def charge(self, worker: WorkerId, slot: Int) -> Charge:
        return self.hosts[self._at(worker)].news[slot]

    def host(self, worker: WorkerId) -> HostFacts:
        return self.hosts[self._at(worker)].facts


def _fake1(a: String, ha: _Host) -> _Fake:
    return _Fake().add(a, ha)


def _fake2(a: String, ha: _Host, b: String, hb: _Host) -> _Fake:
    return _Fake().add(a, ha).add(b, hb)


def _fake3(a: String, ha: _Host, b: String, hb: _Host, c: String, hc: _Host) -> _Fake:
    return _Fake().add(a, ha).add(b, hb).add(c, hc)


def _names(a: String) -> List[WorkerId]:
    var out = List[WorkerId]()
    out.append(WorkerId.new(a))
    return out^


def _names2(a: String, b: String) -> List[WorkerId]:
    var out = _names(a)
    out.append(WorkerId.new(b))
    return out^


def _names3(a: String, b: String, c: String) -> List[WorkerId]:
    var out = _names2(a, b)
    out.append(WorkerId.new(c))
    return out^


def _key(fake: _Fake, name: String) -> ScoreKey:
    var scorer = Scorer.default()
    return scorer.key(fake.copy(), WorkerId.new(name))


def _pick(fake: _Fake, candidates: List[WorkerId]) -> String:
    var scorer = Scorer.default()
    var chosen = scorer.choose(fake.copy(), candidates)
    if not chosen:
        abort("a candidate")
    return chosen.value().as_str()


def _pack_of(host: _Host) -> Pack:
    return _key(_fake1("a", host), "a").pack()


def _pack_at(fake: _Fake, limit: UInt32, name: String) -> Pack:
    var scorer = Scorer.new(ScoreConfig.default().with_pack_limit(limit))
    return scorer.key(fake.copy(), WorkerId.new(name)).pack()


def _explained_by(fake: _Fake, candidates: List[WorkerId]) -> DecidedBy:
    var scorer = Scorer.default()
    var r = scorer.choose_explained(fake.copy(), candidates)
    if not r:
        abort("a candidate")
    return r.value().by


def _explained_worker(fake: _Fake, candidates: List[WorkerId]) -> String:
    var scorer = Scorer.default()
    var r = scorer.choose_explained(fake.copy(), candidates)
    if not r:
        abort("a candidate")
    return r.value().worker.as_str()


# Behaviour: a worker whose bookings with the lease are exactly the limit (0.5x
# of its CPU, 500 permille) is within it; one millicore more is past it, with
# the share in parts per million rounded up.
# Catches: the limit compared with `<` instead of `<=`.
def test_exactly_at_the_limit_is_within_and_one_millicore_over_is_past() raises:
    assert_true(_pack_of(_booked(50_000, 0)) == Pack.Within)
    assert_true(_pack_of(_booked(50_001, 0)) == Pack.past(500_010))
    assert_true(_pack_of(_booked(0, 0)) == Pack.Within)


# Behaviour: memory is the binding resource when it is the larger share: low CPU
# with memory over the limit is past, with the memory's share; memory exactly at
# the limit is within; when the CPU share is the larger it binds instead.
# Catches: only the CPU share read, or the smaller of the two shares used.
def test_memory_is_the_binding_share_when_it_is_the_larger() raises:
    assert_true(_pack_of(_booked(10_000, 500_000)) == Pack.Within)
    assert_true(_pack_of(_booked(10_000, 900_000)) == Pack.past(900_000))
    assert_true(_pack_of(_booked(95_000, 850_000)) == Pack.past(950_000))


# Behaviour: a resource the worker has none of is one it cannot fill: its share
# is 0, so the other resource alone decides, and a worker with neither is
# within.
# Catches: a division by zero, or a capacity of zero taken as full.
def test_a_resource_of_capacity_zero_has_share_zero() raises:
    assert_true(_pack_of(_sized(0, MEMORY, 5_000, 500_000)) == Pack.Within)
    assert_true(_pack_of(_sized(0, MEMORY, 5_000, 900_000)) == Pack.past(900_000))
    assert_true(_pack_of(_sized(CPU, 0, 50_000, 7_000)) == Pack.Within)
    assert_true(_pack_of(_sized(CPU, 0, 90_000, 7_000)) == Pack.past(900_000))
    assert_true(_pack_of(_sized(0, 0, 5_000, 7_000)) == Pack.Within)


# Behaviour: the share is rounded up to the next part per million, so a worker a
# hair past the limit is never taken for one within it (1 of 3 millicores is
# 333333.3 ppm: past a limit of 0, as 333334).
# Catches: the share rounded down, which would put 1 of 3 at 333333.
def test_the_share_is_rounded_up() raises:
    var fake = _fake1("a", _sized(3, MEMORY, 1, 0))
    var config = ScoreConfig.default().with_pack_limit(0)
    var scorer = Scorer.new(config)
    var key = scorer.key(fake.copy(), WorkerId.new("a"))
    assert_true(key.pack() == Pack.past(333_334))


# Behaviour: among workers past the limit the one with the smaller booked share
# comes first, although the fit (key 5) prefers the fullest: of 90%, 95% and 85%
# the 85% is taken, in whatever order they are offered.
# Catches: past-limit workers packed by the fit, the way within-limit workers
# are.
def test_past_the_limit_the_least_full_host_comes_first() raises:
    # The fuller the predicted load (CPU and memory alike), the better the fit.
    var fake = _fake3(
        "p90",
        _booked(90_000, 0).cpu_load_all(80_000).mem_load_all(800_000),
        "p95",
        _booked(95_000, 0).cpu_load_all(90_000).mem_load_all(900_000),
        "p85",
        _booked(85_000, 0).cpu_load_all(70_000).mem_load_all(700_000),
    )
    assert_true(_key(fake, "p95").fit() < _key(fake, "p90").fit())
    assert_true(_key(fake, "p90").fit() < _key(fake, "p85").fit())
    assert_equal(_pick(fake, _names3("p90", "p95", "p85")), "p85")
    assert_equal(_pick(fake, _names3("p95", "p85", "p90")), "p85")
    assert_equal(_pick(fake, _names3("p85", "p90", "p95")), "p85")
    assert_equal(_pick(fake, _names2("p95", "p90")), "p90")


# Behaviour: a worker within the limit comes before one past it even when the
# past one is the better fit.
# Catches: the pack limit placed after key 5.
def test_within_the_limit_beats_past_it_even_when_the_fit_is_worse() raises:
    var fake = _fake2(
        "within",
        _booked(40_000, 0).cpu_load_all(10_000),
        "past",
        _booked(85_000, 0).cpu_load_all(84_000),
    )
    assert_true(_key(fake, "past").fit() < _key(fake, "within").fit())
    assert_equal(_pick(fake, _names2("past", "within")), "within")
    assert_equal(_pick(fake, _names2("within", "past")), "within")


# Behaviour: within the limit the fit still decides: of two workers within it,
# the fuller (the tighter fit) is taken, and the deciding rule is key 5.
# Catches: the fit ignored once both workers are within the limit.
def test_within_the_limit_the_fullest_host_is_still_packed() raises:
    var fake = _fake2(
        "full",
        _booked(45_000, 0).cpu_load_all(40_000),
        "light",
        _booked(20_000, 0).cpu_load_all(10_000),
    )
    assert_equal(_pick(fake, _names2("light", "full")), "full")
    assert_equal(_explained_worker(fake, _names2("light", "full")), "full")
    assert_true(_explained_by(fake, _names2("light", "full")) == DecidedBy.key(5))


# Behaviour: key 1 (overshoot of the capacity) is above the pack limit: a worker
# within the limit in bookings but over its capacity in predicted load loses to
# a worker past the limit with no overshoot.
# Catches: the pack limit placed before key 1.
def test_key_1_comes_before_the_pack_limit() raises:
    var fake = _fake2(
        "slack",
        _booked(10_000, 0).cpu_load_all(120_000),
        "none",
        _booked(95_000, 0),
    )
    assert_true(_key(fake, "slack").slack() > 0)
    assert_equal(_key(fake, "none").slack(), UInt128(0))
    assert_true(_key(fake, "slack").pack() == Pack.Within)
    assert_true(_key(fake, "none").pack() > Pack.Within)
    assert_equal(_explained_worker(fake, _names2("slack", "none")), "none")
    assert_true(_explained_by(fake, _names2("slack", "none")) == DecidedBy.key(1))


# Behaviour: key 2 (no room for a memory miss) is above the pack limit: a worker
# within the limit that has no room for the memory miss loses to a worker past
# the limit that has.
# Catches: the pack limit placed before key 2.
def test_key_2_comes_before_the_pack_limit() raises:
    var fake = _fake2(
        # 900k of 1M asked: with the 1.3 miss it does not fit.
        "unsafe",
        _booked(10_000, 0).mem_new_all(900_000),
        "safe",
        _booked(95_000, 0).mem_new_all(100_000),
    )
    assert_true(_key(fake, "unsafe").memory_unsafe())
    assert_false(_key(fake, "safe").memory_unsafe())
    assert_equal(_key(fake, "unsafe").slack(), UInt128(0))
    assert_equal(_key(fake, "safe").slack(), UInt128(0))
    assert_true(_key(fake, "unsafe").pack() == Pack.Within)
    assert_equal(_explained_worker(fake, _names2("unsafe", "safe")), "safe")
    assert_true(_explained_by(fake, _names2("unsafe", "safe")) == DecidedBy.key(2))


# Behaviour: the pack limit is above key 3: a distrusted worker (in fallback)
# within the limit beats a trusted worker past it.
# Catches: the pack limit placed after key 3.
def test_the_pack_limit_comes_before_key_3() raises:
    var distrusted = _booked(50_000, 0)
    distrusted.facts.fallback = True
    var fake = _fake2("distrusted", distrusted, "trusted", _booked(90_000, 0))
    assert_true(_key(fake, "distrusted").distrusted())
    assert_false(_key(fake, "trusted").distrusted())
    assert_equal(_pick(fake, _names2("trusted", "distrusted")), "distrusted")
    assert_equal(_explained_worker(fake, _names2("trusted", "distrusted")), "distrusted")
    assert_true(_explained_by(fake, _names2("trusted", "distrusted")) == DecidedBy.PackLimit)


# Behaviour: the rule that decided is the pack limit when one worker is within
# and the other past it, and when both are past it with different shares.
# Catches: the pack limit's decision reported as a key or a tie-break.
def test_the_pack_limit_is_reported_as_the_deciding_rule() raises:
    var fake = _fake3(
        "within",
        _booked(40_000, 0),
        "past_a",
        _booked(85_000, 0),
        "past_b",
        _booked(90_000, 0),
    )
    assert_equal(_explained_worker(fake, _names2("past_a", "within")), "within")
    assert_true(_explained_by(fake, _names2("past_a", "within")) == DecidedBy.PackLimit)
    assert_equal(_explained_worker(fake, _names2("past_b", "past_a")), "past_a")
    assert_true(_explained_by(fake, _names2("past_b", "past_a")) == DecidedBy.PackLimit)
    var a = _key(fake, "past_b")
    var b = _key(fake, "past_a")
    assert_true(a.decided_by(b) == DecidedBy.PackLimit)
    assert_true(b.decided_by(a) == DecidedBy.PackLimit)


# Behaviour: a choice between two workers past the limit with the same share is
# made by a tie-break and reported as one; with different shares it is not.
# Catches: equal past-limit shares treated as decided by the pack limit.
def test_equal_shares_past_the_limit_are_a_tie_break() raises:
    var tie = _fake2("a", _booked(90_000, 0), "b", _booked(90_000, 0))
    var candidates = _names2("a", "b")
    var scorer = Scorer.default()
    var choice = scorer.choose_among(tie.copy(), candidates)
    assert_true(Bool(choice))
    assert_true(choice.value().scored)
    assert_true(choice.value().tie_break)
    var by = _explained_by(tie, _names2("a", "b"))
    # Rust: matches!(by, DecidedBy::TieBreak(_)); kind 2 is a tie-break.
    assert_true(by._kind == 2)

    var apart = _fake2("a", _booked(90_000, 0), "b", _booked(91_000, 0))
    var scorer2 = Scorer.default()
    var other = scorer2.choose_among(apart.copy(), candidates)
    assert_true(Bool(other))
    assert_equal(other.value().worker.as_str(), "a")
    assert_false(other.value().tie_break)


# Behaviour: `with_pack_limit` sets the limit, brings one above 1.0x down to it,
# and `pack_limit_permille` reads it; the limit decides where a worker stands:
# 60% booked is within a limit of 600 and past one of 599, and the whole
# capacity is within 1000.
# Catches: a limit not set, not clamped to 1000, or compared off by one.
def test_with_pack_limit_sets_and_clamps() raises:
    var config = ScoreConfig.default()
    assert_equal(config.with_pack_limit(500).pack_limit_permille(), UInt32(500))
    assert_equal(config.with_pack_limit(0).pack_limit_permille(), UInt32(0))
    assert_equal(config.with_pack_limit(1000).pack_limit_permille(), UInt32(1000))
    assert_equal(config.with_pack_limit(1001).pack_limit_permille(), UInt32(1000))
    assert_equal(config.with_pack_limit(UInt32.MAX).pack_limit_permille(), UInt32(1000))

    var fake = _fake3(
        "sixty",
        _booked(60_000, 0),
        "whole",
        _booked(100_000, MEMORY),
        "over",
        _booked(100_001, 0),
    )
    assert_true(_pack_at(fake, 600, "sixty") == Pack.Within)
    assert_true(_pack_at(fake, 599, "sixty") == Pack.past(600_000))
    assert_true(_pack_at(fake, 1000, "whole") == Pack.Within)
    assert_true(_pack_at(fake, 1000, "over") == Pack.past(1_000_010))
    assert_true(_pack_at(fake, 5_000, "whole") == Pack.Within)
    assert_true(_pack_at(fake, 5_000, "over") == Pack.past(1_000_010))


# Behaviour: a config made by `ScoreConfig::new` and the default one both have
# the default pack limit, 500 permille (0.5x).
# Catches: `new` and `default` disagreeing on the pack limit.
def test_the_default_pack_limit_is_500_permille() raises:
    assert_equal(DEFAULT_PACK_LIMIT_PERMILLE, UInt32(500))
    assert_equal(ScoreConfig.default().pack_limit_permille(), UInt32(500))
    var made = ScoreConfig.new(1, 10_000, 250_000)
    assert_true(Bool(made))
    assert_equal(made.value().pack_limit_permille(), UInt32(500))
    assert_true(made.value() == ScoreConfig.default())


# Behaviour: `ScoreConfig::of` carries the placement setting
# `pack_limit_permille` and brings one above 1000 down to it.
# Catches: the load config's pack limit not carried, or carried unclamped.
def test_the_score_config_of_a_load_config_carries_the_pack_limit() raises:
    assert_equal(ScoreConfig.of(LoadConfig.default()).pack_limit_permille(), UInt32(500))
    var cfg = LoadConfig.default()
    cfg.pack_limit_permille = 650
    assert_equal(ScoreConfig.of(cfg).pack_limit_permille(), UInt32(650))
    cfg.pack_limit_permille = 0
    assert_equal(ScoreConfig.of(cfg).pack_limit_permille(), UInt32(0))
    cfg.pack_limit_permille = 5_000
    assert_equal(ScoreConfig.of(cfg).pack_limit_permille(), UInt32(1000))


# Behaviour: the pack comparison orders within before every past, and past by
# share.
# Catches: past ordered before within, or past shares ordered backwards.
def test_within_orders_before_past_and_past_by_share() raises:
    assert_true(Pack.Within < Pack.past(0))
    assert_true(Pack.past(800_010) < Pack.past(900_000))


# Behaviour: a share too large for parts per million in 64 bits (a worker of one
# millicore booked to the largest count) is capped at the largest value, still
# past the limit and after every smaller share.
# Catches: the share wrapping around to a small value instead of capping.
def test_a_share_beyond_64_bits_is_capped() raises:
    assert_true(_pack_of(_sized(1, MEMORY, UInt64.MAX, 0)) == Pack.past(UInt64.MAX))
    assert_true(Pack.past(900_000) < Pack.past(UInt64.MAX))


def main() raises:
    test_exactly_at_the_limit_is_within_and_one_millicore_over_is_past()
    test_memory_is_the_binding_share_when_it_is_the_larger()
    test_a_resource_of_capacity_zero_has_share_zero()
    test_the_share_is_rounded_up()
    test_past_the_limit_the_least_full_host_comes_first()
    test_within_the_limit_beats_past_it_even_when_the_fit_is_worse()
    test_within_the_limit_the_fullest_host_is_still_packed()
    test_key_1_comes_before_the_pack_limit()
    test_key_2_comes_before_the_pack_limit()
    test_the_pack_limit_comes_before_key_3()
    test_the_pack_limit_is_reported_as_the_deciding_rule()
    test_equal_shares_past_the_limit_are_a_tie_break()
    test_with_pack_limit_sets_and_clamps()
    test_the_default_pack_limit_is_500_permille()
    test_the_score_config_of_a_load_config_carries_the_pack_limit()
    test_within_orders_before_past_and_past_by_share()
    test_a_share_beyond_64_bits_is_capped()
    print("test_score_pack: PASS")
