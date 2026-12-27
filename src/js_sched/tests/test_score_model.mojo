# =============================================================================
# test_score_model.mojo: the model of the score: its value types, its key and
# its arithmetic, and the model `SlotLoad` placement hands the scorer.
#
# This file has no Rust counterpart. It covers what the ported tests of
# crates/js-sched/src/load/tests.rs, explained.rs and pack.rs leave unrun in
# score.mojo and scorer.mojo (the equality, order and text of the small value
# types, every accessor of ScoreKey, SlotHost and SlotLoad, the figures of the
# weight, the residual and the hash, the three fit shapes by hand), so that
# every line of the two files runs in some test. The one line it cannot run is
# the abort of SlotLoad._at, which stops the program.
#
# No test is ported under a Rust name; every test here is added, each with its
# own "Catches:" line.
#
# Catches: a SlotHost that keeps the facts' capacity or new-key figure or loses
# a slot array; a SlotLoad that grows on a second insert, misfinds a worker
# inserted out of order or ranks differently from the same figures through a
# fake; an equality that ignores a field of a value type; a DecidedBy, Pack or
# FitShape order or text that differs from Rust's; a ScoreKey accessor that
# returns another field, a comparison operator that reads a field the wrong
# way (the capacity and the headroom order larger first, the worker last) or
# a same_primary_keys that reads a tie-break or skips a primary key; a weight,
# residual or hash that is off by one; an evaluation count that is not 64 per
# worker; a fit shape that is not the squared, linear or flat sum; a memory
# miss factor, key share edge, fit-minute clamp or near window that is off.
# =============================================================================

from std.os import abort
from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.load import Charge, DEFAULT_PACK_LIMIT_PERMILLE, H_PLUS, HORIZON, SLOTS
from js_sched.score import (
    DecidedBy,
    EVALUATIONS_PER_WORKER,
    FitShape,
    HostFacts,
    LeaseFacts,
    Pack,
    PredictedLoad,
    ScoreConfig,
    ScoreKey,
    fnv1a,
    residual,
    tie_hash,
    weight,
)
from js_sched.scorer import Explained, Scorer, SlotHost, SlotLoad
from js_types.sched import LeaseId, Resources, WorkerId


def _w(name: String) -> WorkerId:
    return WorkerId.new(name)


def _c(cpu: UInt64, mem: UInt64) -> Charge:
    return Charge(cpu_millis=cpu, memory_bytes=mem)


def _lease() -> LeaseFacts:
    return LeaseFacts(lease=LeaseId.new(1, 2), cold=False, retry=False)


def _facts(cpu: UInt64, mem: UInt64) -> HostFacts:
    return HostFacts(
        cpu_capacity_millis=cpu,
        memory_capacity_bytes=mem,
        fit_minutes=1,
        fallback=False,
        measured_above_predicted=False,
        same_key_millis=0,
        new_key_millis=0,
        uncovered_leases=0,
        booked_with_lease=Charge.default(),
    )


def _flat(c: Charge) -> List[Charge]:
    """`c` at every slot."""
    var out = List[Charge]()
    for _ in range(SLOTS):
        out.append(c)
    return out^


def _sq(lo: UInt128, hi: UInt128, b: UInt128) -> UInt128:
    """The per-slot squared fit of the leftovers `lo` and `hi`."""
    return 2 * lo * lo + b * (hi - lo) * (hi - lo)


@fieldwise_init
struct _Entry(Copyable, Movable):
    var name: String
    var left: List[Charge]
    var new: List[Charge]
    var facts: HostFacts


struct _Fake(PredictedLoad, Copyable, Movable):
    """A model of figures given slot by slot, searched by worker name."""

    var facts_lease: LeaseFacts
    var entries: List[_Entry]

    def __init__(out self, facts_lease: LeaseFacts):
        self.facts_lease = facts_lease
        self.entries = List[_Entry]()

    def add(mut self, name: String, left: List[Charge], new: List[Charge], facts: HostFacts):
        self.entries.append(_Entry(name=name, left=left.copy(), new=new.copy(), facts=facts))

    def _find(self, worker: WorkerId) -> Int:
        for i in range(len(self.entries)):
            if self.entries[i].name == worker.as_str():
                return i
        abort("_Fake: no figures for the worker")

    def lease(self) -> LeaseFacts:
        return self.facts_lease

    def load(self, worker: WorkerId, slot: Int) -> Charge:
        return self.entries[self._find(worker)].left[slot]

    def charge(self, worker: WorkerId, slot: Int) -> Charge:
        return self.entries[self._find(worker)].new[slot]

    def host(self, worker: WorkerId) -> HostFacts:
        return self.entries[self._find(worker)].facts


def _one(facts: HostFacts, left: List[Charge], new: List[Charge]) -> _Fake:
    """A fake of the default lease with one worker, `a`."""
    var f = _Fake(_lease())
    f.add("a", left, new, facts)
    return f^


def _key_of(fake: _Fake, cfg: ScoreConfig) -> ScoreKey:
    var s = Scorer.new(cfg)
    return s.key(fake, _w("a"))


def _base_key() -> ScoreKey:
    return ScoreKey(
        _slack=0,
        _memory_unsafe=False,
        _pack=Pack.Within,
        _distrusted=False,
        _concentrated=False,
        _fit=0,
        _uncovered=0,
        _cpu_capacity_millis=1000,
        _near_headroom_millis=Int128(100),
        _hash=0,
        _worker=_w("a"),
    )


def _before[T: Comparable](lo: T, hi: T) raises:
    assert_true(lo < hi)
    assert_true(lo <= hi)
    assert_true(hi > lo)
    assert_true(hi >= lo)
    assert_true(lo != hi)
    assert_false(lo == hi)
    assert_false(hi < lo)
    assert_false(hi <= lo)
    assert_false(lo > hi)
    assert_false(lo >= hi)


# Catches: a SlotHost that keeps the capacity or the new-key figure the facts
# came with, drops the other facts, or loses a slot of either array.
def test_slot_host_of_sets_the_capacity_and_the_new_key_millis() raises:
    var left = _flat(_c(1, 2))
    left[7] = _c(70, 71)
    var new = _flat(_c(3, 4))
    new[31] = _c(30, 31)
    var facts = _facts(7, 7)
    facts.fit_minutes = 9
    facts.fallback = True
    facts.same_key_millis = 11
    facts.new_key_millis = 5
    facts.uncovered_leases = 3
    facts.booked_with_lease = _c(8, 9)
    var h = SlotHost.of(Resources.new(1000, 2000), left, new, 77, facts)
    assert_equal(h.facts.cpu_capacity_millis, UInt64(1000))
    assert_equal(h.facts.memory_capacity_bytes, UInt64(2000))
    assert_equal(h.facts.new_key_millis, UInt64(77))
    assert_equal(h.facts.fit_minutes, UInt8(9))
    assert_true(h.facts.fallback)
    assert_false(h.facts.measured_above_predicted)
    assert_equal(h.facts.same_key_millis, UInt64(11))
    assert_equal(h.facts.uncovered_leases, UInt32(3))
    assert_true(h.facts.booked_with_lease == _c(8, 9))
    for i in range(SLOTS):
        assert_true(h.left[i] == left[i])
        assert_true(h.new[i] == new[i])


# Catches: a SlotLoad that does not start empty or returns another lease.
def test_slot_load_starts_empty_and_returns_its_lease() raises:
    var lease = LeaseFacts(lease=LeaseId.new(4, 5), cold=True, retry=False)
    var m = SlotLoad(lease)
    assert_equal(len(m), 0)
    assert_true(m.lease() == lease)


def _slot_host(cpu: UInt64, left_cpu: UInt64) -> SlotHost:
    return SlotHost.of(
        Resources.new(cpu, 1000),
        _flat(_c(left_cpu, 0)),
        _flat(_c(1, 0)),
        0,
        _facts(0, 0),
    )


# Catches: an insert that adds a second entry for a worker already held, or
# keeps the figures it had.
def test_slot_load_insert_keeps_one_entry_per_worker() raises:
    var m = SlotLoad(_lease())
    m.insert(_w("a"), _slot_host(1000, 10))
    assert_equal(len(m), 1)
    assert_equal(m.host(_w("a")).cpu_capacity_millis, UInt64(1000))
    m.insert(_w("a"), _slot_host(2000, 20))
    assert_equal(len(m), 1)
    assert_equal(m.host(_w("a")).cpu_capacity_millis, UInt64(2000))
    assert_equal(m.load(_w("a"), 4).cpu_millis, UInt64(20))
    m.insert(_w("b"), _slot_host(3000, 30))
    assert_equal(len(m), 2)


# Catches: a bisection that finds a worker only when inserted in order, or
# gives one worker another's figures.
def test_slot_load_finds_workers_inserted_out_of_order() raises:
    var m = SlotLoad(_lease())
    m.insert(_w("c"), _slot_host(3000, 30))
    m.insert(_w("a"), _slot_host(1000, 10))
    m.insert(_w("b"), _slot_host(2000, 20))
    assert_equal(len(m), 3)
    assert_equal(m.load(_w("a"), 0).cpu_millis, UInt64(10))
    assert_equal(m.load(_w("b"), 31).cpu_millis, UInt64(20))
    assert_equal(m.load(_w("c"), 15).cpu_millis, UInt64(30))
    assert_equal(m.charge(_w("a"), 3).cpu_millis, UInt64(1))
    assert_equal(m.host(_w("b")).cpu_capacity_millis, UInt64(2000))
    assert_equal(m.host(_w("c")).cpu_capacity_millis, UInt64(3000))


def _add_both(mut fake: _Fake, mut model: SlotLoad, name: String, cpu: UInt64, left_cpu: UInt64, booked: UInt64):
    var facts = _facts(cpu, 1000)
    facts.new_key_millis = 9
    facts.booked_with_lease = _c(booked, 0)
    fake.add(name, _flat(_c(left_cpu, 100)), _flat(_c(100, 10)), facts)
    var given = _facts(7, 7)
    given.booked_with_lease = _c(booked, 0)
    model.insert(
        _w(name),
        SlotHost.of(
            Resources.new(cpu, 1000),
            _flat(_c(left_cpu, 100)),
            _flat(_c(100, 10)),
            9,
            given,
        ),
    )


# Catches: a SlotLoad that ranks differently from the same figures given
# through a fake: a wrong key or a wrong choice on the same capacities, loads
# and charges.
def test_a_scorer_on_a_slot_load_ranks_as_on_the_same_figures_through_a_fake() raises:
    var fake = _Fake(_lease())
    var model = SlotLoad(_lease())
    _add_both(fake, model, "c", 1000, 500, 100)
    _add_both(fake, model, "a", 1000, 100, 100)
    _add_both(fake, model, "b", 2000, 300, 100)
    var names = List[String]()
    names.append("a")
    names.append("b")
    names.append("c")
    var s1 = Scorer.default()
    var s2 = Scorer.default()
    for i in range(3):
        assert_true(s1.key(model, _w(names[i])) == s2.key(fake, _w(names[i])))
    var candidates = List[WorkerId]()
    candidates.append(_w("a"))
    candidates.append(_w("b"))
    candidates.append(_w("c"))
    var from_model = s1.choose(model, candidates)
    var from_fake = s2.choose(fake, candidates)
    assert_true(Bool(from_model))
    assert_true(Bool(from_fake))
    assert_true(from_model.value() == from_fake.value())
    assert_true(from_model.value() == _w("c"))


# Catches: an Explained whose equality ignores the worker or the rule.
def test_explained_equality_on_each_field() raises:
    var a = Explained(worker=_w("a"), by=DecidedBy.key(1))
    assert_true(a == Explained(worker=_w("a"), by=DecidedBy.key(1)))
    assert_false(a != Explained(worker=_w("a"), by=DecidedBy.key(1)))
    assert_true(a != Explained(worker=_w("b"), by=DecidedBy.key(1)))
    assert_false(a == Explained(worker=_w("b"), by=DecidedBy.key(1)))
    assert_true(a != Explained(worker=_w("a"), by=DecidedBy.key(2)))
    assert_false(a == Explained(worker=_w("a"), by=DecidedBy.Only))


def _decided_in_order() -> List[DecidedBy]:
    var out = List[DecidedBy]()
    for n in range(1, 6):
        out.append(DecidedBy.key(UInt8(n)))
    out.append(DecidedBy.PackLimit)
    for n in range(1, 6):
        out.append(DecidedBy.tie_break(UInt8(n)))
    out.append(DecidedBy.Only)
    return out^


# Catches: a DecidedBy order other than every key, the pack limit, every
# tie-break, then Only (numbers ordered within), or text other than Rust's
# Debug.
def test_decided_by_equality_order_and_text() raises:
    var ordered = _decided_in_order()
    assert_equal(len(ordered), 12)
    for i in range(len(ordered)):
        assert_true(ordered[i] == ordered[i])
        assert_false(ordered[i] != ordered[i])
        assert_true(ordered[i] <= ordered[i])
        assert_true(ordered[i] >= ordered[i])
        assert_false(ordered[i] < ordered[i])
        assert_false(ordered[i] > ordered[i])
        for j in range(i + 1, len(ordered)):
            _before(ordered[i], ordered[j])
    assert_equal(String(DecidedBy.key(1)), "Key(1)")
    assert_equal(String(DecidedBy.key(5)), "Key(5)")
    assert_equal(String(DecidedBy.PackLimit), "PackLimit")
    assert_equal(String(DecidedBy.tie_break(3)), "TieBreak(3)")
    assert_equal(String(DecidedBy.Only), "Only")


# Catches: a Pack order in which a worker past the limit comes before one
# within it or in which the larger share comes first, or text other than
# Within and Past(<share>).
def test_pack_order_and_text() raises:
    assert_true(Pack.Within == Pack.Within)
    assert_true(Pack.past(5) == Pack.past(5))
    assert_false(Pack.past(5) != Pack.past(5))
    assert_true(Pack.past(5) <= Pack.past(5))
    assert_true(Pack.past(5) >= Pack.past(5))
    assert_false(Pack.past(5) < Pack.past(5))
    assert_false(Pack.past(5) > Pack.past(5))
    _before(Pack.Within, Pack.past(0))
    _before(Pack.past(4), Pack.past(5))
    _before(Pack.Within, Pack.past(5))
    assert_equal(String(Pack.Within), "Within")
    assert_equal(String(Pack.past(5)), "Past(5)")


# Catches: Pack.of that is past at exactly the limit, that rounds a share down,
# that reads a resource the worker has none of as full, or that wraps a share
# above 64 bits.
def test_pack_of_against_the_limit() raises:
    assert_true(Pack.of(_c(500, 500), 1000, 1000, 500) == Pack.Within)
    assert_true(Pack.of(_c(501, 0), 1000, 1000, 500) == Pack.past(501_000))
    assert_true(Pack.of(_c(0, 600), 1000, 1000, 500) == Pack.past(600_000))
    assert_true(Pack.of(_c(1, 0), 3, 1000, 0) == Pack.past(333_334))
    assert_true(Pack.of(_c(900, 900), 0, 0, 500) == Pack.Within)
    assert_true(Pack.of(_c(UInt64.MAX, 0), 1, 1000, 500) == Pack.past(UInt64.MAX))


# Catches: a default other than Squared, equality that mixes the shapes, or
# text other than the shape's name.
def test_fit_shape_default_equality_and_text() raises:
    assert_true(FitShape.default() == FitShape.Squared)
    assert_true(FitShape.Linear == FitShape.Linear)
    assert_true(FitShape.Flat == FitShape.Flat)
    assert_false(FitShape.Squared != FitShape.Squared)
    assert_true(FitShape.Squared != FitShape.Linear)
    assert_true(FitShape.Linear != FitShape.Flat)
    assert_false(FitShape.Squared == FitShape.Flat)
    assert_equal(String(FitShape.Squared), "Squared")
    assert_equal(String(FitShape.Linear), "Linear")
    assert_equal(String(FitShape.Flat), "Flat")


# Catches: a LeaseFacts equality that ignores the lease, cold or retry.
def test_lease_facts_equality_on_each_field() raises:
    var a = _lease()
    assert_true(a == _lease())
    assert_false(a != _lease())
    var seq = _lease()
    seq.lease = LeaseId.new(1, 3)
    var term = _lease()
    term.lease = LeaseId.new(2, 2)
    var cold = _lease()
    cold.cold = True
    var retry = _lease()
    retry.retry = True
    assert_true(a != seq)
    assert_true(a != term)
    assert_true(a != cold)
    assert_true(a != retry)
    assert_false(a == seq)
    assert_false(a == term)
    assert_false(a == cold)
    assert_false(a == retry)


def _differs(a: HostFacts, b: HostFacts) raises:
    assert_true(a != b)
    assert_false(a == b)


# Catches: a HostFacts equality that ignores any one of its nine fields.
def test_host_facts_equality_on_each_field() raises:
    var a = _facts(1000, 2000)
    var same = _facts(1000, 2000)
    assert_true(a == same)
    assert_false(a != same)
    var b = a
    b.cpu_capacity_millis = 1
    _differs(a, b)
    b = a
    b.memory_capacity_bytes = 1
    _differs(a, b)
    b = a
    b.fit_minutes = 2
    _differs(a, b)
    b = a
    b.fallback = True
    _differs(a, b)
    b = a
    b.measured_above_predicted = True
    _differs(a, b)
    b = a
    b.same_key_millis = 1
    _differs(a, b)
    b = a
    b.new_key_millis = 1
    _differs(a, b)
    b = a
    b.uncovered_leases = 1
    _differs(a, b)
    b = a
    b.booked_with_lease = _c(0, 1)
    _differs(a, b)


def _cfg_differs(a: ScoreConfig, b: ScoreConfig) raises:
    assert_true(a != b)
    assert_false(a == b)


# Catches: a ScoreConfig equality that ignores the balance, the tolerance, the
# key share, the pack limit or the fit.
def test_score_config_equality_on_each_field() raises:
    var d = ScoreConfig.default()
    assert_true(d == ScoreConfig.default())
    assert_false(d != ScoreConfig.default())
    _cfg_differs(d, ScoreConfig.new(2, 10_000, 250_000).value())
    _cfg_differs(d, ScoreConfig.new(1, 10_001, 250_000).value())
    _cfg_differs(d, ScoreConfig.new(1, 10_000, 250_001).value())
    _cfg_differs(d, d.with_pack_limit(400))
    _cfg_differs(d, d.with_fit(FitShape.Linear))
    _cfg_differs(d, d.with_fit(FitShape.Flat))
    assert_true(d.fit() == FitShape.Squared)
    assert_true(d.with_fit(FitShape.Flat).fit() == FitShape.Flat)


# Catches: a balance of 0 refused, one above 4 accepted, new that differs from
# the default config on the default flags, or a pack limit above 1000 kept.
def test_score_config_new_range_and_the_pack_limit_cap() raises:
    assert_true(Bool(ScoreConfig.new(0, 0, 0)))
    assert_true(Bool(ScoreConfig.new(4, 0, 0)))
    assert_false(Bool(ScoreConfig.new(5, 0, 0)))
    assert_true(ScoreConfig.new(1, 10_000, 250_000).value() == ScoreConfig.default())
    var d = ScoreConfig.default()
    assert_equal(d.pack_limit_permille(), DEFAULT_PACK_LIMIT_PERMILLE)
    assert_equal(d.with_pack_limit(700).pack_limit_permille(), UInt32(700))
    assert_equal(d.with_pack_limit(2000).pack_limit_permille(), UInt32(1000))


# Catches: ScoreConfig.of that does not bring the balance, the key share or the
# pack limit into range, or reads the key share as ppm instead of percent.
def test_score_config_of_brings_each_flag_into_range() raises:
    assert_true(ScoreConfig.of(LoadConfig.default()) == ScoreConfig.default())
    var c = LoadConfig.default()
    c.score_balance = 9
    c.score_slack_tol_ppm = 123
    c.key_share_percent = 250
    c.pack_limit_permille = 5000
    var expected = ScoreConfig.new(4, 123, 1_000_000).value().with_pack_limit(1000)
    assert_true(ScoreConfig.of(c) == expected)
    c.key_share_percent = 40
    c.pack_limit_permille = 300
    assert_true(ScoreConfig.of(c) == ScoreConfig.new(4, 123, 400_000).value().with_pack_limit(300))


# Catches: an accessor that returns another field of the key.
def test_score_key_accessors_return_their_fields() raises:
    var k = ScoreKey(
        _slack=UInt128(11),
        _memory_unsafe=True,
        _pack=Pack.past(7),
        _distrusted=True,
        _concentrated=True,
        _fit=UInt128(13),
        _uncovered=UInt32(3),
        _cpu_capacity_millis=UInt64(4000),
        _near_headroom_millis=Int128(-5),
        _hash=UInt64(99),
        _worker=_w("w9"),
    )
    assert_equal(k.slack(), UInt128(11))
    assert_true(k.memory_unsafe())
    assert_true(k.pack() == Pack.past(7))
    assert_true(k.distrusted())
    assert_true(k.concentrated())
    assert_equal(k.fit(), UInt128(13))
    assert_equal(k.uncovered(), UInt32(3))
    assert_equal(k.cpu_capacity_millis(), UInt64(4000))
    assert_true(k.near_headroom_millis() == Int128(-5))
    assert_equal(k.hash(), UInt64(99))
    assert_equal(k.worker().as_str(), "w9")


def _variant(field: Int) -> ScoreKey:
    """The base key with only `field` (0 to 10, in the order of the key)
    changed."""
    var k = _base_key()
    if field == 0:
        k._slack = 1
    elif field == 1:
        k._memory_unsafe = True
    elif field == 2:
        k._pack = Pack.past(1)
    elif field == 3:
        k._distrusted = True
    elif field == 4:
        k._concentrated = True
    elif field == 5:
        k._fit = 1
    elif field == 6:
        k._uncovered = 1
    elif field == 7:
        k._cpu_capacity_millis = 2000
    elif field == 8:
        k._near_headroom_millis = Int128(500)
    elif field == 9:
        k._hash = 1
    else:
        k._worker = _w("b")
    return k^


def _decided(field: Int) -> DecidedBy:
    return _base_key().decided_by(_variant(field))


# Catches: a comparison operator that reads a field the wrong way: each field
# is varied alone, the capacity and the headroom order larger first and the
# worker last.
def test_score_key_order_on_each_field() raises:
    var base = _base_key()
    assert_true(base == _base_key())
    assert_false(base != _base_key())
    assert_true(base <= _base_key())
    assert_true(base >= _base_key())
    assert_false(base < _base_key())
    assert_false(base > _base_key())
    for field in range(11):
        if field == 7 or field == 8:
            # The larger capacity and the larger headroom come first.
            _before(_variant(field), base)
        else:
            _before(base, _variant(field))


# Catches: a key order in which a later field outranks an earlier one: a worse
# key 1 beats every better field after it, and so on down to the worker.
def test_score_key_order_is_field_by_field() raises:
    var early = _base_key()
    early._slack = 1
    var late = _base_key()
    late._memory_unsafe = True
    late._pack = Pack.past(9)
    late._distrusted = True
    late._concentrated = True
    late._fit = 9
    late._uncovered = 9
    late._cpu_capacity_millis = 1
    late._near_headroom_millis = Int128(-9)
    late._hash = 9
    late._worker = _w("z")
    _before(late, early)
    var m = _base_key()
    m._memory_unsafe = True
    var p = _base_key()
    p._pack = Pack.past(1)
    p._distrusted = True
    p._fit = 5
    _before(p, m)
    var cpu = _base_key()
    cpu._cpu_capacity_millis = 2000
    cpu._hash = 5
    var uncovered = _base_key()
    uncovered._uncovered = 1
    _before(_base_key(), uncovered)
    _before(cpu, _base_key())
    var hash_late = _base_key()
    hash_late._hash = 1
    hash_late._worker = _w("a")
    var worker_early = _base_key()
    worker_early._hash = 2
    worker_early._worker = _w("a")
    _before(hash_late, worker_early)


# Catches: decided_by that names the wrong rule for the first field on which
# two keys differ.
def test_score_key_decided_by_names_the_first_difference() raises:
    assert_true(_decided(0) == DecidedBy.key(1))
    assert_true(_decided(1) == DecidedBy.key(2))
    assert_true(_decided(2) == DecidedBy.PackLimit)
    assert_true(_decided(3) == DecidedBy.key(3))
    assert_true(_decided(4) == DecidedBy.key(4))
    assert_true(_decided(5) == DecidedBy.key(5))
    assert_true(_decided(6) == DecidedBy.tie_break(1))
    assert_true(_decided(7) == DecidedBy.tie_break(2))
    assert_true(_decided(8) == DecidedBy.tie_break(3))
    assert_true(_decided(9) == DecidedBy.tie_break(4))
    assert_true(_decided(10) == DecidedBy.tie_break(5))
    # The first difference wins when several differ.
    var two = _base_key()
    two._concentrated = True
    two._worker = _w("b")
    assert_true(_base_key().decided_by(two) == DecidedBy.key(4))


# Catches: same_primary_keys that reads a tie-break (true only when the keys
# are equal in keys 1 to 5 and the pack limit) or skips one of the six.
def test_same_primary_keys_ignores_only_the_tie_breaks() raises:
    var base = _base_key()
    assert_true(base.same_primary_keys(_base_key()))
    var k = _base_key()
    k._uncovered = 1
    k._cpu_capacity_millis = 1
    k._near_headroom_millis = Int128(-1)
    k._hash = 1
    k._worker = _w("b")
    assert_true(base.same_primary_keys(k))
    for field in range(11):
        var other = _variant(field)
        assert_equal(base.same_primary_keys(other), field > 5)
        assert_equal(other.same_primary_keys(base), field > 5)


# Catches: a weight that is off by one, that does not fall by one a minute from
# 31 to 1, or that is not 1 at the H+ slot.
def test_weight_of_every_slot() raises:
    for slot in range(0, H_PLUS):
        assert_equal(weight(slot), UInt128(HORIZON + 1 - slot))
    assert_equal(weight(0), UInt128(31))
    assert_equal(weight(HORIZON), UInt128(1))
    assert_equal(weight(H_PLUS), UInt128(1))


# Catches: a residual that is not (0, 0) at exactly the capacity, that rounds
# up, that reports a leftover and an overshoot together, or that divides by a
# capacity of 0.
def test_residual_at_the_capacity_and_beyond() raises:
    var at = residual(1000, 400, 600)
    assert_equal(at[0], UInt128(0))
    assert_equal(at[1], UInt128(0))
    var over = residual(1000, 400, 601)
    assert_equal(over[0], UInt128(0))
    assert_equal(over[1], UInt128(1000))
    var under = residual(1000, 400, 500)
    assert_equal(under[0], UInt128(100_000))
    assert_equal(under[1], UInt128(0))
    var rounded = residual(3, 0, 1)
    assert_equal(rounded[0], UInt128(666_666))
    var none = residual(0, 0, 0)
    assert_equal(none[0], UInt128(1_000_000))
    assert_equal(none[1], UInt128(0))
    var one = residual(0, 1, 0)
    assert_equal(one[0], UInt128(0))
    assert_equal(one[1], UInt128(0))
    var two = residual(0, 2, 0)
    assert_equal(two[0], UInt128(0))
    assert_equal(two[1], UInt128(1_000_000))


# Catches: an FNV offset basis or prime that is wrong, a length prefix that is
# missing (("ab", "c") must differ from ("a", "bc")), a lease id hashed as 1.2
# instead of 1-2, and a tie hash that changes between processes.
def test_fnv1a_and_tie_hash_figures() raises:
    var empty = List[String]()
    var basis: UInt64 = 0xCBF29CE484222325
    assert_equal(fnv1a(empty), basis)
    var one_empty = List[String]()
    one_empty.append(String(""))
    var h: UInt64 = basis
    for _ in range(4):
        h = h * 0x100000001B3
    assert_equal(fnv1a(one_empty), h)
    assert_true(fnv1a(one_empty) != fnv1a(empty))
    var ab_c = List[String]()
    ab_c.append(String("ab"))
    ab_c.append(String("c"))
    var a_bc = List[String]()
    a_bc.append(String("a"))
    a_bc.append(String("bc"))
    assert_true(fnv1a(ab_c) != fnv1a(a_bc))
    var pinned: UInt64 = 0x922EFE9B031DCE50
    assert_equal(tie_hash(LeaseId.new(1, 2), _w("w1")), pinned)
    var parts = List[String]()
    parts.append(String("1-2"))
    parts.append(String("w1"))
    assert_equal(tie_hash(LeaseId.new(1, 2), _w("w1")), fnv1a(parts))
    assert_true(tie_hash(LeaseId.new(1, 2), _w("w2")) != tie_hash(LeaseId.new(1, 2), _w("w1")))
    assert_true(tie_hash(LeaseId.new(2, 1), _w("w1")) != tie_hash(LeaseId.new(1, 2), _w("w1")))


# Catches: an evaluation count that is not one per slot and resource (64) per
# scored worker, or that counts a worker scored by no one.
def test_a_scorer_counts_sixty_four_evaluations_per_worker() raises:
    assert_equal(EVALUATIONS_PER_WORKER, UInt64(64))
    var s = Scorer.default()
    assert_equal(s.evaluations(), UInt64(0))
    var model = _Fake(_lease())
    var names = List[String]()
    names.append("a")
    names.append("b")
    names.append("c")
    for i in range(3):
        model.add(names[i], _flat(_c(100, 0)), _flat(_c(100, 0)), _facts(1000, 1000))
    var k = s.key(model, _w("a"))
    assert_equal(k.uncovered(), UInt32(0))
    assert_equal(s.evaluations(), UInt64(64))
    var candidates = List[WorkerId]()
    for i in range(3):
        candidates.append(_w(names[i]))
    var chosen = s.choose(model, candidates)
    assert_true(Bool(chosen))
    assert_equal(s.evaluations(), UInt64(64 + 3 * 64))


# Catches: a default scorer that has evaluations already or a config other than
# the default one: its key on a host differs from the default config's.
def test_the_default_scorer_has_the_default_config() raises:
    var left = _flat(_c(300, 100))
    left[2] = _c(950, 100)
    var facts = _facts(1000, 1000)
    facts.booked_with_lease = _c(900, 0)
    facts.same_key_millis = 300
    var fake = _one(facts, left, _flat(_c(200, 50)))
    var d = Scorer.default()
    assert_equal(d.evaluations(), UInt64(0))
    var by_default = d.key(fake, _w("a"))
    var by_config = _key_of(fake, ScoreConfig.default())
    assert_true(by_default == by_config)
    assert_true(by_default.pack() == Pack.past(900_000))
    assert_true(by_default.concentrated())
    var other = _key_of(fake, ScoreConfig.default().with_pack_limit(1000))
    assert_true(other != by_default)
    assert_true(other.pack() == Pack.Within)


# Catches: a slack that is not the weighted overshoot beyond the tolerance, in
# CPU and in memory, over every slot with the H+ slot at weight 1.
def test_slack_is_the_weighted_overshoot_beyond_the_tolerance() raises:
    var left = _flat(_c(0, 0))
    var new = _flat(_c(0, 0))
    left[0] = _c(1000, 0)
    new[0] = _c(100, 0)
    left[H_PLUS] = _c(1000, 0)
    new[H_PLUS] = _c(100, 0)
    left[1] = _c(0, 1000)
    new[1] = _c(0, 50)
    var fake = _one(_facts(1000, 1000), left, new)
    var k = _key_of(fake, ScoreConfig.default())
    # Slot 0: (100000 - 10000) * 31; the H+ slot: 90000 * 1; slot 1, memory:
    # (50000 - 10000) * 30.
    assert_equal(k.slack(), UInt128(2_790_000 + 90_000 + 1_200_000))
    assert_true(k.memory_unsafe())
    # An overshoot within the tolerance is none.
    var within = _flat(_c(0, 0))
    within[0] = _c(1000, 0)
    var f2 = _one(_facts(1000, 1000), within, _flat(_c(0, 0)))
    f2.entries[0].new[0] = _c(10, 0)
    assert_equal(_key_of(f2, ScoreConfig.default()).slack(), UInt128(0))
    assert_false(_key_of(f2, ScoreConfig.default()).memory_unsafe())


# Catches: a warm lease held to the cold miss factor or a cold or retried lease
# held to the warm one: 13/10 against 163/100 of the new memory over the load.
def test_memory_miss_factor_by_cold_and_retry() raises:
    var new = _flat(_c(0, 0))
    new[0] = _c(0, 760)
    var warm = _Fake(_lease())
    warm.add("a", _flat(_c(0, 0)), new, _facts(1000, 1000))
    var cold = _Fake(LeaseFacts(lease=LeaseId.new(1, 2), cold=True, retry=False))
    cold.add("a", _flat(_c(0, 0)), new, _facts(1000, 1000))
    var retry = _Fake(LeaseFacts(lease=LeaseId.new(1, 2), cold=False, retry=True))
    retry.add("a", _flat(_c(0, 0)), new, _facts(1000, 1000))
    # 760 * 13 / 10 = 988 fits; 760 * 163 / 100 = 1239 does not.
    assert_false(_key_of(warm, ScoreConfig.default()).memory_unsafe())
    assert_true(_key_of(cold, ScoreConfig.default()).memory_unsafe())
    assert_true(_key_of(retry, ScoreConfig.default()).memory_unsafe())
    var edge = _flat(_c(0, 0))
    edge[0] = _c(0, 770)
    var over = _Fake(_lease())
    over.add("a", _flat(_c(0, 0)), edge, _facts(1000, 1000))
    # 770 * 13 / 10 = 1001, rounded up.
    assert_true(_key_of(over, ScoreConfig.default()).memory_unsafe())


# Catches: a concentrated key at exactly its share (250 of 1000 millicores at
# 25%) or one that is not at one millicore above.
def test_concentrated_at_the_key_share_edge() raises:
    var facts = _facts(1000, 1000)
    facts.same_key_millis = 200
    facts.new_key_millis = 50
    var at = _one(facts, _flat(_c(0, 0)), _flat(_c(0, 0)))
    assert_false(_key_of(at, ScoreConfig.default()).concentrated())
    facts.new_key_millis = 51
    var above = _one(facts, _flat(_c(0, 0)), _flat(_c(0, 0)))
    assert_true(_key_of(above, ScoreConfig.default()).concentrated())


# Catches: a worker distrusted by only one of the two causes, or by neither.
def test_distrusted_by_fallback_or_measured_above() raises:
    var f = _facts(1000, 1000)
    var none = _one(f, _flat(_c(0, 0)), _flat(_c(0, 0)))
    assert_false(_key_of(none, ScoreConfig.default()).distrusted())
    f.fallback = True
    var fb = _one(f, _flat(_c(0, 0)), _flat(_c(0, 0)))
    assert_true(_key_of(fb, ScoreConfig.default()).distrusted())
    f.fallback = False
    f.measured_above_predicted = True
    var m = _one(f, _flat(_c(0, 0)), _flat(_c(0, 0)))
    assert_true(_key_of(m, ScoreConfig.default()).distrusted())


# Catches: a headroom that reads a slot beyond the first five, that is not the
# smallest, or that saturates below zero.
def test_near_headroom_reads_the_first_five_slots() raises:
    var left = _flat(_c(0, 0))
    left[2] = _c(900, 0)
    left[5] = _c(1000, 0)
    left[6] = _c(3000, 0)
    var fake = _one(_facts(1000, 1000), left, _flat(_c(0, 0)))
    var k = _key_of(fake, ScoreConfig.default())
    assert_true(k.near_headroom_millis() == Int128(100))
    assert_equal(k.cpu_capacity_millis(), UInt64(1000))
    left[4] = _c(1500, 0)
    var over = _one(_facts(1000, 1000), left, _flat(_c(0, 0)))
    assert_true(_key_of(over, ScoreConfig.default()).near_headroom_millis() == Int128(-500))
    assert_equal(
        _key_of(fake, ScoreConfig.default()).hash(),
        tie_hash(LeaseId.new(1, 2), _w("a")),
    )
    assert_equal(_key_of(fake, ScoreConfig.default()).worker().as_str(), "a")


def _fit_fake(fit_minutes: UInt8) -> _Fake:
    """One worker of 1000 and 1000: CPU load 200 at slot 0 and 600 at slot 1,
    300 after, a new lease of 100 CPU, no memory."""
    var left = _flat(_c(300, 0))
    left[0] = _c(200, 0)
    left[1] = _c(600, 0)
    var f = _facts(1000, 1000)
    f.fit_minutes = fit_minutes
    return _one(f, left, _flat(_c(100, 0)))


# Catches: a squared fit that is not the weighted sum of 2 * min^2 + b *
# (max - min)^2 over the fit slots, and a fit-minute count that is not clamped
# to 1 and to the horizon.
def test_squared_fit_by_hand_and_the_fit_slots_clamp() raises:
    var cfg = ScoreConfig.default()
    var two = UInt128(31) * _sq(700_000, 1_000_000, 1) + UInt128(30) * _sq(300_000, 1_000_000, 1)
    assert_equal(_key_of(_fit_fake(2), cfg).fit(), two)
    var one = UInt128(31) * _sq(700_000, 1_000_000, 1)
    assert_equal(_key_of(_fit_fake(1), cfg).fit(), one)
    assert_equal(_key_of(_fit_fake(0), cfg).fit(), one)
    assert_equal(_key_of(_fit_fake(255), cfg).fit(), _key_of(_fit_fake(30), cfg).fit())
    assert_true(_key_of(_fit_fake(30), cfg).fit() != _key_of(_fit_fake(29), cfg).fit())


# Catches: a flat fit over one minute that differs from the squared fit of the
# same figures, or that reads a slot beyond the first.
def test_flat_fit_of_one_minute_equals_the_squared_fit() raises:
    var flat = ScoreConfig.default().with_fit(FitShape.Flat)
    var squared = ScoreConfig.default()
    assert_equal(_key_of(_fit_fake(1), flat).fit(), _key_of(_fit_fake(1), squared).fit())
    assert_equal(_key_of(_fit_fake(1), flat).fit(), UInt128(31) * _sq(700_000, 1_000_000, 1))


# Catches: a flat fit that is not the squared fit of the mean charge and mean
# load over the fit slots, times the sum of their weights.
def test_flat_fit_by_hand_over_two_minutes() raises:
    var flat = ScoreConfig.default().with_fit(FitShape.Flat)
    # The mean load is 400, the new lease 100: leftover 500000 of CPU, all of
    # the memory; the weights of the two slots are 31 and 30.
    assert_equal(_key_of(_fit_fake(2), flat).fit(), UInt128(61) * _sq(500_000, 1_000_000, 1))
    assert_true(_key_of(_fit_fake(2), flat).fit() != _key_of(_fit_fake(2), ScoreConfig.default()).fit())


# Catches: a linear fit that squares the leftovers, drops the balance term, or
# reads a slot beyond the fit minutes.
def test_linear_fit_by_hand_on_one_slot() raises:
    var left = _flat(_c(900, 0))
    left[0] = _c(300, 0)
    var f = _facts(1000, 1000)
    var fake = _one(f, left, _flat(_c(200, 0)))
    var one = ScoreConfig.default().with_fit(FitShape.Linear)
    # Leftover 500000 of CPU and 1000000 of memory, weight 31, balance 1.
    assert_equal(_key_of(fake, one).fit(), UInt128(31) * UInt128(2 * 500_000 + 500_000))
    var two = ScoreConfig.new(2, 10_000, 250_000).value().with_fit(FitShape.Linear)
    assert_equal(_key_of(fake, two).fit(), UInt128(31) * UInt128(2 * 500_000 + 2 * 500_000))
    var none = ScoreConfig.new(0, 10_000, 250_000).value().with_fit(FitShape.Linear)
    assert_equal(_key_of(fake, none).fit(), UInt128(31) * UInt128(2 * 500_000))


# Catches: a choice or an explanation made out of no candidate, and the empty
# model asked for a worker.
def test_no_candidate_is_no_choice() raises:
    var m = SlotLoad(_lease())
    var s = Scorer.default()
    var empty = List[WorkerId]()
    assert_false(Bool(s.choose_among(m, empty)))
    assert_false(Bool(s.choose_explained(m, empty)))
    assert_false(Bool(s.choose(m, empty)))
    assert_equal(s.evaluations(), UInt64(0))


def main() raises:
    test_slot_host_of_sets_the_capacity_and_the_new_key_millis()
    test_slot_load_starts_empty_and_returns_its_lease()
    test_slot_load_insert_keeps_one_entry_per_worker()
    test_slot_load_finds_workers_inserted_out_of_order()
    test_a_scorer_on_a_slot_load_ranks_as_on_the_same_figures_through_a_fake()
    test_explained_equality_on_each_field()
    test_decided_by_equality_order_and_text()
    test_pack_order_and_text()
    test_pack_of_against_the_limit()
    test_fit_shape_default_equality_and_text()
    test_lease_facts_equality_on_each_field()
    test_host_facts_equality_on_each_field()
    test_score_config_equality_on_each_field()
    test_score_config_new_range_and_the_pack_limit_cap()
    test_score_config_of_brings_each_flag_into_range()
    test_score_key_accessors_return_their_fields()
    test_score_key_order_on_each_field()
    test_score_key_order_is_field_by_field()
    test_score_key_decided_by_names_the_first_difference()
    test_same_primary_keys_ignores_only_the_tie_breaks()
    test_weight_of_every_slot()
    test_residual_at_the_capacity_and_beyond()
    test_fnv1a_and_tie_hash_figures()
    test_a_scorer_counts_sixty_four_evaluations_per_worker()
    test_the_default_scorer_has_the_default_config()
    test_slack_is_the_weighted_overshoot_beyond_the_tolerance()
    test_memory_miss_factor_by_cold_and_retry()
    test_concentrated_at_the_key_share_edge()
    test_distrusted_by_fallback_or_measured_above()
    test_near_headroom_reads_the_first_five_slots()
    test_squared_fit_by_hand_and_the_fit_slots_clamp()
    test_flat_fit_of_one_minute_equals_the_squared_fit()
    test_flat_fit_by_hand_over_two_minutes()
    test_linear_fit_by_hand_on_one_slot()
    test_no_candidate_is_no_choice()
    print("test_score_model: PASS")
