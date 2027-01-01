# =============================================================================
# test_sim_z_fill_before_open.mojo: sim z, fill before open. Two 88-thread hosts.
# Under the default pack limit a host is packed only until its bookings reach 0.5x
# of its capacity, and the next lease opens a host within the limit. With the
# limit lifted to 1.0x (`unpacked`), the score takes a lease to the host it fits
# most tightly (key 5), keeps off a host's 10% slack while another host takes the
# lease inside 100% (key 1, above key 5), and keeps off a host with no room for
# the memory miss while another has it (key 2, an ordering that never refuses).
#
# The port of crates/js-sched/tests/sim_z_fill_before_open.rs: the tests
# twelve_leases_fill_a_to_100_percent_and_the_13th_opens_b,
# under_the_default_limit_one_lease_fills_a_to_50_percent_and_the_2nd_opens_b,
# the_predicate_admits_the_13th_lease_into_as_slack,
# with_as_overshoot_inside_the_tolerance_the_pack_limit_still_takes_the_13th_to_b,
# a_memory_heavy_lease_goes_to_the_host_with_room_for_the_miss,
# with_no_room_for_the_miss_anywhere_the_lease_goes_to_the_better_fit,
# cold_leases_spread_over_the_hosts_with_room_before_any_packs and
# a_cold_lease_is_held_to_the_larger_miss. Logical time only; no assertion reads a
# clock.
#
# Differences from the Rust tests: the rigs are `js_sched.testing_load` and
# `js_sched.testing_score_pool`; the loop of `a_cold_lease_is_held_to_the_larger_miss`
# over its two predictions is a helper `_go`.
# =============================================================================

from std.testing import assert_equal

from js_sched.admission.config import LoadConfig
from js_sched.admission.counters import Prediction
from js_sched.input import Event
from js_sched.scheduler.view import load_counters, load_view
from js_sched.testing_load import GIB, Rig, cold, w, warm
from js_sched.testing_score_pool import hold, host, on, place
from js_types.sched import StartLease


def _unpacked() -> LoadConfig:
    """The default configuration with the pack limit lifted to 1.0x. Sim z is
    about key 1 against key 5 and the memory keys, with hosts filled to 100%;
    under the default limit (0.5x) a host is packed only to 50%, which the
    sibling tests below pin."""
    var config = LoadConfig()
    config.pack_limit_permille = 1_000
    return config


def _four_cores() -> Prediction:
    """A flat 4-core lease with no memory of note."""
    return warm(4_000, 0)


def _names(*names: String) -> List[String]:
    var out = List[String]()
    for n in names:
        out.append(n)
    return out^


def _left_cpu(r: Rig, name: String) -> UInt64:
    return load_view(r.s, w(name)).value().left_cpu_millis


def _rig_with_forty_on_a_at(config: LoadConfig) raises -> Rig:
    """`A` holds 40 cores flat (one lease), `B` is empty; hosts of 88 threads,
    under the placement settings `config`."""
    var r = Rig(config)
    r.up("A", host(352))
    r.up("B", host(352))
    hold(r, "A", _names("B"), 1, warm(40_000, 0))
    return r^


def _rig_with_forty_on_a() raises -> Rig:
    return _rig_with_forty_on_a_at(_unpacked())


def test_twelve_leases_fill_a_to_100_percent_and_the_13th_opens_b() raises:
    # Key 5 and key 1, with the pack limit lifted to 1.0x: the first 12 four-core
    # leases go to `A` (88 cores: best fit toward 100%), the 13th goes to `B` and
    # not into `A`'s 10% slack (92 cores, 4.5% above `tol`), and the leases after
    # it stay on `B`, which still has room inside 100%.
    var r = _rig_with_forty_on_a()
    for n in range(1, 13):
        assert_equal(place(r, _four_cores()), "A", "lease " + String(n) + " fills A")
    assert_equal(_left_cpu(r, "A"), UInt64(88_000))
    assert_equal(_left_cpu(r, "B"), UInt64(0))
    for n in range(13, 17):
        assert_equal(place(r, _four_cores()), "B", "lease " + String(n) + " opens B")
    assert_equal(_left_cpu(r, "A"), UInt64(88_000))
    assert_equal(_left_cpu(r, "B"), UInt64(16_000))
    assert_equal(
        load_counters(r.s).chose_slack,
        UInt64(0),
        "no lease was placed in a slack zone",
    )


def test_under_the_default_limit_one_lease_fills_a_to_50_percent_and_the_2nd_opens_b() raises:
    # Behaviour: under the default pack limit (0.5x of 88 cores is 44) `A` is
    # packed only to the limit: it holds 40 cores and takes one lease (44 cores,
    # exactly the limit), the 2nd would book 48 and is past the limit, so it opens
    # `B`, and the leases after it stay on `B`, which is within the limit, not on
    # `A`, which is past it. `A` ends at 44 of 88 cores, `B` at 44 (eleven
    # leases). Catches: a host packed past the pack limit while another host is
    # within it.
    var r = _rig_with_forty_on_a_at(LoadConfig())
    assert_equal(place(r, _four_cores()), "A", "lease 1 fills A")
    assert_equal(_left_cpu(r, "A"), UInt64(44_000))
    for n in range(2, 13):
        assert_equal(place(r, _four_cores()), "B", "lease " + String(n) + " opens B")
    assert_equal(_left_cpu(r, "A"), UInt64(44_000))
    assert_equal(_left_cpu(r, "B"), UInt64(44_000))


def test_the_predicate_admits_the_13th_lease_into_as_slack() raises:
    # Key 1 is what keeps the 13th out of `A`'s slack: the predicate admits it
    # there. With `B` cordoned for the round, `A` is the only host left and takes
    # the 13th at 92 cores.
    var r = _rig_with_forty_on_a()
    hold(r, "A", _names("B"), 12, _four_cores())
    assert_equal(_left_cpu(r, "A"), UInt64(88_000))
    _ = r.feed(Event.Cordon(w("B")))
    assert_equal(place(r, _four_cores()), "A")
    assert_equal(_left_cpu(r, "A"), UInt64(92_000))


def test_with_as_overshoot_inside_the_tolerance_the_pack_limit_still_takes_the_13th_to_b() raises:
    # With the slack tolerance raised to 5%, `A` at 92 of 88 cores (4.5% over) is
    # inside it, so key 1 no longer separates the hosts. Before the pack limit, key
    # 5 (the tighter fit) then took the 13th to `A`; now `A` with the lease booked
    # is past the limit (even at 1.0x it books 1.045), `B` is within it, so the
    # 13th goes to `B` by the pack limit and no lease is placed in a slack zone. No
    # pack limit lets a lease book a host past 100% while another host is within
    # the limit, so the tolerance no longer decides here; key 1 over the tolerance
    # still decides in
    # `twelve_leases_fill_a_to_100_percent_and_the_13th_opens_b`.
    var config = _unpacked()
    config.score_slack_tol_ppm = 50_000
    var r = _rig_with_forty_on_a_at(config)
    hold(r, "A", _names("B"), 12, _four_cores())
    assert_equal(place(r, _four_cores()), "B")
    assert_equal(_left_cpu(r, "A"), UInt64(88_000))
    assert_equal(
        load_counters(r.s).chose_slack,
        UInt64(0),
        "inside the tolerance is no slack",
    )


def _memory_pair(a_gib: UInt64, b_gib: UInt64) raises -> Rig:
    """Hosts of 100 GiB with `A` holding `a_gib` and `B` holding `b_gib` of
    predicted memory, one 76-core lease each, so that CPU (80 cores with the new
    lease) leaves about as much unused as memory does and the fit is decided by
    the memory leftover."""
    var r = Rig(_unpacked())
    r.up("A", host(100))
    r.up("B", host(100))
    hold(r, "A", _names("B"), 1, warm(76_000, a_gib * GIB))
    hold(r, "B", _names("A"), 1, warm(76_000, b_gib * GIB))
    return r^


def test_a_memory_heavy_lease_goes_to_the_host_with_room_for_the_miss() raises:
    # Key 2 above key 5. `A` holds 65 GiB and fits a 30 GiB lease better (5 GiB
    # left against 50), but `65 + 1.3 * 30 = 104` is over 100 GiB. `B` holds 20
    # GiB and has room for the miss (`20 + 39 = 59`). The memory-heavy lease goes
    # to `B`.
    var r = _memory_pair(65, 20)
    assert_equal(place(r, warm(4_000, 30 * GIB)), "B")


def test_with_no_room_for_the_miss_anywhere_the_lease_goes_to_the_better_fit() raises:
    # Key 2 never refuses. `A` holds 65 GiB and `B` 62 GiB: neither has room for
    # the 39 GiB miss of a 30 GiB lease (`104` and `101` against 100), both pass
    # the predicate. The lease is placed, on the host it fits better (`A`, 5 GiB
    # left against 8).
    var r = _memory_pair(65, 62)
    assert_equal(place(r, warm(4_000, 30 * GIB)), "A")


def test_cold_leases_spread_over_the_hosts_with_room_before_any_packs() raises:
    # Cold mass event on a memory-bound pool: three hosts of 20 GiB, `A` holding
    # 16 GiB, `B` 8 GiB, `C` nothing. Cold 4 GiB leases (`1.63 * 4 = 6.52` GiB of
    # miss) go first to the hosts that have that room: `B` while `8 + 6.52` and
    # `12 + 6.52` fit, then `C`, never `A` (16 GiB held, which fits a 4 GiB lease
    # exactly and so fits best). The pack limit is lifted to 1.0x: this test is
    # about the memory miss (key 2), and `A` at 16 of 20 GiB is past the default
    # 0.5x whatever the miss.
    var r = Rig(_unpacked())
    r.up("A", host(20))
    r.up("B", host(20))
    r.up("C", host(20))
    hold(r, "A", _names("B", "C"), 4, warm(1_000, 4 * GIB))
    hold(r, "B", _names("A", "C"), 2, warm(1_000, 4 * GIB))
    var starts = List[StartLease]()
    for _ in range(5):
        _ = r.action(1_000, 4 * GIB, Optional[Prediction](cold(1_000, 4 * GIB)))
        for s in r.tick():
            starts.append(s.copy())
    var got = on(starts)
    var want = _names("B", "B", "C", "C", "C")
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def _go(hint: Prediction) raises -> String:
    var r = Rig(_unpacked())
    r.up("A", host(20))
    r.up("B", host(20))
    r.up("C", host(20))
    hold(r, "A", _names("B", "C"), 1, warm(1_000, 16 * GIB))
    hold(r, "B", _names("A", "C"), 1, warm(1_000, 14 * GIB))
    return place(r, hint)


def test_a_cold_lease_is_held_to_the_larger_miss() raises:
    # The miss factor of a cold key is 1.63, of a warm one 1.3: with `A` at 16 GiB
    # and `B` at 14 GiB of 20, a 4 GiB lease has room on `B` for a 1.3 miss
    # (`19.2`) and not for a 1.63 miss (`20.52`). The warm lease goes to the
    # fuller `B`; the cold one to the empty `C`.
    assert_equal(_go(warm(1_000, 4 * GIB)), "B")
    assert_equal(_go(cold(1_000, 4 * GIB)), "C")


def main() raises:
    test_twelve_leases_fill_a_to_100_percent_and_the_13th_opens_b()
    test_under_the_default_limit_one_lease_fills_a_to_50_percent_and_the_2nd_opens_b()
    test_the_predicate_admits_the_13th_lease_into_as_slack()
    test_with_as_overshoot_inside_the_tolerance_the_pack_limit_still_takes_the_13th_to_b()
    test_a_memory_heavy_lease_goes_to_the_host_with_room_for_the_miss()
    test_with_no_room_for_the_miss_anywhere_the_lease_goes_to_the_better_fit()
    test_cold_leases_spread_over_the_hosts_with_room_before_any_packs()
    test_a_cold_lease_is_held_to_the_larger_miss()
    print("test_sim_z_fill_before_open: PASS")
