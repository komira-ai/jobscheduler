# =============================================================================
# test_load_reference.mojo: the load reference against the figures of the
# placement-by-load design, worked by hand.
#
# The port of crates/js-sched/tests/load_reference.rs: the tests
# the_tie_break_hash_is_length_prefixed_fnv_1a,
# a_worker_is_planned_to_a_tenth_over_its_cores,
# room_is_what_the_load_does_not_decide,
# the_slack_zone_is_used_only_when_no_worker_fits_inside_a_hundred_percent,
# the_fit_prefers_the_worker_that_leaves_about_a_third_of_its_cores,
# a_worker_concentrated_on_the_key_is_ranked_below_one_that_is_not,
# ties_go_to_fewer_leases_then_the_larger_worker,
# identical_workers_are_told_apart_by_the_hash_of_lease_and_worker,
# a_blocked_head_holds_the_worker_it_would_leave_least_full,
# the_held_worker_is_picked_again_every_round_by_the_least_ratio,
# an_action_that_owns_a_worker_whole_is_not_scored,
# the_limit_is_rounded_down_to_a_millicore,
# a_tie_goes_to_the_larger_headroom_before_the_hash,
# a_worker_within_the_pack_limit_comes_before_one_past_it,
# past_the_pack_limit_the_least_full_worker_comes_first,
# a_worker_exactly_at_the_pack_limit_is_within_it and
# memory_binds_the_pack_limit_when_it_is_the_larger_share.
#
# The fleet simulations hold the scheduler to the reference, so a reference that
# bends the same way the scheduler does would pass them. Each test fixes one rule
# of the document on a small fleet whose answer is computed from the document's
# formulas, with no call into the scheduler. The cases are all flat, as the
# reference is: every request asks for cores only, and no worker measures.
#
# Differences from the Rust tests: the reference is `js_sched.testing_reference`;
# a placement answers an `Optional[Int]` that `_placed` and `_refused` check.
#
# Catches: FNV-1a with the wrong basis or prime, a length prefix of another
# width or byte order; a limit taken as the capacity or applied twice; room that
# ignores a worker held whole, GPUs or VM slots; key 1 missing or after the fit;
# a fit that does not square; the key share ignored, strict where the document
# says "exceed", or another share than a quarter; the tie-breaks missing or in
# the wrong order; a hash over the wrong lease number; a blocked head that holds
# nothing, the most loaded worker, or a worker that still takes later work; an
# action at the whole host's memory scored or placed beside another lease; the
# limit rounded up; the pack limit missing, after the fit, a strict boundary,
# reading cores only or averaging the shares.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.testing_reference import (
    Ask,
    Host,
    HostLease,
    Placer,
    bytes_of,
    fnv1a,
    tie_hash,
)
from js_types.sched import OperationId, Resources, WorkKey, WorkerId

comptime GIB: UInt64 = 1 << 30
comptime _BASIS: UInt64 = 0xCBF29CE484222325
comptime _FNV_A: UInt64 = 0xAF63DC4C8601EC8C
comptime _FNV_FOOBAR: UInt64 = 0x85944171F73967E8
comptime _TIE_1_2_W1: UInt64 = 0x922EFE9B031DCE50


def _key(n: UInt64) -> WorkKey:
    return WorkKey.new("main", "k" + String(n))


def _rep(value: UInt64, count: Int) -> List[UInt64]:
    var out = List[UInt64]()
    for _ in range(count):
        out.append(value)
    return out^


def _host(name: String, cores: UInt64, gib: UInt64, charged: List[UInt64]) raises -> Host:
    """A worker of `cores` cores and `gib` GiB holding a lease of each of
    `charged` millicores, every lease of its own key."""
    var capacity = Resources.new(cores * 1_000, gib * GIB)
    var leases = List[HostLease]()
    for i in range(len(charged)):
        leases.append(HostLease(_key(1_000 + UInt64(i)), charged[i]))
    return Host(WorkerId.new(name), capacity^, 0, 0, False, leases^)


def _host_of_key(
    name: String, cores: UInt64, shared: WorkKey, charged: List[UInt64]
) raises -> Host:
    """A worker whose leases are all of `shared`."""
    var capacity = Resources.new(cores * 1_000, 32 * GIB)
    var leases = List[HostLease]()
    for cpu in charged:
        leases.append(HostLease(shared.copy(), cpu))
    return Host(WorkerId.new(name), capacity^, 0, 0, False, leases^)


def _cores(millis: UInt64) -> Resources:
    return Resources.new(millis, GIB)


def _hosts2(var a: Host, var b: Host) -> List[Host]:
    var out = List[Host]()
    out.append(a^)
    out.append(b^)
    return out^


def _hosts3(var a: Host, var b: Host, var c: Host) -> List[Host]:
    var out = _hosts2(a^, b^)
    out.append(c^)
    return out^


def _hosts4(var a: Host, var b: Host, var c: Host, var d: Host) -> List[Host]:
    var out = _hosts3(a^, b^, c^)
    out.append(d^)
    return out^


def _idx(a: Int) -> List[Int]:
    var out = List[Int]()
    out.append(a)
    return out^


def _idx2(a: Int, b: Int) -> List[Int]:
    var out = _idx(a)
    out.append(b)
    return out^


def _idx3(a: Int, b: Int, c: Int) -> List[Int]:
    var out = _idx2(a, b)
    out.append(c)
    return out^


def _placer(var hosts: List[Host], next_seq: UInt64) raises -> Placer:
    return Placer(hosts^, 1, next_seq)


def _placer_unpacked(var hosts: List[Host], next_seq: UInt64) raises -> Placer:
    """A round whose pack limit is out of the way: every share a test reaches is
    within it. For the tests of keys that cross 50% of a worker only
    incidentally."""
    return Placer(hosts^, 1, next_seq).with_pack_limit(1_000_000)


def _place(
    mut p: Placer,
    operation: UInt64,
    key: WorkKey,
    resources: Resources,
    pool: Int,
    candidates: List[Int],
) -> Optional[Int]:
    """Places the request `operation` of `key` for `resources` among
    `candidates` of `pool`."""
    return p.place(
        Ask(OperationId(operation), key.copy(), resources.copy(), pool, candidates.copy())
    )


def _placed(got: Optional[Int], want: Int) raises:
    assert_true(Bool(got), "a worker is chosen")
    assert_equal(got.value(), want)


def _refused(got: Optional[Int]) raises:
    assert_false(Bool(got), "no worker admits it")


def _held_of(p: Placer, operation: UInt64) raises -> WorkerId:
    var got = p.held_by(OperationId(operation))
    assert_true(Bool(got), "the head holds a worker")
    return got.value().copy()


def test_the_tie_break_hash_is_length_prefixed_fnv_1a() raises:
    # The standard FNV-1a vectors.
    assert_equal(fnv1a(bytes_of("")), _BASIS)
    assert_equal(fnv1a(bytes_of("a")), _FNV_A)
    assert_equal(fnv1a(bytes_of("foobar")), _FNV_FOOBAR)
    # The lease `1-2` and the worker `w1`, each preceded by its length as a `u32`
    # in little-endian bytes (computed here from the document's encoding).
    assert_equal(tie_hash(1, 2, WorkerId.new("w1")), _TIE_1_2_W1)


def test_a_worker_is_planned_to_a_tenth_over_its_cores() raises:
    var full = _host("a", 10, 32, _rep(1_000, 10))
    assert_equal(full.cpu_limit(), UInt64(11_000))
    assert_equal(full.left(), UInt64(10_000))
    assert_true(full.admits(_cores(1_000)), "10 + 1 cores fills it exactly")
    assert_false(full.admits(_cores(1_001)), "a millicore more is refused")
    # Ten leases of 100 millicores are charged a core each.
    var light = _host("a", 10, 32, _rep(100, 10))
    assert_equal(light.left(), UInt64(10_000))
    assert_false(light.admits(_cores(2_000)))
    assert_true(light.admits(_cores(100)), "which is a core: 11 of 11")
    # A worker of half a core: the floor is cut to its cores.
    var leases = List[HostLease]()
    leases.append(HostLease(_key(1), 500))
    var tiny = Host(WorkerId.new("t"), Resources.new(500, GIB), 0, 0, False, leases^)
    assert_equal(tiny.left(), UInt64(500))
    assert_equal(tiny.cpu_limit(), UInt64(550))
    assert_false(tiny.admits(Resources.new(500, 0)), "1000 > 550")


def test_room_is_what_the_load_does_not_decide() raises:
    var capacity = Resources.new(8_000, 16 * GIB).with_gpus(2).with_vms(1)
    var h = Host(WorkerId.new("a"), capacity.copy(), 1, 1, False, List[HostLease]())
    assert_true(h.has_room(_cores(1_000).with_gpus(1)))
    assert_false(h.has_room(_cores(1_000).with_gpus(2)), "one GPU is booked")
    assert_false(h.has_room(_cores(1_000).with_vms(1)), "the VM slot is booked")
    assert_false(h.has_room(Resources.new(9_000, GIB)), "more cores than it has")
    assert_false(h.has_room(Resources.new(1_000, 17 * GIB)), "more memory")
    # The whole host's memory runs alone.
    var whole = Resources.new(1_000, 16 * GIB)
    assert_true(h.has_room(whole))
    h.book(_key(1), _cores(1_000))
    assert_false(h.has_room(whole), "a lease is already there")
    var alone = Host(WorkerId.new("b"), capacity.copy(), 0, 0, False, List[HostLease]())
    alone.book(_key(2), whole)
    assert_false(alone.has_room(_cores(1_000)), "nothing beside it")


def test_the_slack_zone_is_used_only_when_no_worker_fits_inside_a_hundred_percent() raises:
    # This test is about key 1 and its workers pass 50% of their cores on the
    # way, so the pack limit (which would put the emptier worker first) is placed
    # out of the way.
    var k = _key(1)
    # 10-core workers. `a` is at 9 cores: a lease of 2 takes it to 11 (110%),
    # which the predicate admits and the score avoids while `b` (empty) takes it
    # inside 100%.
    var p = _placer_unpacked(
        _hosts2(_host("a", 10, 32, _rep(9_000, 1)), _host("b", 10, 32, List[UInt64]())), 0
    )
    _placed(_place(p, 1, k, _cores(2_000), 0, _idx2(0, 1)), 1)
    # With `b` at 9 cores too, both would be at 110%: the slack is used, nothing
    # tells them apart but the hash, and `a` wins it for lease 1-0.
    var p2 = _placer_unpacked(
        _hosts2(_host("a", 10, 32, _rep(9_000, 1)), _host("b", 10, 32, _rep(9_000, 1))), 0
    )
    _placed(_place(p2, 1, k, _cores(2_000), 0, _idx2(0, 1)), 0)
    # An overshoot of 50 millicores, half the tolerance: `a` at 9.05 cores plus a
    # core is 10.05. Key 1 is 0 for both, and the fit prefers the fuller `a`.
    var p3 = _placer_unpacked(
        _hosts2(_host("a", 10, 32, _rep(9_050, 1)), _host("b", 10, 32, List[UInt64]())), 0
    )
    _placed(_place(p3, 1, k, _cores(1_000), 0, _idx2(0, 1)), 0)
    # An overshoot of 150: past the tolerance, so `b` wins on key 1.
    var p4 = _placer_unpacked(
        _hosts2(_host("a", 10, 32, _rep(9_150, 1)), _host("b", 10, 32, List[UInt64]())), 0
    )
    _placed(_place(p4, 1, k, _cores(1_000), 0, _idx2(0, 1)), 1)


def test_the_fit_prefers_the_worker_that_leaves_about_a_third_of_its_cores() raises:
    # 10 cores each, a lease of 1 core: after it the leftovers are 70%, 40% and
    # 20%, with scores 2(.49) + .09 = 1.07, 2(.16) + .36 = .68 and 2(.04) + .64 =
    # .72. Two of the workers pass 50% of their cores on the way: the test is
    # about the fit alone, so the pack limit is placed out of the way.
    var hosts = _hosts3(
        _host("a", 10, 32, _rep(2_000, 1)),
        _host("b", 10, 32, _rep(5_000, 1)),
        _host("c", 10, 32, _rep(7_000, 1)),
    )
    var p = _placer_unpacked(hosts^, 0)
    _placed(_place(p, 1, _key(1), _cores(1_000), 0, _idx3(0, 1, 2)), 1)


def test_a_worker_concentrated_on_the_key_is_ranked_below_one_that_is_not() raises:
    var shared = _key(7)
    # 10-core workers. `a` holds three leases of the key (3 cores); another core
    # makes 4, 40% of 10 cores, past 25%. `b` is emptier and holds none of it.
    # The fit prefers `a` (leftover 60%: .88) to `b` (80%: 1.32); the share puts
    # `b` first.
    var a = _host_of_key("a", 10, shared, _rep(1_000, 3))
    var b = _host("b", 10, 32, _rep(1_000, 1))
    var p = _placer(_hosts2(a^, b^), 0)
    _placed(_place(p, 1, shared, _cores(1_000), 0, _idx2(0, 1)), 1)
    # 10-core workers. `a` holds 1.5 cores of the key, so 2.5 cores with the new
    # one are exactly 25% and not concentrated; `b` holds 1.6, so 2.6 cores (26%)
    # are. `b` is the slightly fuller and the fit prefers it, but only `b` is
    # concentrated: `a` wins.
    var a2 = _host_of_key("a", 10, shared, _rep(1_500, 1))
    var b2 = _host_of_key("b", 10, shared, _rep(1_600, 1))
    var p2 = _placer(_hosts2(a2^, b2^), 0)
    _placed(_place(p2, 1, shared, _cores(1_000), 0, _idx2(0, 1)), 0)


def test_ties_go_to_fewer_leases_then_the_larger_worker() raises:
    # `a`: 10 cores with one lease of 1 core, `b`: 20 cores with one of 3: a lease
    # of a core leaves each at 80%. Keys 1 to 5 tie and the leases (1 each); the
    # larger, `b`.
    var p = _placer(
        _hosts2(_host("a", 10, 32, _rep(1_000, 1)), _host("b", 20, 32, _rep(3_000, 1))), 0
    )
    _placed(_place(p, 1, _key(1), _cores(1_000), 0, _idx2(0, 1)), 1)
    # `a`: 10 cores with one lease of 2 cores, `b`: 20 cores with three leases of
    # 1, 1 and 3 cores: each at 70% after a core, but `a` holds fewer leases and
    # wins though `b` is the larger.
    var charged = List[UInt64]()
    charged.append(1_000)
    charged.append(1_000)
    charged.append(3_000)
    var a = _host("a", 10, 32, _rep(2_000, 1))
    var b = _host("b", 20, 32, charged)
    var p2 = _placer(_hosts2(a^, b^), 0)
    _placed(_place(p2, 1, _key(1), _cores(1_000), 0, _idx2(0, 1)), 0)


def _fresh() raises -> List[Host]:
    return _hosts4(
        _host("a", 64, 64, List[UInt64]()),
        _host("b", 64, 64, List[UInt64]()),
        _host("c", 64, 64, List[UInt64]()),
        _host("d", 64, 64, List[UInt64]()),
    )


def test_identical_workers_are_told_apart_by_the_hash_of_lease_and_worker() raises:
    var ab = List[Int]()
    ab.append(0)
    ab.append(1)
    ab.append(1)
    ab.append(0)
    for n in range(len(ab)):
        var p = _placer(_fresh(), UInt64(n))
        _placed(_place(p, 1, _key(1), _cores(1_000), 0, _idx2(0, 1)), ab[n])
    var cd = List[Int]()
    cd.append(2)
    cd.append(2)
    cd.append(3)
    cd.append(2)
    for n in range(len(cd)):
        var p = _placer(_fresh(), UInt64(n))
        _placed(_place(p, 1, _key(1), _cores(1_000), 0, _idx2(2, 3)), cd[n])
    # Within one round the second grant is numbered one after the first: lease
    # 1-0 goes among `c` and `d` to `c`, then lease 1-1 among `a` and `b` to `b`
    # (it would be `a` if the number did not advance).
    var p = _placer(_fresh(), 0)
    _placed(_place(p, 1, _key(1), _cores(1_000), 0, _idx2(2, 3)), 2)
    _placed(_place(p, 2, _key(2), _cores(1_000), 0, _idx2(0, 1)), 1)


def test_a_blocked_head_holds_the_worker_it_would_leave_least_full() raises:
    # 10-core workers (limit 11 cores): `a` at 5, `b` at 6, `c` at 5.5. A request
    # for 6.5 cores is refused by all: 11.5, 12.5 and 12 cores.
    var hosts = _hosts3(
        _host("a", 10, 32, _rep(5_000, 1)),
        _host("b", 10, 32, _rep(6_000, 1)),
        _host("c", 10, 32, _rep(5_500, 1)),
    )
    var p = _placer(hosts^, 0)
    var big = _cores(6_500)
    _refused(_place(p, 1, _key(1), big, 0, _idx3(0, 1, 2)))
    # The head holds `a` (ratio 1.15, the least of 1.15, 1.25 and 1.2).
    assert_equal(_held_of(p, 1), WorkerId.new("a"))
    # A small request behind it does not go to `a`, though `a` has the most room:
    # of `b` and `c` it goes to `c` on the fit (leftovers 30% and 35%: .67 and
    # .6675).
    _placed(_place(p, 2, _key(2), _cores(1_000), 0, _idx3(0, 1, 2)), 2)
    # A second blocked request of the pool holds nothing more.
    _refused(_place(p, 3, _key(3), big, 0, _idx3(0, 1, 2)))
    assert_equal(p.hold_count(), 1)
    # A blocked request of another pool holds its own worker, never `a`: of `b`
    # (1.25) and `c` (now at 6.5 cores: 1.3) it is `b`.
    _refused(_place(p, 4, _key(4), big, 1, _idx3(0, 1, 2)))
    assert_equal(_held_of(p, 4), WorkerId.new("b"))


def _held_after(a_charged: UInt64, b_charged: UInt64) raises -> WorkerId:
    var hosts = _hosts2(_host("a", 10, 32, _rep(a_charged, 1)), _host("b", 10, 32, _rep(b_charged, 1)))
    var p = Placer(hosts^, 1, 0)
    _refused(_place(p, 1, _key(1), _cores(6_500), 0, _idx2(0, 1)))
    return _held_of(p, 1)


def test_the_held_worker_is_picked_again_every_round_by_the_least_ratio() raises:
    # 10-core workers; a request for 6.5 cores. `b` is the best, at 11.2 / 10 =
    # 1.12 (refused: above 1.1). `a` at 5.7 cores is 12.2 / 10 = 1.22, exactly 0.1
    # over, where the old rule kept the worker held before.
    assert_equal(_held_after(5_700, 4_700), WorkerId.new("b"))  # exactly a tenth: it moves
    assert_equal(_held_after(5_701, 4_700), WorkerId.new("b"))  # past a tenth: it moves
    assert_equal(_held_after(5_000, 4_700), WorkerId.new("b"))  # a little worse: it moves
    # The worker held before still wins when it is the least full, and a tie goes
    # to the first by name.
    assert_equal(_held_after(4_600, 4_700), WorkerId.new("a"))
    assert_equal(_held_after(4_700, 4_700), WorkerId.new("a"))
    # A worker the head cannot run on is not held.
    var hosts = _hosts2(_host("a", 10, 32, _rep(5_700, 1)), _host("b", 10, 32, _rep(4_700, 1)))
    var p = Placer(hosts^, 1, 0)
    _refused(_place(p, 1, _key(1), _cores(6_500), 0, _idx(1)))
    assert_equal(_held_of(p, 1), WorkerId.new("b"))


def test_an_action_that_owns_a_worker_whole_is_not_scored() raises:
    # `a` has 8 GiB, `b` and `c` have 32, all empty and alike but in memory. A
    # request for 8 GiB owns `a` whole and shares `b` and `c`: only those are
    # scored, and they tie to the last tie-break, the hash of lease 1-0, which `c`
    # wins over `b`. (Scored with `a`, `a` would win it.)
    var req = Resources.new(1_000, 8 * GIB)
    var hosts = _hosts3(
        _host("a", 10, 8, List[UInt64]()),
        _host("b", 10, 32, List[UInt64]()),
        _host("c", 10, 32, List[UInt64]()),
    )
    var p = _placer(hosts^, 0)
    _placed(_place(p, 1, _key(1), req, 0, _idx3(0, 1, 2)), 2)
    # A single worker that stays shared is taken as it is, though others would be
    # owned.
    var hosts2 = _hosts2(_host("a", 10, 8, List[UInt64]()), _host("b", 10, 32, _rep(3_000, 1)))
    var p2 = _placer(hosts2^, 0)
    _placed(_place(p2, 1, _key(1), req, 0, _idx2(0, 1)), 1)
    # With `a` and `d` (both 8 GiB) it owns either: the first by name.
    var hosts3 = _hosts2(_host("a", 10, 8, List[UInt64]()), _host("d", 10, 8, List[UInt64]()))
    var p3 = _placer(hosts3^, 0)
    _placed(_place(p3, 1, _key(1), req, 0, _idx2(0, 1)), 0)
    # And nothing is placed beside it.
    _refused(_place(p3, 2, _key(2), _cores(1_000), 0, _idx(0)))


def test_the_limit_is_rounded_down_to_a_millicore() raises:
    var half = Host(
        WorkerId.new("h"), Resources.new(505, GIB), 0, 0, False, List[HostLease]()
    )
    assert_equal(half.cpu_limit(), UInt64(555))
    # An empty worker of 505 millicores charges a lease its 505 (the floor is cut
    # to its cores): 505 <= 555.
    assert_true(half.admits(Resources.new(505, 0)))
    var leases = List[HostLease]()
    leases.append(HostLease(_key(1), 5_000))
    leases.append(HostLease(_key(2), 5_005))
    var odd = Host(WorkerId.new("o"), Resources.new(10_005, 32 * GIB), 0, 0, False, leases^)
    assert_equal(odd.cpu_limit(), UInt64(11_005))
    assert_equal(odd.left(), UInt64(10_005))
    assert_true(odd.admits(Resources.new(1_000, GIB)), "11,005 fills it")
    assert_false(odd.admits(Resources.new(1_001, GIB)), "11,006 is past it")


def test_a_tie_goes_to_the_larger_headroom_before_the_hash() raises:
    for n in range(4):
        var p = _placer(
            _hosts2(_host("a", 10, 32, _rep(9_050, 1)), _host("b", 10, 32, _rep(9_000, 1))),
            UInt64(n),
        )
        _placed(_place(p, 1, _key(1), _cores(1_000), 0, _idx2(0, 1)), 1)


def test_a_worker_within_the_pack_limit_comes_before_one_past_it() raises:
    # 10-core workers. `a` holds 5 cores, 6 of 10 cores with the request (past
    # 50%); `b` is empty, 1 of 10. The fit prefers the fuller `a`.
    var k = _key(1)
    var p = _placer(
        _hosts2(_host("a", 10, 32, _rep(5_000, 1)), _host("b", 10, 32, List[UInt64]())), 0
    )
    _placed(_place(p, 1, k, _cores(1_000), 0, _idx2(0, 1)), 1)
    # With `a` at 4 cores the request takes it to 5 of 10, within: the fit packs
    # `a`.
    var p2 = _placer(
        _hosts2(_host("a", 10, 32, _rep(4_000, 1)), _host("b", 10, 32, List[UInt64]())), 0
    )
    _placed(_place(p2, 1, k, _cores(1_000), 0, _idx2(0, 1)), 0)


def test_past_the_pack_limit_the_least_full_worker_comes_first() raises:
    # 10-core workers at 8.5, 8.2 and 8.9 cores: 9.5, 9.2 and 9.9 with the
    # request, all past 50% and inside 100%. The fit prefers the fullest, `c`; the
    # least full is `b`.
    var hosts = _hosts3(
        _host("a", 10, 32, _rep(8_500, 1)),
        _host("b", 10, 32, _rep(8_200, 1)),
        _host("c", 10, 32, _rep(8_900, 1)),
    )
    var p = _placer(hosts^, 0)
    _placed(_place(p, 1, _key(1), _cores(1_000), 0, _idx3(0, 1, 2)), 1)
    # The share is a share of the worker's own capacity: a 20-core worker at 17
    # cores (18 of 20: 90%) is less full than a 10-core worker at 8.5 (9.5 of 10:
    # 95%).
    var hosts2 = _hosts2(_host("a", 10, 32, _rep(8_500, 1)), _host("b", 20, 32, _rep(17_000, 1)))
    var p2 = _placer(hosts2^, 0)
    _placed(_place(p2, 1, _key(1), _cores(1_000), 0, _idx2(0, 1)), 1)


def test_a_worker_exactly_at_the_pack_limit_is_within_it() raises:
    # `b` at 4 cores is exactly 5 of 10 with the request; `a` at 4.001 is 5.001,
    # past. The fit prefers the fuller `a`; only the limit puts `b` first.
    var hosts = _hosts2(_host("a", 10, 32, _rep(4_001, 1)), _host("b", 10, 32, _rep(4_000, 1)))
    var p = _placer(hosts^, 0)
    _placed(_place(p, 1, _key(1), _cores(1_000), 0, _idx2(0, 1)), 1)


def _mem(name: String, cpu: List[UInt64], gib: UInt64) raises -> Host:
    return _host(name, 10, 10, cpu).with_booked_memory(gib * GIB)


def test_memory_binds_the_pack_limit_when_it_is_the_larger_share() raises:
    # 10 cores and 10 GiB each; the request is a core and a GiB. `a`: 4 cores
    # booked, 5 of 10 with the request (50%), and 8 GiB booked, 9 of 10 (90%):
    # past on memory. `b`: 1 core (20%) and 0 GiB (10%): within. The fit prefers
    # `a` (memory is not charged to it, so the fuller cores win); the limit puts
    # `b` first.
    var p = _placer(_hosts2(_mem("a", _rep(4_000, 1), 8), _mem("b", _rep(1_000, 1), 0)), 0)
    _placed(_place(p, 1, _key(1), _cores(1_000), 0, _idx2(0, 1)), 1)
    # Both past: `a` is 85% on cores (7.5 booked, 8.5 with the request) and 10% on
    # memory; `b` is 20% on cores and 90% on memory. `b` looks least full by
    # cores, but its binding share, 90%, is more than `a`'s, 85%: `a` first.
    var p2 = _placer(_hosts2(_mem("a", _rep(7_500, 1), 0), _mem("b", _rep(1_000, 1), 8)), 0)
    _placed(_place(p2, 1, _key(2), _cores(1_000), 0, _idx2(0, 1)), 0)


def main() raises:
    test_the_tie_break_hash_is_length_prefixed_fnv_1a()
    test_a_worker_is_planned_to_a_tenth_over_its_cores()
    test_room_is_what_the_load_does_not_decide()
    test_the_slack_zone_is_used_only_when_no_worker_fits_inside_a_hundred_percent()
    test_the_fit_prefers_the_worker_that_leaves_about_a_third_of_its_cores()
    test_a_worker_concentrated_on_the_key_is_ranked_below_one_that_is_not()
    test_ties_go_to_fewer_leases_then_the_larger_worker()
    test_identical_workers_are_told_apart_by_the_hash_of_lease_and_worker()
    test_a_blocked_head_holds_the_worker_it_would_leave_least_full()
    test_the_held_worker_is_picked_again_every_round_by_the_least_ratio()
    test_an_action_that_owns_a_worker_whole_is_not_scored()
    test_the_limit_is_rounded_down_to_a_millicore()
    test_a_tie_goes_to_the_larger_headroom_before_the_hash()
    test_a_worker_within_the_pack_limit_comes_before_one_past_it()
    test_past_the_pack_limit_the_least_full_worker_comes_first()
    test_a_worker_exactly_at_the_pack_limit_is_within_it()
    test_memory_binds_the_pack_limit_when_it_is_the_larger_share()
    print("test_load_reference: PASS")
