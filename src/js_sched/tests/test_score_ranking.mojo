# =============================================================================
# test_score_ranking.mojo: how the score ranks the candidates the predicate
# passed: the memory miss, distrust, concentration, the tie-breaks, the hash,
# the number of evaluations, extreme figures, the choice over random worker
# sets, the score flags and how a choice says it was decided.
#
# Ports, under their Rust names, these tests of
# crates/js-sched/src/load/tests.rs:
# `a_host_that_cannot_take_a_memory_miss_loses_to_a_looser_one_that_can`,
# `cpu_slack_outranks_the_memory_miss`,
# `a_distrusted_host_loses_to_a_trusted_one_with_a_worse_fit`,
# `distrust_outranks_concentration`,
# `concentration_is_a_share_of_the_cpu_capacity_strictly_exceeded`,
# `when_every_host_is_concentrated_the_fit_decides`,
# `concentration_outranks_the_fit`,
# `ties_go_to_the_host_with_fewer_uncovered_leases`, `then_to_the_larger_host`,
# `then_to_the_larger_headroom_over_the_next_five_minutes`,
# `the_last_tie_break_is_the_hash_of_lease_and_worker_not_the_order`,
# `the_hash_is_fnv1a_over_length_prefixed_lease_and_worker`,
# `one_candidate_is_taken_without_scoring_and_none_gives_none`,
# `evaluations_are_64_per_scored_worker_per_request`,
# `extreme_values_neither_overflow_nor_divide_by_zero`,
# `the_choice_is_always_an_admitted_candidate_and_does_not_depend_on_their_order`
# (the same xorshift generator, seed and draw order, so the same worker sets),
# `the_score_flags_default_and_stay_in_range` and
# `a_chosen_worker_says_how_it_was_decided`. No other tests are added.
#
# Catches: a key out of order (the memory miss before CPU slack, distrust
# after concentration, concentration after the fit); a concentration test that
# is not strict or not a share of the CPU capacity; a tie-break out of order,
# or the candidate order deciding a tie; a hash that is not length-prefixed
# FNV-1a of the `term-seq` text; scoring a lone candidate or miscounting the
# evaluations; an overflow or a division by zero at extreme figures; a choice
# that is not an offered candidate, depends on the order of the candidates or
# passes over a host inside 100%; score flags out of range; a choice that
# misreports how it was decided.
# =============================================================================

from std.os import abort
from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.load import Charge, SLOTS
from js_sched.score import (
    HostFacts,
    LeaseFacts,
    PredictedLoad,
    ScoreConfig,
    fnv1a,
    residual,
    tie_hash,
)
from js_sched.scorer import Scorer
from js_types.sched import LeaseId, WorkerId

comptime BIG_MEMORY: UInt64 = 1 << 40


def _worker(name: String) -> WorkerId:
    return WorkerId.new(name)


def _names(list: List[String]) -> List[WorkerId]:
    var out = List[WorkerId]()
    for i in range(len(list)):
        out.append(WorkerId.new(list[i]))
    return out^


def _l1(a: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    return out^


def _l2(a: String, b: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    out.append(b)
    return out^


def _l3(a: String, b: String, c: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    out.append(b)
    out.append(c)
    return out^


struct _Host(Copyable, Movable):
    var facts: HostFacts
    var loads: List[Charge]
    var news: List[Charge]

    def __init__(out self, facts: HostFacts, var loads: List[Charge], var news: List[Charge]):
        self.facts = facts
        self.loads = loads^
        self.news = news^

    @staticmethod
    def empty(cpu: UInt64, memory: UInt64) -> Self:
        """A worker of `cpu` millicores and `memory` bytes, carrying and asked
        for nothing."""
        var loads = List[Charge]()
        var news = List[Charge]()
        for _ in range(SLOTS):
            loads.append(Charge.default())
            news.append(Charge.default())
        var facts = HostFacts(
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
        return Self(facts, loads^, news^)

    def cpu_load_all(self, v: UInt64) -> Self:
        var out = self.copy()
        for s in range(SLOTS):
            out.loads[s].cpu_millis = v
        return out^

    def cpu_load_at(self, slot: Int, v: UInt64) -> Self:
        var out = self.copy()
        out.loads[slot].cpu_millis = v
        return out^

    def cpu_new_all(self, v: UInt64) -> Self:
        var out = self.copy()
        for s in range(SLOTS):
            out.news[s].cpu_millis = v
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

    def life(self, minutes: UInt8) -> Self:
        var out = self.copy()
        out.facts.fit_minutes = minutes
        return out^


struct _Fake(PredictedLoad, Copyable, Movable):
    var facts_lease: LeaseFacts
    var names: List[String]
    var hosts: List[_Host]

    def __init__(out self, var names: List[String], var hosts: List[_Host]):
        self.facts_lease = LeaseFacts(lease=LeaseId.new(1, 2), cold=False, retry=False)
        self.names = names^
        self.hosts = hosts^

    def _find(self, worker: WorkerId) -> Int:
        for i in range(len(self.names)):
            if self.names[i] == worker.as_str():
                return i
        abort("_Fake: no host for the worker")

    def lease(self) -> LeaseFacts:
        return self.facts_lease

    def load(self, worker: WorkerId, slot: Int) -> Charge:
        return self.hosts[self._find(worker)].loads[slot]

    def charge(self, worker: WorkerId, slot: Int) -> Charge:
        return self.hosts[self._find(worker)].news[slot]

    def host(self, worker: WorkerId) -> HostFacts:
        return self.hosts[self._find(worker)].facts


def _fake1(an: String, a: _Host) -> _Fake:
    var hosts = List[_Host]()
    hosts.append(a.copy())
    return _Fake(_l1(an), hosts^)


def _fake2(an: String, a: _Host, bn: String, b: _Host) -> _Fake:
    var hosts = List[_Host]()
    hosts.append(a.copy())
    hosts.append(b.copy())
    return _Fake(_l2(an, bn), hosts^)


def _fake3(an: String, a: _Host, bn: String, b: _Host, cn: String, c: _Host) -> _Fake:
    var hosts = List[_Host]()
    hosts.append(a.copy())
    hosts.append(b.copy())
    hosts.append(c.copy())
    return _Fake(_l3(an, bn, cn), hosts^)


def _key_slack(fake: _Fake, name: String) -> UInt128:
    var scorer = Scorer.default()
    return scorer.key(fake, _worker(name)).slack()


def _distrusted(fake: _Fake, name: String) -> Bool:
    var scorer = Scorer.default()
    return scorer.key(fake, _worker(name)).distrusted()


def _concentrated(fake: _Fake, name: String) -> Bool:
    var scorer = Scorer.default()
    return scorer.key(fake, _worker(name)).concentrated()


def _fit(fake: _Fake, name: String) -> UInt128:
    var scorer = Scorer.default()
    return scorer.key(fake, _worker(name)).fit()


def _memory_unsafe(fake: _Fake, name: String) -> Bool:
    var scorer = Scorer.default()
    return scorer.key(fake, _worker(name)).memory_unsafe()


def _pick(fake: _Fake, order: List[String]) raises -> String:
    var candidates = _names(order)
    var scorer = Scorer.default()
    var chosen = scorer.choose(fake, candidates)
    assert_true(Bool(chosen))
    return chosen.value().as_str()


def _by_hash(fake: _Fake, a: String, b: String) raises -> String:
    var lid = fake.facts_lease.lease
    var ha = tie_hash(lid, _worker(a))
    var hb = tie_hash(lid, _worker(b))
    assert_true(ha != hb)
    if ha < hb:
        return a
    return b


# Equal on keys 1 to 5, hosts differ in one thing.
def _twin() -> _Host:
    return _Host.empty(100_000, BIG_MEMORY).cpu_load_all(20_000)


def _unsafe_vs_better_fit(unsafe_load: UInt64) raises -> String:
    # U is fuller in CPU (a tighter fit) and holds `unsafe_load` bytes of
    # 1,000; S is empty.
    var u = _Host.empty(100_000, 1_000).cpu_load_all(80_000).mem_load_all(unsafe_load)
    u = u.cpu_new_all(10_000).mem_new_all(600)
    var s = _Host.empty(100_000, 1_000).cpu_new_all(10_000).mem_new_all(600)
    var fake = _fake2("u", u, "s", s)
    return _pick(fake, _l2("u", "s"))


# Catches: the memory miss ignored, so a host that cannot take it wins on its
# tighter fit; or the miss test too strict, so a safe tighter host loses.
def test_a_host_that_cannot_take_a_memory_miss_loses_to_a_looser_one_that_can() raises:
    # 250 + ceil(1.3 * 600) = 1030 > 1000.
    assert_equal(_unsafe_vs_better_fit(250), "s")
    # 200 + 780 = 980: safe, so the tighter fit wins.
    assert_equal(_unsafe_vs_better_fit(200), "u")


struct _Outcome(Copyable, Movable):
    var picked: String
    var inside_unsafe: Bool
    var order_free: Bool

    def __init__(out self, picked: String, inside_unsafe: Bool, order_free: Bool):
        self.picked = picked
        self.inside_unsafe = inside_unsafe
        self.order_free = order_free


def _slack_vs_memory(other_memory: UInt64) raises -> _Outcome:
    """`over` is 5% above its CPU capacity at minute 0 (CPU slack, memory
    safe); the other is inside 100% and holds `other_memory` of 1,000 bytes.
    The lease asks 10,000 millicores and 600 bytes, so a memory miss needs 780
    bytes of room."""
    var over = _Host.empty(100_000, 1_000).cpu_load_at(0, 95_000).cpu_new_all(10_000).mem_new_all(600)
    var inside = _Host.empty(100_000, 1_000).cpu_load_all(50_000).mem_load_all(other_memory)
    inside = inside.cpu_new_all(10_000).mem_new_all(600)
    var fake = _fake2("over", over, "inside", inside)
    assert_true(_key_slack(fake, "over") > UInt128(0))
    assert_false(_memory_unsafe(fake, "over"))
    assert_equal(_key_slack(fake, "inside"), UInt128(0))
    var first = _pick(fake, _l2("over", "inside"))
    var second = _pick(fake, _l2("inside", "over"))
    return _Outcome(first, _memory_unsafe(fake, "inside"), second == first)


# Catches: the memory miss (key 2) placed before CPU slack (key 1).
def test_cpu_slack_outranks_the_memory_miss() raises:
    # The host inside 100% cannot take the miss (250 + 780 > 1,000) and the
    # host with CPU slack can: slack is key 1 and the miss key 2, so the host
    # inside 100% wins.
    var a = _slack_vs_memory(250)
    assert_equal(a.picked, "inside")
    assert_true(a.inside_unsafe)
    assert_true(a.order_free)
    # Control: with room for the miss on both, slack alone decides the same
    # way.
    var b = _slack_vs_memory(200)
    assert_equal(b.picked, "inside")
    assert_false(b.inside_unsafe)
    assert_true(b.order_free)


# Catches: a fallback or lying host treated as trusted, or distrust (key 3)
# ranked below the fit.
def test_a_distrusted_host_loses_to_a_trusted_one_with_a_worse_fit() raises:
    var fb = _Host.empty(100_000, BIG_MEMORY).cpu_load_all(80_000)
    fb.facts.fallback = True
    var lying = _Host.empty(100_000, BIG_MEMORY).cpu_load_all(80_000)
    lying.facts.measured_above_predicted = True
    var trusted = _Host.empty(100_000, BIG_MEMORY)
    var fake = _fake3("fallback", fb, "lying", lying, "trusted", trusted)
    assert_true(_distrusted(fake, "fallback"))
    assert_true(_distrusted(fake, "lying"))
    assert_false(_distrusted(fake, "trusted"))
    assert_equal(_pick(fake, _l3("fallback", "lying", "trusted")), "trusted")


# Catches: concentration (key 4) ranked before distrust (key 3).
def test_distrust_outranks_concentration() raises:
    var distrusted = _Host.empty(100_000, BIG_MEMORY)
    distrusted.facts.fallback = True
    var concentrated = _Host.empty(100_000, BIG_MEMORY)
    concentrated.facts.same_key_millis = 60_000
    var fake = _fake2("d", distrusted, "c", concentrated)
    assert_equal(_pick(fake, _l2("d", "c")), "c")


def _concentrated_with(same: UInt64, new: UInt64) -> Bool:
    var h = _Host.empty(100_000, BIG_MEMORY)
    h.facts.same_key_millis = same
    h.facts.new_key_millis = new
    return _concentrated(_fake1("h", h), "h")


# Catches: a concentration test that is not strict, or that does not add the
# new lease's own cost, or is not a share of the CPU capacity.
def test_concentration_is_a_share_of_the_cpu_capacity_strictly_exceeded() raises:
    # 25% of 100 cores is 25,000 millicores.
    assert_false(_concentrated_with(15_000, 10_000))
    assert_true(_concentrated_with(15_000, 10_001))
    assert_false(_concentrated_with(0, 0))


# Catches: concentration disabling the fit when every host has it.
def test_when_every_host_is_concentrated_the_fit_decides() raises:
    var loose = _Host.empty(100_000, BIG_MEMORY).cpu_load_all(10_000)
    loose.facts.same_key_millis = 90_000
    var tight = _Host.empty(100_000, BIG_MEMORY).cpu_load_all(50_000)
    tight.facts.same_key_millis = 90_000
    var fake = _fake2("loose", loose, "tight", tight)
    assert_true(_concentrated(fake, "loose"))
    assert_true(_concentrated(fake, "tight"))
    assert_equal(_pick(fake, _l2("loose", "tight")), "tight")


# Catches: the fit (key 5) ranked before concentration (key 4).
def test_concentration_outranks_the_fit() raises:
    var concentrated = _Host.empty(100_000, BIG_MEMORY).cpu_load_all(50_000)
    concentrated.facts.same_key_millis = 80_000
    var spread = _Host.empty(100_000, BIG_MEMORY)
    var fake = _fake2("c", concentrated, "s", spread)
    assert_equal(_pick(fake, _l2("c", "s")), "s")


# Catches: the uncovered-lease tie-break missing, reversed, or dependent on the
# order of the candidates.
def test_ties_go_to_the_host_with_fewer_uncovered_leases() raises:
    var a = _twin()
    a.facts.uncovered_leases = 3
    var b = _twin()
    var fake = _fake2("a", a, "b", b)
    assert_equal(_pick(fake, _l2("a", "b")), "b")
    assert_equal(_pick(fake, _l2("b", "a")), "b")


# Catches: the larger-capacity tie-break missing or reversed.
def test_then_to_the_larger_host() raises:
    # The same fractions on a twice larger host: the keys before the
    # tie-breaks are equal.
    var small = _Host.empty(100_000, BIG_MEMORY).cpu_load_all(20_000).cpu_new_all(10_000)
    var large = _Host.empty(200_000, BIG_MEMORY).cpu_load_all(40_000).cpu_new_all(20_000)
    var fake = _fake2("small", small, "large", large)
    assert_true(_key_slack(fake, "small") == _key_slack(fake, "large"))
    assert_true(_fit(fake, "small") == _fit(fake, "large"))
    assert_equal(_pick(fake, _l2("small", "large")), "large")


# Catches: the headroom tie-break reading a slot outside the next five
# minutes, or missing one inside them.
def test_then_to_the_larger_headroom_over_the_next_five_minutes() raises:
    # Only minute 3 differs and is within the five; life 1 keeps it out of the
    # fit.
    var a = _twin().cpu_load_at(3, 30_000)
    var fake = _fake2("a", a, "b", _twin())
    assert_equal(_pick(fake, _l2("a", "b")), "b")
    # Minute 5 is not within the five: the hash decides.
    var a2 = _twin().cpu_load_at(5, 30_000)
    var fake2 = _fake2("a", a2, "b", _twin())
    assert_equal(_pick(fake2, _l2("a", "b")), _by_hash(fake2, "a", "b"))


# Catches: the last tie-break following the order of the candidates, or
# choosing the same host for every lease.
def test_the_last_tie_break_is_the_hash_of_lease_and_worker_not_the_order() raises:
    var fake = _fake2("a", _twin(), "b", _twin())
    var won_a = False
    var won_b = False
    for seq in range(32):
        fake.facts_lease.lease = LeaseId.new(1, UInt64(seq))
        var w = _pick(fake, _l2("a", "b"))
        assert_equal(w, _pick(fake, _l2("b", "a")))
        assert_equal(w, _by_hash(fake, "a", "b"))
        if w == "a":
            won_a = True
        else:
            won_b = True
    # Equal scores spread by lease: both hosts win some.
    assert_true(won_a and won_b)


# Pinned vectors: 64-bit FNV-1a over `len as u32 LE, bytes` for the lease text,
# then the worker name.
# Catches: a hash without the length prefix, with the wrong byte order, offset
# basis or prime, or over the lease text `1.2` instead of `1-2`.
def test_the_hash_is_fnv1a_over_length_prefixed_lease_and_worker() raises:
    var want1: UInt64 = 0x922EFE9B031DCE50
    var want2: UInt64 = 0x6F7C37FE7F9F3B56
    var want3: UInt64 = 0xA49DB729A8992B5A
    var want4: UInt64 = 0xA8C7F832281A39C5
    assert_equal(fnv1a(_l2("1-2", "w1")), want1)
    assert_equal(fnv1a(_l2("ab", "c")), want2)
    assert_equal(fnv1a(_l2("a", "bc")), want3)
    assert_equal(fnv1a(_l2("", "")), want4)
    assert_equal(tie_hash(LeaseId.new(1, 2), _worker("w1")), want1)


# Catches: scoring a lone candidate, answering a candidate for none, or
# counting evaluations that were not made.
def test_one_candidate_is_taken_without_scoring_and_none_gives_none() raises:
    var fake = _fake2("a", _twin(), "b", _twin())
    var scorer = Scorer.default()
    var one = scorer.choose(fake, _names(_l1("b")))
    assert_true(Bool(one))
    assert_true(one.value() == _worker("b"))
    var none = scorer.choose(fake, List[WorkerId]())
    assert_false(Bool(none))
    assert_equal(scorer.evaluations(), UInt64(0))


# Catches: a miscount of the evaluations per scored worker, or a worker left
# out of the candidates being evaluated.
def test_evaluations_are_64_per_scored_worker_per_request() raises:
    var h = _Host.empty(100_000, BIG_MEMORY)
    var fake = _fake3("a", h, "b", h, "c", h)
    var scorer = Scorer.default()
    var every = _names(_l3("a", "b", "c"))
    _ = scorer.choose(fake, every)
    assert_equal(scorer.evaluations(), UInt64(3 * 64))
    # A worker the caller left out is never evaluated.
    _ = scorer.choose(fake, _names(_l2("a", "b")))
    assert_equal(scorer.evaluations(), UInt64(3 * 64 + 2 * 64))
    # One left: nothing is scored.
    _ = scorer.choose(fake, _names(_l1("a")))
    assert_equal(scorer.evaluations(), UInt64(5 * 64))


# Catches: an overflow in the residuals or the key at the largest figures, or a
# division by a capacity of 0.
def test_extreme_values_neither_overflow_nor_divide_by_zero() raises:
    var r1 = residual(0, 5, 5)
    assert_equal(r1[0], UInt128(0))
    assert_equal(r1[1], UInt128(9 * 1_000_000))
    var r2 = residual(0, 0, 0)
    assert_equal(r2[0], UInt128(1_000_000))
    assert_equal(r2[1], UInt128(0))
    var r3 = residual(1, UInt64.MAX, UInt64.MAX)
    assert_equal(r3[0], UInt128(0))
    assert_equal(r3[1], (UInt128(2) * UInt128(UInt64.MAX) - UInt128(1)) * UInt128(1_000_000))

    var huge = _Host.empty(UInt64.MAX, UInt64.MAX).cpu_load_all(UInt64.MAX).cpu_new_all(UInt64.MAX)
    huge = huge.mem_load_all(UInt64.MAX).mem_new_all(UInt64.MAX).life(255)
    huge.facts.same_key_millis = UInt64.MAX
    huge.facts.new_key_millis = UInt64.MAX
    var zero = _Host.empty(0, 0).cpu_load_all(UInt64.MAX).mem_new_all(UInt64.MAX)
    var fake = _fake2("huge", huge, "zero", zero)
    assert_true(_key_slack(fake, "huge") > UInt128(0))
    assert_true(_key_slack(fake, "zero") > UInt128(0))
    assert_true(_memory_unsafe(fake, "huge"))
    assert_true(_memory_unsafe(fake, "zero"))
    assert_true(_concentrated(fake, "huge"))


struct _Rng:
    """A small deterministic generator (xorshift64)."""

    var state: UInt64

    def __init__(out self, state: UInt64):
        self.state = state

    def next(mut self) -> UInt64:
        self.state ^= self.state << UInt64(13)
        self.state ^= self.state >> UInt64(7)
        self.state ^= self.state << UInt64(17)
        return self.state

    def below(mut self, n: UInt64) -> UInt64:
        return self.next() % n


def _random_host(mut rng: _Rng) -> _Host:
    """A random worker: a capacity, a load curve of a few levels and a lease
    charge that is a flat quiet level with one busy stretch."""
    var caps = List[UInt64]()
    caps.append(16_000)
    caps.append(88_000)
    caps.append(32_000)
    var cpu = caps[Int(rng.below(3))]
    var mem = cpu << UInt64(20)
    var levels = List[UInt64]()
    for _ in range(4):
        levels.append(rng.below(105) * cpu // 100)
    var edge = Int(rng.below(UInt64(SLOTS)))
    var quiet = rng.below(30) * cpu // 100
    var busy = rng.below(60) * cpu // 100
    var from_slot = Int(rng.below(20))
    var to_slot = Int(rng.below(20)) + 20
    var h = _Host.empty(cpu, mem)
    for s in range(SLOTS):
        var idx = 0
        if s > edge:
            idx += 1
        if s > 10:
            idx += 2
        h.loads[s].cpu_millis = levels[idx]
        if s >= from_slot and s < to_slot:
            h.news[s].cpu_millis = busy
        else:
            h.news[s].cpu_millis = quiet
    h.facts.fit_minutes = UInt8(1 + rng.below(30))
    for s in range(SLOTS):
        h.loads[s].memory_bytes = h.loads[s].cpu_millis << UInt64(20)
        h.news[s].memory_bytes = h.news[s].cpu_millis << UInt64(20)
    h.facts.uncovered_leases = UInt32(rng.below(4))
    h.facts.fallback = rng.below(5) == 0
    return h^


def _admitted(h: _Host) -> Bool:
    """The predicate stand-in: every slot within 110% of both capacities."""
    for s in range(SLOTS):
        var c = UInt128(h.loads[s].cpu_millis) + UInt128(h.news[s].cpu_millis)
        var m = UInt128(h.loads[s].memory_bytes) + UInt128(h.news[s].memory_bytes)
        if not (c * 10 <= UInt128(h.facts.cpu_capacity_millis) * 11):
            return False
        if not (m <= UInt128(h.facts.memory_capacity_bytes) * 11 // 10):
            return False
    return True


def _contains(list: List[WorkerId], w: WorkerId) -> Bool:
    for i in range(len(list)):
        if list[i] == w:
            return True
    return False


# Catches: a choice that is not one of the offered candidates, that changes
# with the order of the candidates or with a second call, or that passes over a
# host inside 100% for one needing the overshoot zone; and a generator that no
# longer covers the cases.
def test_the_choice_is_always_an_admitted_candidate_and_does_not_depend_on_their_order() raises:
    var rng = _Rng(0x9E3779B97F4A7C15)
    var checked = 0
    var empty = 0
    var inside = 0
    var forced = 0
    for rnd in range(300):
        var count = 2 + Int(rng.below(7))
        var all_names = List[String]()
        var all_hosts = List[_Host]()
        for i in range(count):
            all_names.append(String("w", i))
            all_hosts.append(_random_host(rng))
        var fake = _Fake(all_names.copy(), all_hosts.copy())
        fake.facts_lease.lease = LeaseId.new(1, UInt64(rnd))
        fake.facts_lease.cold = rnd % 2 == 0
        var ok = List[WorkerId]()
        for i in range(count):
            if _admitted(all_hosts[i]):
                ok.append(_worker(all_names[i]))
        if len(ok) == 0:
            empty += 1
            continue
        checked += 1
        var scorer = Scorer.default()
        var chosen = scorer.choose(fake, ok)
        assert_true(Bool(chosen))
        var first = chosen.value().copy()
        assert_true(_contains(ok, first))

        # Same input, same choice; any order of the candidates, same choice.
        var again = scorer.choose(fake, ok)
        assert_true(Bool(again))
        assert_true(again.value() == first)
        var shuffled = List[WorkerId]()
        for i in range(len(ok)):
            shuffled.append(ok[i].copy())
        for _ in range(4):
            var n = len(shuffled)
            for i in range(n - 1, 0, -1):
                var j = Int(rng.below(UInt64(i) + 1))
                var tmp = shuffled[i].copy()
                shuffled[i] = shuffled[j].copy()
                shuffled[j] = tmp^
            var got = scorer.choose(fake, shuffled)
            assert_true(Bool(got))
            assert_true(got.value() == first)

        # A host that fits inside 100% at every slot (within the tolerance) is
        # never passed over for one that needs the overshoot zone.
        var any_inside = False
        for i in range(len(ok)):
            var fresh_scorer = Scorer.default()
            if fresh_scorer.key(fake, ok[i]).slack() == UInt128(0):
                any_inside = True
        if any_inside:
            inside += 1
            var check_scorer = Scorer.default()
            assert_equal(check_scorer.key(fake, first).slack(), UInt128(0))
        else:
            forced += 1
    assert_true(checked > 100)
    assert_true(empty > 0 and inside > 0 and forced > 0)


# Catches: defaults that drifted from the Rust ones, or a flag not brought into
# its range (balance above 4, key share above 100%).
def test_the_score_flags_default_and_stay_in_range() raises:
    var cfg = LoadConfig()
    assert_equal(cfg.score_balance, UInt32(1))
    assert_equal(cfg.score_slack_tol_ppm, UInt64(10_000))
    assert_equal(cfg.key_share_percent, UInt32(25))
    assert_true(ScoreConfig.of(cfg) == ScoreConfig.default())
    var wild = cfg
    wild.score_balance = 99
    wild.key_share_percent = 500
    assert_true(ScoreConfig.of(wild) == ScoreConfig.new(4, 10_000, 1_000_000).value())


# Catches: a choice that misreports whether it was scored, concentrated,
# distrusted, on slack, or decided by a tie-break.
def test_a_chosen_worker_says_how_it_was_decided() raises:
    # `a` fits better but is concentrated; `b` is empty. The concentrated key
    # decides for b.
    var a = _Host.empty(100_000, BIG_MEMORY).cpu_load_all(50_000).cpu_new_all(10_000)
    a.facts.same_key_millis = 20_000
    a.facts.new_key_millis = 10_000
    var b = _Host.empty(100_000, BIG_MEMORY).cpu_new_all(10_000)
    var fake = _fake2("a", a, "b", b)
    var scorer = Scorer.default()
    var res = scorer.choose_among(fake, _names(_l2("a", "b")))
    assert_true(Bool(res))
    var choice = res.take()
    assert_true(choice.worker == _worker("b"))
    assert_true(choice.scored)
    assert_false(choice.concentrated)
    assert_false(choice.distrusted)
    assert_false(choice.slack_used)
    assert_false(choice.tie_break)

    # Identical hosts: the tie-break decides.
    var fake2 = _fake2("x", _twin(), "y", _twin())
    var scorer2 = Scorer.default()
    var res2 = scorer2.choose_among(fake2, _names(_l2("x", "y")))
    assert_true(Bool(res2))
    assert_true(res2.value().tie_break)

    # One candidate: taken, not scored.
    var scorer3 = Scorer.default()
    var res3 = scorer3.choose_among(fake2, _names(_l1("x")))
    assert_true(Bool(res3))
    assert_false(res3.value().scored)


def main() raises:
    test_a_host_that_cannot_take_a_memory_miss_loses_to_a_looser_one_that_can()
    test_cpu_slack_outranks_the_memory_miss()
    test_a_distrusted_host_loses_to_a_trusted_one_with_a_worse_fit()
    test_distrust_outranks_concentration()
    test_concentration_is_a_share_of_the_cpu_capacity_strictly_exceeded()
    test_when_every_host_is_concentrated_the_fit_decides()
    test_concentration_outranks_the_fit()
    test_ties_go_to_the_host_with_fewer_uncovered_leases()
    test_then_to_the_larger_host()
    test_then_to_the_larger_headroom_over_the_next_five_minutes()
    test_the_last_tie_break_is_the_hash_of_lease_and_worker_not_the_order()
    test_the_hash_is_fnv1a_over_length_prefixed_lease_and_worker()
    test_one_candidate_is_taken_without_scoring_and_none_gives_none()
    test_evaluations_are_64_per_scored_worker_per_request()
    test_extreme_values_neither_overflow_nor_divide_by_zero()
    test_the_choice_is_always_an_admitted_candidate_and_does_not_depend_on_their_order()
    test_the_score_flags_default_and_stay_in_range()
    test_a_chosen_worker_says_how_it_was_decided()
    print("test_score_ranking: PASS")
