# =============================================================================
# test_cost.mojo: the drain cost order and the tail a reserved host drains to:
# `drain_cost`, `tail` and `fits_in_tail`.
#
# The ported tests of crates/js-whole/src/cost.rs, in its order: `smallest_
# latest_end_bound_wins`, `tie_on_bound_takes_fewest_leases`, `tie_again_takes_
# lowest_id`, `idle_host_costs_zero_and_beats_all`, `a_bound_already_passed_
# costs_zero_without_underflow`, `full_ties_across_many_hosts_order_by_lease_
# count_then_id`, `the_earlier_provider_breaks_a_tie_of_drain_cost_before_the_
# host_id`, `no_hosts_no_candidates`, `with_no_estimates_every_old_case_gives_
# the_old_order_and_waits` (with its oracle, the order of the code before the
# tail rule, written out below), `a_host_with_no_max_wall_ranks_after_one_with_
# a_finite_bound`, `the_shorter_estimated_tail_wins_over_the_shorter_max_wall`,
# `an_estimate_past_the_max_wall_is_cut_to_it`, `a_host_with_an_unknown_lease_
# ranks_after_every_known_tail`, `unknown_hosts_keep_the_lease_count_then_id_
# order`, `no_estimates_gives_the_order_by_latest_bound`, `tail_clamps_each_
# estimate_and_falls_back_to_the_bound`, `once_the_running_leases_are_gone_the_
# tail_is_over`, `work_fits_up_to_the_tail_end_less_the_margin_and_not_a_
# millisecond_more`, `work_with_an_unknown_estimate_or_a_host_with_an_unknown_
# tail_never_fits`, `the_fit_sum_saturates_instead_of_wrapping`, `a_sum_past_
# the_end_of_time_never_fits_even_the_last_tail`. Then tests of what they leave
# unrun: the default margin and the equality of the records.
#
# Catches: ordering by the earliest bound, the sum or largest first; the lease
# count, provider or id tie-break skipped, or the provider ranked ahead of the
# tail or the lease count; an idle host sorting last; a wait that underflows;
# an unknown tail ranked first or by its known part; an estimate trusted past
# its max wall; a wrong pairing of estimates and bounds; `<` for `<=` at the
# edge of the tail, the margin forgotten or added twice; an overflowing sum
# that wraps or saturates and so lets work fit.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_whole.cost import (
    DEFAULT_BACKFILL_MARGIN_MS,
    DrainCost,
    HostLoad,
    drain_cost,
    fits_in_tail,
    tail,
)

comptime NO_BOUND = UInt64.MAX


def _u64s(*items: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    for i in range(len(items)):
        out.append(items[i])
    return out^


def _some(v: UInt64) -> Optional[UInt64]:
    return Optional[UInt64](v)


def _none() -> Optional[UInt64]:
    return Optional[UInt64]()


def _load(id: String, leases: UInt64, ends: List[UInt64]) -> HostLoad:
    return HostLoad(
        id=id,
        leases=leases,
        end_bounds=ends.copy(),
        est_ends=List[Optional[UInt64]](),
        provider_rank=0,
    )


def _with_est(id: String, bounds: List[UInt64], ests: List[Optional[UInt64]]) -> HostLoad:
    return HostLoad(
        id=id,
        leases=UInt64(len(bounds)),
        end_bounds=bounds.copy(),
        est_ends=ests.copy(),
        provider_rank=0,
    )


def _ranked(id: String, leases: UInt64, ends: List[UInt64], rank: UInt32) -> HostLoad:
    var h = _load(id, leases, ends)
    h.provider_rank = rank
    return h^


def _ests1(a: Optional[UInt64]) -> List[Optional[UInt64]]:
    var out = List[Optional[UInt64]]()
    out.append(a)
    return out^


def _ests2(a: Optional[UInt64], b: Optional[UInt64]) -> List[Optional[UInt64]]:
    var out = _ests1(a)
    out.append(b)
    return out^


def _hosts(*items: HostLoad) -> List[HostLoad]:
    var out = List[HostLoad]()
    for i in range(len(items)):
        out.append(items[i].copy())
    return out^


def _ids(v: List[DrainCost]) -> List[String]:
    var out = List[String]()
    for i in range(len(v)):
        out.append(v[i].id)
    return out^


def _strings(*items: String) -> List[String]:
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i])
    return out^


def test_smallest_latest_end_bound_wins() raises:
    var hosts = _hosts(
        _load("a", 1, _u64s(500)),
        _load("b", 2, _u64s(100, 900)),
        _load("c", 1, _u64s(300)),
    )
    var got = drain_cost(hosts, 100)
    assert_equal(_ids(got), _strings("c", "a", "b"))
    assert_equal(got[0].wait_ms, UInt64(200))
    assert_equal(got[2].wait_ms, UInt64(800))


def test_tie_on_bound_takes_fewest_leases() raises:
    var hosts = _hosts(_load("a", 3, _u64s(400)), _load("b", 1, _u64s(400)))
    assert_equal(_ids(drain_cost(hosts, 0)), _strings("b", "a"))


def test_tie_again_takes_lowest_id() raises:
    var hosts = _hosts(
        _load("c", 1, _u64s(400)),
        _load("a", 1, _u64s(400)),
        _load("b", 1, _u64s(400)),
    )
    assert_equal(_ids(drain_cost(hosts, 0)), _strings("a", "b", "c"))


def test_idle_host_costs_zero_and_beats_all() raises:
    var hosts = _hosts(_load("a", 1, _u64s(50)), _load("z", 0, _u64s()))
    var got = drain_cost(hosts, 10)
    assert_equal(_ids(got), _strings("z", "a"))
    assert_equal(got[0].wait_ms, UInt64(0))
    assert_equal(got[0].leases, UInt64(0))


def test_a_bound_already_passed_costs_zero_without_underflow() raises:
    var hosts = _hosts(_load("a", 1, _u64s(5)))
    assert_equal(drain_cost(hosts, 100)[0].wait_ms, UInt64(0))


def test_full_ties_across_many_hosts_order_by_lease_count_then_id() raises:
    var hosts = _hosts(
        _load("e", 2, _u64s(400)),
        _load("c", 1, _u64s(400)),
        _load("d", 2, _u64s(400)),
        _load("b", 1, _u64s(400)),
        _load("a", 3, _u64s(400)),
    )
    assert_equal(_ids(drain_cost(hosts, 0)), _strings("b", "c", "d", "e", "a"))
    var reversed = List[HostLoad]()
    for i in range(len(hosts) - 1, -1, -1):
        reversed.append(hosts[i].copy())
    assert_equal(_ids(drain_cost(reversed, 0)), _strings("b", "c", "d", "e", "a"))


def test_the_earlier_provider_breaks_a_tie_of_drain_cost_before_the_host_id() raises:
    # The later provider's host has the shorter tail: it is cheaper all the same.
    var hosts = _hosts(
        _ranked("a", 1, _u64s(9_000), 0), _ranked("z", 1, _u64s(2_000), 1)
    )
    assert_equal(_ids(drain_cost(hosts, 0)), _strings("z", "a"))
    # Fewer leases beat the earlier provider too.
    hosts = _hosts(
        _ranked("a", 2, _u64s(2_000), 0), _ranked("z", 1, _u64s(2_000), 1)
    )
    assert_equal(_ids(drain_cost(hosts, 0)), _strings("z", "a"))
    # An equal drain cost goes to the earlier provider, whatever the ids.
    hosts = _hosts(
        _ranked("a", 1, _u64s(2_000), 1), _ranked("z", 1, _u64s(2_000), 0)
    )
    var got = drain_cost(hosts, 0)
    assert_equal(_ids(got), _strings("z", "a"))
    assert_equal(got[0].provider_rank, UInt32(0))
    # Quiet hosts tie on every cost: the earlier provider first, then the id.
    hosts = _hosts(
        _ranked("b", 0, _u64s(), 1),
        _ranked("c", 0, _u64s(), 0),
        _ranked("a", 0, _u64s(), 1),
    )
    assert_equal(_ids(drain_cost(hosts, 0)), _strings("c", "a", "b"))
    # An unknown tail stays after every known one, whatever its provider.
    hosts = _hosts(
        _ranked("a", 1, _u64s(NO_BOUND), 0), _ranked("z", 1, _u64s(2_000), 1)
    )
    assert_equal(_ids(drain_cost(hosts, 0)), _strings("z", "a"))


def test_no_hosts_no_candidates() raises:
    assert_equal(len(drain_cost(List[HostLoad](), 0)), 0)


# The `drain_cost` of the code before the tail rule: the host id, the wait and
# the lease count, ordered by wait, lease count, id. The oracle of the test
# after it.
struct _Old(Copyable, Movable):
    var id: String
    var wait_ms: UInt64
    var leases: UInt64

    def __init__(out self, id: String, wait_ms: UInt64, leases: UInt64):
        self.id = id
        self.wait_ms = wait_ms
        self.leases = leases


def _old_before(a: _Old, b: _Old) -> Bool:
    if a.wait_ms != b.wait_ms:
        return a.wait_ms < b.wait_ms
    if a.leases != b.leases:
        return a.leases < b.leases
    return a.id < b.id


def _max_bound(h: HostLoad) -> Optional[UInt64]:
    if len(h.end_bounds) == 0:
        return _none()
    var m = h.end_bounds[0]
    for i in range(len(h.end_bounds)):
        if h.end_bounds[i] > m:
            m = h.end_bounds[i]
    return _some(m)


def _drain_cost_before_tail(hosts: List[HostLoad], now: UInt64) -> List[_Old]:
    var out = List[_Old]()
    for i in range(len(hosts)):
        var wait = UInt64(0)
        var m = _max_bound(hosts[i])
        if m and m.value() > now:
            wait = m.value() - now
        var old = _Old(hosts[i].id, wait, hosts[i].leases)
        var pos = len(out)
        while pos > 0 and _old_before(old, out[pos - 1]):
            pos -= 1
        out.insert(pos, old^)
    return out^


def _same_as_old(new: List[DrainCost], old: List[_Old]) -> Bool:
    if len(new) != len(old):
        return False
    for i in range(len(new)):
        if (
            new[i].id != old[i].id
            or new[i].wait_ms != old[i].wait_ms
            or new[i].leases != old[i].leases
        ):
            return False
    return True


def test_with_no_estimates_every_old_case_gives_the_old_order_and_waits() raises:
    var cases = List[List[HostLoad]]()
    cases.append(
        _hosts(
            _load("a", 1, _u64s(500)),
            _load("b", 2, _u64s(100, 900)),
            _load("c", 1, _u64s(300)),
        )
    )
    cases.append(_hosts(_load("a", 3, _u64s(400)), _load("b", 1, _u64s(400))))
    cases.append(
        _hosts(
            _load("c", 1, _u64s(400)),
            _load("a", 1, _u64s(400)),
            _load("b", 1, _u64s(400)),
        )
    )
    cases.append(_hosts(_load("a", 1, _u64s(50)), _load("z", 0, _u64s())))
    cases.append(_hosts(_load("a", 1, _u64s(5))))
    cases.append(
        _hosts(
            _load("e", 2, _u64s(400)),
            _load("c", 1, _u64s(400)),
            _load("d", 2, _u64s(400)),
            _load("b", 1, _u64s(400)),
            _load("a", 3, _u64s(400)),
        )
    )
    cases.append(List[HostLoad]())
    cases.append(
        _hosts(
            _load("c", 1, _u64s(NO_BOUND)),
            _load("b", 2, _u64s(NO_BOUND, NO_BOUND)),
            _load("a", 1, _u64s(NO_BOUND)),
            _load("k", 1, _u64s(1_000)),
        )
    )
    var clocks = _u64s(0, 10, 100, 450, 1_000_000)
    for c in range(len(cases)):
        var hosts = cases[c].copy()
        for n in range(len(clocks)):
            var now = clocks[n]
            var new = drain_cost(hosts, now)
            assert_true(_same_as_old(new, _drain_cost_before_tail(hosts, now)))
            for k in range(len(new)):
                var host = HostLoad(
                    id="", leases=0, end_bounds=List[UInt64](),
                    est_ends=List[Optional[UInt64]](), provider_rank=0,
                )
                for h in range(len(hosts)):
                    if hosts[h].id == new[k].id:
                        host = hosts[h].copy()
                        break
                var m = _max_bound(host)
                var want = _some(0)
                if m:
                    if m.value() == NO_BOUND:
                        want = _none()
                    else:
                        want = m
                assert_true(new[k].tail_end == want)


def test_a_host_with_no_max_wall_ranks_after_one_with_a_finite_bound() raises:
    var hosts = _hosts(_load("a", 1, _u64s(NO_BOUND)), _load("b", 1, _u64s(7_000)))
    var now = UInt64(1_000)
    var got = drain_cost(hosts, now)
    assert_equal(_ids(got), _strings("b", "a"))
    assert_equal(got[0].wait_ms, UInt64(6_000))
    assert_equal(got[1].wait_ms, UInt64.MAX - now)
    assert_false(Bool(got[1].tail_end))
    assert_true(_same_as_old(got, _drain_cost_before_tail(hosts, now)))


def test_the_shorter_estimated_tail_wins_over_the_shorter_max_wall() raises:
    var hosts = _hosts(
        _with_est("a-short-wall", _u64s(5_000), _ests1(_none())),
        _with_est("z-long-wall-short-tail", _u64s(10_000), _ests1(_some(2_000))),
    )
    var got = drain_cost(hosts, 0)
    assert_equal(_ids(got), _strings("z-long-wall-short-tail", "a-short-wall"))
    assert_equal(got[0].wait_ms, UInt64(2_000))
    assert_true(got[0].tail_end == _some(2_000))
    assert_true(got[1].tail_end == _some(5_000))


def test_an_estimate_past_the_max_wall_is_cut_to_it() raises:
    var hosts = _hosts(
        _with_est("a", _u64s(1_000), _ests1(_some(9_000))),
        _with_est("b", _u64s(3_000), _ests1(_some(2_000))),
    )
    var got = drain_cost(hosts, 0)
    assert_equal(_ids(got), _strings("a", "b"))
    assert_true(got[0].tail_end == _some(1_000))


def test_a_host_with_an_unknown_lease_ranks_after_every_known_tail() raises:
    var hosts = _hosts(
        _with_est("u", _u64s(100, NO_BOUND), _ests2(_some(100), _none())),
        _with_est("k", _u64s(1_000_000), _ests1(_none())),
        _with_est("e", _u64s(NO_BOUND), _ests1(_some(7_000))),
    )
    var got = drain_cost(hosts, 0)
    assert_equal(_ids(got), _strings("e", "k", "u"))
    assert_false(Bool(got[2].tail_end))
    assert_equal(got[2].wait_ms, UInt64.MAX)


def test_unknown_hosts_keep_the_lease_count_then_id_order() raises:
    var hosts = _hosts(
        _load("c", 1, _u64s(NO_BOUND)),
        _load("b", 2, _u64s(NO_BOUND, NO_BOUND)),
        _load("a", 1, _u64s(NO_BOUND)),
    )
    assert_equal(_ids(drain_cost(hosts, 5)), _strings("a", "c", "b"))


def test_no_estimates_gives_the_order_by_latest_bound() raises:
    var plain = _hosts(
        _load("a", 1, _u64s(500)),
        _load("b", 2, _u64s(100, 900)),
        _load("n", 1, _u64s(NO_BOUND)),
        _load("c", 1, _u64s(300)),
    )
    var nones = List[HostLoad]()
    for i in range(len(plain)):
        var h = plain[i].copy()
        for _ in range(len(h.end_bounds)):
            h.est_ends.append(_none())
        nones.append(h^)
    var got = drain_cost(plain, 100)
    assert_equal(_ids(got), _strings("c", "a", "b", "n"))
    assert_equal(got[3].wait_ms, UInt64.MAX - 100)
    var again = drain_cost(nones, 100)
    assert_equal(_ids(again), _ids(got))
    for i in range(len(got)):
        assert_equal(again[i].wait_ms, got[i].wait_ms)


def test_tail_clamps_each_estimate_and_falls_back_to_the_bound() raises:
    assert_true(tail(_with_est("h", _u64s(100), _ests1(_some(500)))) == _some(100))
    assert_true(tail(_with_est("h", _u64s(100), _ests1(_some(50)))) == _some(50))
    assert_true(tail(_with_est("h", _u64s(NO_BOUND), _ests1(_some(50)))) == _some(50))
    assert_true(tail(_with_est("h", _u64s(100), _ests1(_none()))) == _some(100))
    assert_false(Bool(tail(_with_est("h", _u64s(NO_BOUND), _ests1(_none())))))
    # The latest of the clamped ends, not of the bounds.
    var two = _with_est("h", _u64s(900, 400), _ests2(_some(200), _some(700)))
    assert_true(tail(two) == _some(400))
    # An estimate list shorter than the bounds leaves the rest without estimates.
    var short = _with_est("h", _u64s(900, 400), _ests1(_some(200)))
    assert_true(tail(short) == _some(400))
    # One unknown lease makes the whole tail unknown.
    var unknown = _with_est("h", _u64s(100, NO_BOUND), _ests2(_none(), _none()))
    assert_false(Bool(tail(unknown)))
    # An unknown lease is unknown wherever it stands in the list.
    var first = _with_est("h", _u64s(NO_BOUND, 100), _ests2(_none(), _some(100)))
    assert_false(Bool(tail(first)))


def test_once_the_running_leases_are_gone_the_tail_is_over() raises:
    var hosts = _hosts(_load("busy", 1, _u64s(9_000)), _load("gone", 0, _u64s()))
    var got = drain_cost(hosts, 4_000)
    assert_equal(_ids(got), _strings("gone", "busy"))
    assert_equal(got[0].wait_ms, UInt64(0))
    assert_true(got[0].tail_end == _some(0))
    var over = _with_est("over", _u64s(9_000), _ests1(_some(50)))
    assert_equal(drain_cost(_hosts(over), 100)[0].wait_ms, UInt64(0))


def test_work_fits_up_to_the_tail_end_less_the_margin_and_not_a_millisecond_more() raises:
    var now = UInt64(1_000)
    var tail_end = UInt64(2_000)
    var margin = UInt64(100)
    assert_true(fits_in_tail(now, _some(900), _some(tail_end), margin))
    assert_false(fits_in_tail(now, _some(901), _some(tail_end), margin))
    assert_true(fits_in_tail(now, _some(0), _some(1_100), 100))
    assert_false(fits_in_tail(now, _some(0), _some(1_099), 100))


def test_work_with_an_unknown_estimate_or_a_host_with_an_unknown_tail_never_fits() raises:
    assert_false(fits_in_tail(0, _none(), _some(UInt64.MAX), 0))
    assert_false(fits_in_tail(0, _some(1), _none(), 0))
    assert_false(fits_in_tail(0, _none(), _none(), 0))


def test_the_fit_sum_saturates_instead_of_wrapping() raises:
    assert_false(fits_in_tail(10, _some(UInt64.MAX), _some(100), 5))
    assert_false(fits_in_tail(UInt64.MAX, _some(1), _some(100), 0))


def test_a_sum_past_the_end_of_time_never_fits_even_the_last_tail() raises:
    var max = UInt64.MAX
    var margin = DEFAULT_BACKFILL_MARGIN_MS
    assert_false(fits_in_tail(max - 30_000, _some(1), _some(max), margin))
    assert_false(fits_in_tail(max, _some(0), _some(max), margin))
    assert_false(fits_in_tail(max, _some(0), _some(max), 1))
    assert_false(fits_in_tail(1, _some(max), _some(max), 0))
    # The last instant there is still fits exactly.
    assert_true(fits_in_tail(max - margin - 1, _some(1), _some(max), margin))
    assert_true(fits_in_tail(max, _some(0), _some(max), 0))


def test_the_default_backfill_margin_is_a_minute() raises:
    assert_equal(DEFAULT_BACKFILL_MARGIN_MS, UInt64(60_000))


def test_the_records_equal_their_copies_until_a_field_differs() raises:
    var h = _with_est("h", _u64s(100, 200), _ests2(_some(50), _none()))
    assert_true(h == h.copy())
    var m = h.copy()
    m.id = "g"
    assert_false(h == m)
    m = h.copy()
    m.leases = 5
    assert_false(h == m)
    m = h.copy()
    m.provider_rank = 1
    assert_false(h == m)
    m = h.copy()
    m.end_bounds.append(300)
    assert_false(h == m)
    m = h.copy()
    m.end_bounds[1] = 201
    assert_false(h == m)
    m = h.copy()
    m.est_ends.append(_none())
    assert_false(h == m)
    m = h.copy()
    m.est_ends[0] = _some(51)
    assert_false(h == m)
    var c = DrainCost(id="a", wait_ms=1, leases=2, tail_end=_some(3), provider_rank=4)
    assert_true(c == c.copy())
    var d = c.copy()
    d.id = "b"
    assert_false(c == d)
    d = c.copy()
    d.wait_ms = 0
    assert_false(c == d)
    d = c.copy()
    d.leases = 0
    assert_false(c == d)
    d = c.copy()
    d.tail_end = _none()
    assert_false(c == d)
    d = c.copy()
    d.provider_rank = 0
    assert_false(c == d)


def main() raises:
    test_smallest_latest_end_bound_wins()
    test_tie_on_bound_takes_fewest_leases()
    test_tie_again_takes_lowest_id()
    test_idle_host_costs_zero_and_beats_all()
    test_a_bound_already_passed_costs_zero_without_underflow()
    test_full_ties_across_many_hosts_order_by_lease_count_then_id()
    test_the_earlier_provider_breaks_a_tie_of_drain_cost_before_the_host_id()
    test_no_hosts_no_candidates()
    test_with_no_estimates_every_old_case_gives_the_old_order_and_waits()
    test_a_host_with_no_max_wall_ranks_after_one_with_a_finite_bound()
    test_the_shorter_estimated_tail_wins_over_the_shorter_max_wall()
    test_an_estimate_past_the_max_wall_is_cut_to_it()
    test_a_host_with_an_unknown_lease_ranks_after_every_known_tail()
    test_unknown_hosts_keep_the_lease_count_then_id_order()
    test_no_estimates_gives_the_order_by_latest_bound()
    test_tail_clamps_each_estimate_and_falls_back_to_the_bound()
    test_once_the_running_leases_are_gone_the_tail_is_over()
    test_work_fits_up_to_the_tail_end_less_the_margin_and_not_a_millisecond_more()
    test_work_with_an_unknown_estimate_or_a_host_with_an_unknown_tail_never_fits()
    test_the_fit_sum_saturates_instead_of_wrapping()
    test_a_sum_past_the_end_of_time_never_fits_even_the_last_tail()
    test_the_default_backfill_margin_is_a_minute()
    test_the_records_equal_their_copies_until_a_field_differs()
    print("test_cost: PASS")
