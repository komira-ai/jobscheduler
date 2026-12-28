# =============================================================================
# test_score_explained.mojo: the fit shapes of the score and the rule that
# decided a choice.
#
# Ports the nine tests of crates/js-sched/src/load/tests/explained.rs under
# their Rust names: `the_squared_and_the_linear_fit_choose_differently_on_a_fixed_case`,
# `the_fit_shape_changes_only_key_5`,
# `the_flat_fit_charges_the_mean_over_the_lease_s_minutes_to_every_slot`,
# `a_flat_charged_lease_fits_the_same_in_every_shape`,
# `choose_explained_names_the_key_that_decided`,
# `choose_explained_names_the_tie_break_that_decided`,
# `choose_explained_says_only_for_one_candidate_and_none_for_none`,
# `choose_and_choose_explained_choose_the_same_worker` and
# `choose_explained_compares_the_winner_with_the_best_of_the_others`.
# No other tests are added. The helpers of crates/js-sched/src/load/tests.rs the
# tests use (Host, Fake, pick, key, at_slot, twins, by_hash, Rng, random_host)
# are written here with a leading underscore: the Rng and random_host draw the
# same figures from the same seeds in the same order. The Rust test that sorts
# the keys finds the smallest and the second smallest key in a loop instead.
#
# Catches: a fit shape that changes a key other than key 5, or the number of
# evaluations; a squared fit that is not the default; a flat fit that does not
# charge the mean over the lease's minutes to every slot (of the load or of the
# new lease's charge) or that differs from the squared fit for a one-minute
# lease; a choose_explained that names the wrong key or tie-break, or answers
# for one candidate or none wrongly, or chooses another worker than choose, or
# compares the winner with anything but the best of the others.
# =============================================================================

from std.os import abort
from std.testing import assert_equal, assert_false, assert_true

from js_sched.load import Charge, SLOTS
from js_sched.score import (
    DecidedBy,
    FitShape,
    HostFacts,
    LeaseFacts,
    PredictedLoad,
    ScoreConfig,
    ScoreKey,
    tie_hash,
)
from js_sched.scorer import Scorer
from js_types.sched import LeaseId, WorkerId

comptime BIG_MEMORY: UInt64 = 1 << 40


@fieldwise_init
struct _Host(Copyable, Movable):
    """The `Host` of the Rust tests: the scalars of a worker and its load and
    new-lease charge at every slot."""

    var facts: HostFacts
    var load: List[Charge]
    var new: List[Charge]

    @staticmethod
    def empty(cpu: UInt64, memory: UInt64) -> Self:
        """A worker of `cpu` millicores and `memory` bytes, carrying and asked
        for nothing."""
        var load = List[Charge]()
        var new = List[Charge]()
        for _ in range(SLOTS):
            load.append(Charge.default())
            new.append(Charge.default())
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
            load=load^,
            new=new^,
        )

    def _set(mut self, field: Int, slot: Int, v: UInt64):
        if field == 0:
            self.load[slot].cpu_millis = v
        elif field == 1:
            self.new[slot].cpu_millis = v
        elif field == 2:
            self.load[slot].memory_bytes = v
        else:
            self.new[slot].memory_bytes = v

    def _all(mut self, field: Int, v: UInt64):
        for s in range(SLOTS):
            self._set(field, s, v)

    def _with(self, field: Int, slot: Int, v: UInt64, other: UInt64) -> Self:
        """`v` at `slot` and `other` at every other slot."""
        var out = self.copy()
        out._all(field, other)
        out._set(field, slot, v)
        return out^

    def _split(self, field: Int, below: Int, lo: UInt64, hi: UInt64) -> Self:
        """`lo` at the slots under `below`, `hi` from it on."""
        var out = self.copy()
        for s in range(SLOTS):
            if s < below:
                out._set(field, s, lo)
            else:
                out._set(field, s, hi)
        return out^

    def _two(self, field: Int, first: UInt64, second: UInt64) -> Self:
        """`first` at slot 0, `second` at slot 1, 0 after."""
        var out = self._with(field, 0, first, 0)
        out._set(field, 1, second)
        return out^

    def cpu_load_all(self, v: UInt64) -> Self:
        var out = self.copy()
        out._all(0, v)
        return out^

    def cpu_load_at(self, slot: Int, v: UInt64) -> Self:
        return self._with(0, slot, v, 0)

    def cpu_load_with(self, slot: Int, v: UInt64, other: UInt64) -> Self:
        return self._with(0, slot, v, other)

    def cpu_load_split(self, below: Int, lo: UInt64, hi: UInt64) -> Self:
        return self._split(0, below, lo, hi)

    def cpu_load_two(self, first: UInt64, second: UInt64) -> Self:
        return self._two(0, first, second)

    def cpu_new_all(self, v: UInt64) -> Self:
        var out = self.copy()
        out._all(1, v)
        return out^

    def cpu_new_two(self, first: UInt64, second: UInt64) -> Self:
        return self._two(1, first, second)

    def mem_load_all(self, v: UInt64) -> Self:
        var out = self.copy()
        out._all(2, v)
        return out^

    def mem_load_at(self, slot: Int, v: UInt64) -> Self:
        return self._with(2, slot, v, 0)

    def mem_new_all(self, v: UInt64) -> Self:
        var out = self.copy()
        out._all(3, v)
        return out^

    def life(self, minutes: UInt8) -> Self:
        var out = self.copy()
        out.facts.fit_minutes = minutes
        return out^


struct _Fake(PredictedLoad, Copyable, Movable):
    """The `Fake` of the Rust tests: hosts by worker name."""

    var facts_lease: LeaseFacts
    var names: List[String]
    var hosts: List[_Host]

    def __init__(out self):
        self.facts_lease = LeaseFacts(lease=LeaseId.new(1, 2), cold=False, retry=False)
        self.names = List[String]()
        self.hosts = List[_Host]()

    def add(mut self, name: String, var host: _Host):
        self.names.append(name.copy())
        self.hosts.append(host^)

    def _at(self, worker: WorkerId) -> Int:
        var name = worker.as_str()
        for i in range(len(self.names)):
            if self.names[i] == name:
                return i
        abort(String("_Fake: no host for the worker ") + name)

    def lease(self) -> LeaseFacts:
        return self.facts_lease

    def load(self, worker: WorkerId, slot: Int) -> Charge:
        return self.hosts[self._at(worker)].load[slot]

    def charge(self, worker: WorkerId, slot: Int) -> Charge:
        return self.hosts[self._at(worker)].new[slot]

    def host(self, worker: WorkerId) -> HostFacts:
        return self.hosts[self._at(worker)].facts


def _fake_named2(an: String, a: _Host, bn: String, b: _Host) -> _Fake:
    var fake = _Fake()
    fake.add(an, a.copy())
    fake.add(bn, b.copy())
    return fake^


def _fake2(a: _Host, b: _Host) -> _Fake:
    return _fake_named2("a", a, "b", b)


def _l1(a: String) -> List[String]:
    var out = List[String]()
    out.append(a.copy())
    return out^


def _l2(a: String, b: String) -> List[String]:
    var out = _l1(a)
    out.append(b.copy())
    return out^


def _l3(a: String, b: String, c: String) -> List[String]:
    var out = _l2(a, b)
    out.append(c.copy())
    return out^


def _names(list: List[String]) -> List[WorkerId]:
    var out = List[WorkerId]()
    for i in range(len(list)):
        out.append(WorkerId.new(list[i]))
    return out^


def _key(fake: _Fake, name: String) -> ScoreKey:
    var scorer = Scorer.default()
    return scorer.key(fake, WorkerId.new(name))


def _pick(fake: _Fake, order: List[String]) raises -> String:
    var candidates = _names(order)
    var scorer = Scorer.default()
    var chosen = scorer.choose(fake, candidates)
    assert_true(Bool(chosen))
    return chosen.value().as_str()


def _with_fit(fake: _Fake, fit: FitShape, name: String) -> ScoreKey:
    var scorer = Scorer.new(ScoreConfig.default().with_fit(fit))
    return scorer.key(fake, WorkerId.new(name))


def _fit(fake: _Fake, fit: FitShape, name: String) -> UInt128:
    return _with_fit(fake, fit, name).fit()


@fieldwise_init
struct _Picked(Copyable, Movable):
    var worker: String
    var by: DecidedBy


def _pick_with(fake: _Fake, fit: FitShape, order: List[String]) raises -> _Picked:
    var candidates = _names(order)
    var scorer = Scorer.new(ScoreConfig.default().with_fit(fit))
    var explained = scorer.choose_explained(fake, candidates)
    assert_true(Bool(explained))
    return _Picked(worker=explained.value().worker.as_str(), by=explained.value().by)


def _decided(fake: _Fake) raises -> DecidedBy:
    """The rule that decided between `a` and `b`, by the squared fit."""
    return _pick_with(fake, FitShape.Squared, _l2("a", "b")).by


def _is_tie_break(by: DecidedBy) -> Bool:
    for n in range(1, 6):
        if by == DecidedBy.tie_break(UInt8(n)):
            return True
    return False


def _has(kinds: List[DecidedBy], by: DecidedBy) -> Bool:
    for i in range(len(kinds)):
        if kinds[i] == by:
            return True
    return False


def _by_hash(fake: _Fake, a: String, b: String) raises -> String:
    var id = fake.facts_lease.lease
    var ha = tie_hash(id, WorkerId.new(a))
    var hb = tie_hash(id, WorkerId.new(b))
    assert_true(ha != hb)
    if ha < hb:
        return a
    return b


def _twin() -> _Host:
    return _Host.empty(100_000, BIG_MEMORY).cpu_load_all(20_000)


def _base() -> _Host:
    return _Host.empty(100_000, 1_000_000).cpu_load_all(20_000)


struct _Rng(Copyable, Movable):
    """A small deterministic generator (xorshift64)."""

    var state: UInt64

    def __init__(out self, seed: UInt64):
        self.state = seed

    def next(mut self) -> UInt64:
        self.state = self.state ^ (self.state << UInt64(13))
        self.state = self.state ^ (self.state >> UInt64(7))
        self.state = self.state ^ (self.state << UInt64(17))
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
    h.facts.fit_minutes = UInt8(1 + rng.below(30))
    for s in range(SLOTS):
        var idx = 0
        if s > edge:
            idx += 1
        if s > 10:
            idx += 2
        h._set(0, s, levels[idx])
        if s >= from_slot and s < to_slot:
            h._set(1, s, busy)
        else:
            h._set(1, s, quiet)
    for s in range(SLOTS):
        h._set(2, s, h.load[s].cpu_millis << UInt64(20))
        h._set(3, s, h.new[s].cpu_millis << UInt64(20))
    h.facts.uncovered_leases = UInt32(rng.below(4))
    h.facts.fallback = rng.below(5) == 0
    return h^


def _all_shapes() -> List[FitShape]:
    var out = List[FitShape]()
    out.append(FitShape.Squared)
    out.append(FitShape.Linear)
    out.append(FitShape.Flat)
    return out^


# Two hosts of 1000 millicores and 1000 bytes, one minute each, nothing asked
# for: `a` has CPU and memory leftovers of 20% and 20%; `b` of 15% and 30%.
def _square_versus_line() -> _Fake:
    var a = _Host.empty(1_000, 1_000).cpu_load_at(0, 800).mem_load_at(0, 800)
    var b = _Host.empty(1_000, 1_000).cpu_load_at(0, 850).mem_load_at(0, 700)
    return _fake2(a, b)


# Catches: a squared fit that is not the default, or a linear fit that is the
# squared one: the two shapes must rank the same two hosts the other way round.
def test_the_squared_and_the_linear_fit_choose_differently_on_a_fixed_case() raises:
    var fake = _square_versus_line()
    # Squared: a 2 * 200k^2 = 80e9; b 2 * 150k^2 + 150k^2 = 67.5e9, b is the tighter fit.
    # Linear: a 2 * 200k = 400k; b 2 * 150k + 150k = 450k, a is the tighter fit.
    var sq = _pick_with(fake, FitShape.Squared, _l2("a", "b"))
    assert_equal(sq.worker, "b")
    assert_true(sq.by == DecidedBy.key(5))
    var lin = _pick_with(fake, FitShape.Linear, _l2("a", "b"))
    assert_equal(lin.worker, "a")
    assert_true(lin.by == DecidedBy.key(5))
    # Squared is the default.
    assert_equal(_pick(fake, _l2("a", "b")), "b")
    assert_equal(_fit(fake, FitShape.Squared, "a"), UInt128(31) * UInt128(80_000_000_000))
    assert_equal(_fit(fake, FitShape.Linear, "a"), UInt128(31) * UInt128(400_000))
    assert_equal(_fit(fake, FitShape.Linear, "b"), UInt128(31) * UInt128(450_000))


# Catches: a fit shape that changes any key but key 5, the pack limit or the
# tie-breaks, or that changes the number of evaluations.
def test_the_fit_shape_changes_only_key_5() raises:
    var calm = _Host.empty(100_000, BIG_MEMORY).cpu_load_all(20_000)
    var busy = (
        _Host.empty(100_000, BIG_MEMORY)
        .cpu_load_split(12, 70_000, 30_000)
        .cpu_new_all(20_000)
        .mem_load_all(BIG_MEMORY - 5)
        .mem_new_all(4)
        .life(12)
    )
    busy.facts.fallback = True
    busy.facts.same_key_millis = 40_000
    busy.facts.uncovered_leases = 2
    var fake = _fake_named2("calm", calm, "busy", busy)
    var hosts = _l2("calm", "busy")
    var others = List[FitShape]()
    others.append(FitShape.Linear)
    others.append(FitShape.Flat)
    for hi in range(len(hosts)):
        var name = hosts[hi].copy()
        var base = _with_fit(fake, FitShape.Squared, name)
        for oi in range(len(others)):
            var other = _with_fit(fake, others[oi], name)
            assert_equal(base.slack(), other.slack())
            assert_equal(base.memory_unsafe(), other.memory_unsafe())
            assert_equal(base.distrusted(), other.distrusted())
            assert_equal(base.concentrated(), other.concentrated())
            assert_equal(base.uncovered(), other.uncovered())
            assert_equal(base.cpu_capacity_millis(), other.cpu_capacity_millis())
            assert_equal(base.hash(), other.hash())
            assert_true(base.near_headroom_millis() == other.near_headroom_millis())
    assert_true(_with_fit(fake, FitShape.Squared, "busy").distrusted())
    assert_true(_with_fit(fake, FitShape.Squared, "busy").memory_unsafe())
    assert_true(
        _with_fit(fake, FitShape.Squared, "busy").fit()
        != _with_fit(fake, FitShape.Linear, "busy").fit()
    )
    # The same evaluations in every shape.
    var shapes = _all_shapes()
    var counts = List[UInt64]()
    for si in range(len(shapes)):
        var scorer = Scorer.new(ScoreConfig.default().with_fit(shapes[si]))
        _ = scorer.choose(fake, _names(hosts))
        counts.append(scorer.evaluations())
    for i in range(len(counts)):
        assert_equal(counts[i], counts[0])


# Catches: a flat fit that charges the mean over the lease's minutes to some
# slots only, or ignores the new lease's own charge, or a squared fit that
# cannot tell a front-loaded host from an even one.
def test_the_flat_fit_charges_the_mean_over_the_lease_s_minutes_to_every_slot() raises:
    # Two minutes of life, CPU only. `front` carries 900 then 100 of 1000, `even` 500 and
    # 500: the same mean. Squared tells them apart; Flat does not, and a tie-break decides.
    var front = _Host.empty(1_000, BIG_MEMORY).cpu_load_two(900, 100).life(2)
    var even = _Host.empty(1_000, BIG_MEMORY).cpu_load_two(500, 500).life(2)
    var fake = _fake_named2("front", front, "even", even)
    var order = _l2("front", "even")
    assert_true(_pick_with(fake, FitShape.Squared, order).by == DecidedBy.key(5))
    assert_true(_fit(fake, FitShape.Squared, "front") != _fit(fake, FitShape.Squared, "even"))
    assert_true(_fit(fake, FitShape.Flat, "front") == _fit(fake, FitShape.Flat, "even"))
    var by = _pick_with(fake, FitShape.Flat, order).by
    assert_true(_is_tie_break(by))
    # By hand: the mean leaves 50% of CPU and all of the memory in both slots, weights 31
    # and 30: 61 * (2 * 500k^2 + 500k^2).
    var h = UInt128(500_000)
    assert_true(_fit(fake, FitShape.Flat, "even") == UInt128(61) * (2 * h * h + h * h))

    # The new lease's charge is flattened too: all in the first minute against spread.
    var nfront = _Host.empty(1_000, BIG_MEMORY).cpu_new_two(800, 0).life(2)
    var neven = _Host.empty(1_000, BIG_MEMORY).cpu_new_two(400, 400).life(2)
    var nfake = _fake_named2("front", nfront, "even", neven)
    assert_true(_fit(nfake, FitShape.Squared, "front") != _fit(nfake, FitShape.Squared, "even"))
    assert_true(_fit(nfake, FitShape.Flat, "front") == _fit(nfake, FitShape.Flat, "even"))


# Catches: a flat fit that differs from the squared one for a lease of one
# minute, where the mean over it is the value itself.
def test_a_flat_charged_lease_fits_the_same_in_every_shape() raises:
    # With one minute of life the mean over it is the value itself.
    var rng = _Rng(0x2545F4914F6CDD1D)
    for _ in range(60):
        var host = _random_host(rng)
        host.facts.fit_minutes = 1
        var fake = _Fake()
        fake.add("h", host^)
        var squared = _with_fit(fake, FitShape.Squared, "h").fit()
        assert_true(_with_fit(fake, FitShape.Flat, "h").fit() == squared)


# Catches: choose_explained naming another key (or the pack limit or a
# tie-break) than the first one on which the winner and the runner-up differ,
# for each of keys 1 to 5.
def test_choose_explained_names_the_key_that_decided() raises:
    # Key 1: `a` is over 100% at every slot.
    var a1 = _base().cpu_load_all(120_000)
    assert_true(_decided(_fake2(a1, _base())) == DecidedBy.key(1))

    # Key 2: 700 + 1.3 * 300 is over 1000 but 700 + 300 is not.
    var a2 = _Host.empty(100_000, 1_000).mem_load_all(700).mem_new_all(300)
    var b2 = _Host.empty(100_000, 1_000).mem_load_all(100).mem_new_all(300)
    var fake = _fake2(a2, b2)
    assert_true(_decided(fake) == DecidedBy.key(2))
    assert_equal(_pick_with(fake, FitShape.Squared, _l2("a", "b")).worker, "b")

    # Key 3: `a` is distrusted.
    var a3 = _base()
    a3.facts.fallback = True
    assert_true(_decided(_fake2(a3, _base())) == DecidedBy.key(3))
    var a3b = _base()
    a3b.facts.measured_above_predicted = True
    assert_true(_decided(_fake2(a3b, _base())) == DecidedBy.key(3))

    # Key 4: `a` is over its share of one key.
    var a4 = _base()
    a4.facts.same_key_millis = 30_000
    assert_true(_decided(_fake2(a4, _base())) == DecidedBy.key(4))

    # Key 5: the fit.
    var a5 = _base().cpu_load_all(30_000)
    var fake5 = _fake2(a5, _base())
    assert_true(_decided(fake5) == DecidedBy.key(5))
    assert_equal(_pick_with(fake5, FitShape.Squared, _l2("a", "b")).worker, "a")


# Catches: choose_explained naming another tie-break than the first on which
# the winner and the runner-up differ, for each of tie-breaks 1 to 5.
def test_choose_explained_names_the_tie_break_that_decided() raises:
    # Tie-break 1: fewer uncovered leases.
    var a1 = _twin()
    a1.facts.uncovered_leases = 1
    var fake1 = _fake2(a1, _twin())
    var p1 = _pick_with(fake1, FitShape.Squared, _l2("a", "b"))
    assert_equal(p1.worker, "b")
    assert_true(p1.by == DecidedBy.tie_break(1))

    # Tie-break 2: the larger host, the same fractions.
    var large = _Host.empty(200_000, BIG_MEMORY).cpu_load_all(40_000).cpu_new_all(20_000)
    var small = _Host.empty(100_000, BIG_MEMORY).cpu_load_all(20_000).cpu_new_all(10_000)
    var fake2 = _fake2(small, large)
    var p2 = _pick_with(fake2, FitShape.Squared, _l2("a", "b"))
    assert_equal(p2.worker, "b")
    assert_true(p2.by == DecidedBy.tie_break(2))

    # Tie-break 3: the headroom over the next five minutes.
    var fake3 = _fake2(_twin().cpu_load_with(3, 30_000, 20_000), _twin())
    var p3 = _pick_with(fake3, FitShape.Squared, _l2("a", "b"))
    assert_equal(p3.worker, "b")
    assert_true(p3.by == DecidedBy.tie_break(3))

    # Tie-break 4: the hash.
    var fake4 = _fake2(_twin(), _twin())
    var want = _by_hash(fake4, "a", "b")
    var p4 = _pick_with(fake4, FitShape.Squared, _l2("a", "b"))
    assert_equal(p4.worker, want)
    assert_true(p4.by == DecidedBy.tie_break(4))

    # Tie-break 5: two keys equal in everything but the worker id (a hash collision
    # between two workers cannot be built, so the key is edited).
    var k = _key(fake4, "a")
    var other = k.copy()
    other._worker = WorkerId.new("zz")
    assert_true(k.decided_by(other) == DecidedBy.tie_break(5))
    assert_true(k.worker() == WorkerId.new("a"))


# Catches: a single candidate that is scored (evaluations counted) or not
# reported as `Only`, and an empty list that answers something.
def test_choose_explained_says_only_for_one_candidate_and_none_for_none() raises:
    var fake = _fake2(_twin(), _twin())
    var scorer = Scorer.default()
    var one = _names(_l1("b"))
    var got = scorer.choose_explained(fake, one)
    assert_true(Bool(got))
    assert_true(got.value().worker == WorkerId.new("b"))
    assert_true(got.value().by == DecidedBy.Only)
    var none = scorer.choose_explained(fake, List[WorkerId]())
    assert_false(Bool(none))
    assert_equal(scorer.evaluations(), 0)


# Catches: choose and choose_explained choosing different workers, in any
# shape; a rule named that is not the first difference between the best key and
# the second best, computed here from the keys and not from the scorer's own
# ranking; a generator that never reaches `Only` or keys 1 and 5.
def test_choose_and_choose_explained_choose_the_same_worker() raises:
    var rng = _Rng(0x123456789ABCDEF1)
    var kinds = List[DecidedBy]()
    var shapes = _all_shapes()
    for rnd in range(300):
        var count = 1 + Int(rng.below(6))
        var all_names = List[String]()
        var fake = _Fake()
        for i in range(count):
            var n = String("w") + String(i)
            all_names.append(n.copy())
            fake.add(n, _random_host(rng))
        fake.facts_lease.lease = LeaseId.new(1, UInt64(rnd))
        var candidates = _names(all_names)
        for si in range(len(shapes)):
            var config = ScoreConfig.default().with_fit(shapes[si])
            var chooser = Scorer.new(config)
            var chosen = chooser.choose(fake, candidates)
            var explainer = Scorer.new(config)
            var explained = explainer.choose_explained(fake, candidates)
            assert_equal(Bool(chosen), Bool(explained))
            if chosen:
                assert_true(chosen.value() == explained.value().worker)
            # The rule is the first difference from the best of the others, computed
            # here from the two smallest keys and not from the scorer's own ranking.
            if count > 1:
                var scorer = Scorer.new(config)
                var keys = List[ScoreKey]()
                for i in range(len(candidates)):
                    keys.append(scorer.key(fake, candidates[i]))
                var first = 0
                for i in range(1, len(keys)):
                    if keys[i] < keys[first]:
                        first = i
                var second = -1
                for i in range(len(keys)):
                    if i == first:
                        continue
                    if second < 0 or keys[i] < keys[second]:
                        second = i
                assert_true(Bool(explained))
                assert_true(explained.value().by == keys[first].decided_by(keys[second]))
            if explained:
                var by = explained.value().by
                if not _has(kinds, by):
                    kinds.append(by)
    assert_true(_has(kinds, DecidedBy.Only))
    assert_true(_has(kinds, DecidedBy.key(1)))
    assert_true(_has(kinds, DecidedBy.key(5)))


# Catches: the rule compared with the first candidate seen, or with the
# previous best, or with a worse candidate met first, in place of the best of
# the others, whatever the order of the candidates.
def test_choose_explained_compares_the_winner_with_the_best_of_the_others() raises:
    # `a` is best; `b` is far worse on key 1; `c` differs from `a` only at tie-break 3.
    # The runner-up is `c`, so the answer is tie-break 3 whatever the order, including
    # orders where the best changes part-way and where the worst comes before the rest.
    var fake = _Fake()
    fake.add("a", _twin())
    fake.add("b", _twin().cpu_load_all(120_000))
    fake.add("c", _twin().cpu_load_with(3, 30_000, 20_000))
    var orders = List[List[String]]()
    orders.append(_l3("a", "b", "c"))
    orders.append(_l3("a", "c", "b"))
    orders.append(_l3("b", "a", "c"))
    orders.append(_l3("b", "c", "a"))
    orders.append(_l3("c", "a", "b"))
    orders.append(_l3("c", "b", "a"))
    for i in range(len(orders)):
        var p = _pick_with(fake, FitShape.Squared, orders[i])
        assert_equal(p.worker, "a")
        assert_true(p.by == DecidedBy.tie_break(3))


def main() raises:
    test_the_squared_and_the_linear_fit_choose_differently_on_a_fixed_case()
    test_the_fit_shape_changes_only_key_5()
    test_the_flat_fit_charges_the_mean_over_the_lease_s_minutes_to_every_slot()
    test_a_flat_charged_lease_fits_the_same_in_every_shape()
    test_choose_explained_names_the_key_that_decided()
    test_choose_explained_names_the_tie_break_that_decided()
    test_choose_explained_says_only_for_one_candidate_and_none_for_none()
    test_choose_and_choose_explained_choose_the_same_worker()
    test_choose_explained_compares_the_winner_with_the_best_of_the_others()
    print("test_score_explained: PASS")
