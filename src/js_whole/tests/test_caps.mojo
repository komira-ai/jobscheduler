# =============================================================================
# test_caps.mojo: the caps of design section 6: the capable hosts, the ceiling,
# the cap that blocks a reservation, the reservations to drop when the ceiling
# falls, and the last-capable-host rule.
#
# The ported tests of crates/js-whole/src/caps.rs, in its order:
# `capable_count_excludes_tainted_denied_releasing_and_counts_lost`,
# `ceiling_is_the_smaller_of_the_two`, `with_no_max_whole_node_the_capable_
# hosts_are_the_ceiling`, `ceiling_saturates_at_zero`,
# `below_every_limit_is_allowed`, `ceiling_blocks_at_the_limit_and_not_below`,
# `keep_for_ordinary_blocks_when_it_is_what_binds`, `keeping_more_than_the_
# capable_hosts_blocks_everything_as_keep_for_ordinary`, `with_nothing_kept_
# the_capable_hosts_bound_is_the_ceiling`, `max_whole_node_wins_the_name_when_
# both_bind`, `with_no_max_whole_node_the_capable_hosts_block_at_the_limit_
# and_not_below`, `max_draining_blocks_at_the_limit_and_not_below`, `per_consumer_
# blocks_at_the_limit_and_not_below`, `no_per_consumer_limit_never_blocks`,
# `excess_drops_newest_reservations_first`, `no_excess_drops_nothing`, `excess_
# never_returns_a_held_mark_when_held_alone_exceed_the_ceiling`, `equal_times_
# drop_the_greater_request_id_first`, `a_host_id_equal_to_a_request_id_is_not_
# the_same_mark`, `older_request_with_only_this_host_blocks`, `newer_request_
# with_only_this_host_does_not_block`, `an_older_request_with_another_host_to_
# go_to_does_not_block`, `an_older_request_whose_only_host_is_another_does_not_
# block`, `allow_last_capable_never_blocks`, `one_blocking_request_among_
# others_blocks`. `may_reserve` returns an `Optional[Blocked]`: absent is the
# Rust `Ok(())`. Then tests of what the Rust tests leave unrun: the words and
# order of the variants and the equality of the records.
#
# Catches: lost hosts left out of the capable count, or an excluded kind
# counted; max for min in the ceiling; underflow when the keep exceeds the
# capable hosts; `>` for `>=` in any of the four caps; the checks out of order;
# keep-for-ordinary reported when nothing is kept; a reservation dropped
# oldest first, on an unstable tie, or beyond the excess; a held mark dropped,
# or taken for a reservation of the same id; a newer, or the same-position,
# ordinary request protected; a request with another host to go to blocking;
# the allow switch ignored.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_whole.caps import (
    Blocked,
    Capability,
    Counts,
    Limits,
    Mark,
    OrdinaryRequest,
    capable_hosts,
    ceiling,
    ceiling_excess,
    last_capable_blocks,
    may_reserve,
)


def _no_per() -> Optional[UInt64]:
    return Optional[UInt64]()


def _limits() -> Limits:
    return Limits(
        max_whole_node=Optional[UInt64](3),
        capable_hosts=10,
        keep_for_ordinary=1,
        max_draining=2,
        per_consumer=Optional[UInt64](2),
    )


def _counts(whole: UInt64, reserved: UInt64, consumer_whole: UInt64) -> Counts:
    return Counts(whole=whole, reserved=reserved, consumer_whole=consumer_whole)


def _verdict(counts: Counts, limits: Limits) -> String:
    """`ok` when a reservation may start, else the name of the blocking cap."""
    var r = may_reserve(counts, limits)
    if r:
        return String(r.value())
    return "ok"


def _reserved(request: String, at: UInt64) -> Mark:
    return Mark.Reserved(request, at)


def _held(host: String, at: UInt64) -> Mark:
    return Mark.Held(host, at)


def _marks(*items: Mark) -> List[Mark]:
    var out = List[Mark]()
    for i in range(len(items)):
        out.append(items[i].copy())
    return out^


def _strings(*items: String) -> List[String]:
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i])
    return out^


def _ord(position: UInt64, *hosts: String) -> OrdinaryRequest:
    var list = List[String]()
    for i in range(len(hosts)):
        list.append(hosts[i])
    return OrdinaryRequest(position=position, unreserved_capable=list^)


def _ords(*items: OrdinaryRequest) -> List[OrdinaryRequest]:
    var out = List[OrdinaryRequest]()
    for i in range(len(items)):
        out.append(items[i].copy())
    return out^


def test_capable_count_excludes_tainted_denied_releasing_and_counts_lost() raises:
    var hosts = List[Capability]()
    hosts.append(Capability.Capable())
    hosts.append(Capability.Lost())
    hosts.append(Capability.Tainted())
    hosts.append(Capability.Denied())
    hosts.append(Capability.Releasing())
    hosts.append(Capability.Capable())
    assert_equal(capable_hosts(hosts), UInt64(3))
    assert_equal(capable_hosts(List[Capability]()), UInt64(0))


def test_ceiling_is_the_smaller_of_the_two() raises:
    assert_equal(ceiling(Optional[UInt64](2), 10, 1), UInt64(2))
    assert_equal(ceiling(Optional[UInt64](10), 4, 1), UInt64(3))
    assert_equal(ceiling(Optional[UInt64](3), 4, 1), UInt64(3))
    assert_equal(ceiling(Optional[UInt64](4), 4, 0), UInt64(4))


def test_with_no_max_whole_node_the_capable_hosts_are_the_ceiling() raises:
    assert_equal(ceiling(_no_per(), 15, 0), UInt64(15))
    assert_equal(ceiling(_no_per(), 15, 2), UInt64(13))
    assert_equal(ceiling(_no_per(), 0, 0), UInt64(0))
    assert_equal(ceiling(_no_per(), 1, 3), UInt64(0))


def test_ceiling_saturates_at_zero() raises:
    assert_equal(ceiling(Optional[UInt64](5), 1, 3), UInt64(0))
    assert_equal(ceiling(Optional[UInt64](5), 0, 1), UInt64(0))
    # Keeping exactly the capable hosts leaves none, without a wrap.
    assert_equal(ceiling(Optional[UInt64](5), 3, 3), UInt64(0))


def test_below_every_limit_is_allowed() raises:
    assert_equal(_verdict(_counts(2, 1, 1), _limits()), "ok")


def test_ceiling_blocks_at_the_limit_and_not_below() raises:
    assert_equal(_verdict(_counts(3, 0, 0), _limits()), "Ceiling")
    assert_equal(_verdict(_counts(2, 0, 0), _limits()), "ok")


def test_keep_for_ordinary_blocks_when_it_is_what_binds() raises:
    var l = _limits()
    l.max_whole_node = Optional[UInt64](10)
    l.capable_hosts = 4
    l.keep_for_ordinary = 1
    assert_equal(_verdict(_counts(3, 0, 0), l), "KeepForOrdinary")
    assert_equal(_verdict(_counts(2, 0, 0), l), "ok")


def test_keeping_more_than_the_capable_hosts_blocks_everything_as_keep_for_ordinary() raises:
    var l = _limits()
    l.max_whole_node = Optional[UInt64](10)
    l.capable_hosts = 1
    l.keep_for_ordinary = 3
    assert_equal(_verdict(_counts(0, 0, 0), l), "KeepForOrdinary")


def test_with_nothing_kept_the_capable_hosts_bound_is_the_ceiling() raises:
    var l = _limits()
    l.max_whole_node = Optional[UInt64](10)
    l.capable_hosts = 4
    l.keep_for_ordinary = 0
    assert_equal(_verdict(_counts(4, 0, 0), l), "Ceiling")
    assert_equal(_verdict(_counts(3, 0, 0), l), "ok")


def test_max_whole_node_wins_the_name_when_both_bind() raises:
    var l = _limits()
    l.max_whole_node = Optional[UInt64](3)
    l.capable_hosts = 4
    l.keep_for_ordinary = 1
    assert_equal(_verdict(_counts(3, 0, 0), l), "Ceiling")


def test_with_no_max_whole_node_the_capable_hosts_block_at_the_limit_and_not_below() raises:
    var l = Limits(
        max_whole_node=_no_per(),
        capable_hosts=15,
        keep_for_ordinary=0,
        max_draining=20,
        per_consumer=_no_per(),
    )
    assert_equal(_verdict(_counts(0, 0, 0), l), "ok")
    assert_equal(_verdict(_counts(14, 0, 0), l), "ok")
    assert_equal(_verdict(_counts(15, 0, 0), l), "Ceiling")
    assert_equal(_verdict(_counts(16, 0, 0), l), "Ceiling")


def test_max_draining_blocks_at_the_limit_and_not_below() raises:
    assert_equal(_verdict(_counts(2, 2, 0), _limits()), "MaxDraining")
    assert_equal(_verdict(_counts(2, 1, 0), _limits()), "ok")


def test_per_consumer_blocks_at_the_limit_and_not_below() raises:
    assert_equal(_verdict(_counts(2, 0, 2), _limits()), "PerConsumer")
    assert_equal(_verdict(_counts(2, 0, 1), _limits()), "ok")


def test_no_per_consumer_limit_never_blocks() raises:
    var l = _limits()
    l.per_consumer = _no_per()
    assert_equal(_verdict(_counts(2, 0, 1_000), l), "ok")


def test_the_first_cap_in_order_names_a_request_every_cap_blocks() raises:
    # Whole at the ceiling, reserved at the draining cap, the consumer at its
    # limit: the ceiling is the one named; take it away and the next is.
    assert_equal(_verdict(_counts(3, 2, 2), _limits()), "Ceiling")
    assert_equal(_verdict(_counts(2, 2, 2), _limits()), "MaxDraining")
    assert_equal(_verdict(_counts(2, 1, 2), _limits()), "PerConsumer")


def test_excess_drops_newest_reservations_first() raises:
    var marks = _marks(
        _reserved("r1", 10), _reserved("r3", 30), _reserved("r2", 20), _held("h", 1)
    )
    assert_equal(ceiling_excess(marks, 2), _strings("r3", "r2"))
    assert_equal(ceiling_excess(marks, 3), _strings("r3"))


def test_no_excess_drops_nothing() raises:
    var marks = _marks(_reserved("r1", 10), _held("h", 1))
    assert_equal(len(ceiling_excess(marks, 2)), 0)
    assert_equal(len(ceiling_excess(marks, 5)), 0)
    assert_equal(len(ceiling_excess(List[Mark](), 0)), 0)


def test_excess_never_returns_a_held_mark_when_held_alone_exceed_the_ceiling() raises:
    var marks = _marks(_held("h1", 1), _held("h2", 2), _held("h3", 3), _reserved("r", 9))
    assert_equal(ceiling_excess(marks, 1), _strings("r"))
    assert_equal(ceiling_excess(marks, 0), _strings("r"))
    var held_only = _marks(_held("h1", 1), _held("h2", 2))
    assert_equal(len(ceiling_excess(held_only, 0)), 0)


def test_equal_times_drop_the_greater_request_id_first() raises:
    var marks = _marks(_reserved("a", 5), _reserved("b", 5))
    assert_equal(ceiling_excess(marks, 1), _strings("b"))
    # The same holds whatever order the marks arrive in.
    var reversed = _marks(_reserved("b", 5), _reserved("a", 5))
    assert_equal(ceiling_excess(reversed, 1), _strings("b"))
    assert_equal(ceiling_excess(reversed, 0), _strings("b", "a"))


def test_a_host_id_equal_to_a_request_id_is_not_the_same_mark() raises:
    var marks = _marks(_held("x", 1), _reserved("x", 2))
    assert_equal(ceiling_excess(marks, 1), _strings("x"))
    assert_equal(len(ceiling_excess(marks, 2)), 0)
    assert_equal(len(ceiling_excess(_marks(_held("x", 1), _held("y", 2)), 0)), 0)


def test_older_request_with_only_this_host_blocks() raises:
    assert_true(last_capable_blocks("h", 5, _ords(_ord(2, "h")), False))


def test_newer_request_with_only_this_host_does_not_block() raises:
    assert_false(last_capable_blocks("h", 5, _ords(_ord(7, "h")), False))
    assert_false(last_capable_blocks("h", 5, _ords(_ord(5, "h")), False))


def test_an_older_request_with_another_host_to_go_to_does_not_block() raises:
    assert_false(last_capable_blocks("h", 5, _ords(_ord(2, "h", "g")), False))


def test_an_older_request_whose_only_host_is_another_does_not_block() raises:
    assert_false(last_capable_blocks("h", 5, _ords(_ord(2, "g")), False))
    assert_false(last_capable_blocks("h", 5, _ords(_ord(2)), False))


def test_allow_last_capable_never_blocks() raises:
    assert_false(last_capable_blocks("h", 5, _ords(_ord(2, "h")), True))


def test_one_blocking_request_among_others_blocks() raises:
    var ordinary = _ords(_ord(9, "h"), _ord(3, "g", "h"), _ord(1, "h"))
    assert_true(last_capable_blocks("h", 5, ordinary, False))
    assert_false(last_capable_blocks("h", 5, List[OrdinaryRequest](), False))


def test_the_variants_have_their_words_and_their_order() raises:
    assert_equal(String(Capability.Capable()), "Capable")
    assert_equal(String(Capability.Lost()), "Lost")
    assert_equal(String(Capability.Tainted()), "Tainted")
    assert_equal(String(Capability.Denied()), "Denied")
    assert_equal(String(Capability.Releasing()), "Releasing")
    assert_true(Capability.Lost() == Capability.Lost())
    assert_false(Capability.Lost() == Capability.Capable())
    assert_equal(String(Blocked.Ceiling()), "Ceiling")
    assert_equal(String(Blocked.KeepForOrdinary()), "KeepForOrdinary")
    assert_equal(String(Blocked.MaxDraining()), "MaxDraining")
    assert_equal(String(Blocked.PerConsumer()), "PerConsumer")
    assert_true(Blocked.Ceiling() < Blocked.KeepForOrdinary())
    assert_true(Blocked.KeepForOrdinary() < Blocked.MaxDraining())
    assert_true(Blocked.MaxDraining() < Blocked.PerConsumer())
    assert_true(Blocked.PerConsumer() > Blocked.Ceiling())
    assert_true(Blocked.Ceiling() <= Blocked.Ceiling())
    assert_true(Blocked.Ceiling() >= Blocked.Ceiling())
    assert_false(Blocked.Ceiling() > Blocked.Ceiling())
    assert_false(Blocked.PerConsumer() < Blocked.Ceiling())
    assert_true(Blocked.MaxDraining() == Blocked.MaxDraining())


def test_a_mark_knows_its_kind_and_equals_its_copy_until_a_field_differs() raises:
    var r = _reserved("x", 1)
    var h = _held("x", 1)
    assert_true(r.is_reserved())
    assert_false(r.is_held())
    assert_true(h.is_held())
    assert_false(h.is_reserved())
    assert_true(r == r.copy())
    assert_false(r == h)
    assert_false(r == _reserved("y", 1))
    assert_false(r == _reserved("x", 2))


def test_the_records_equal_their_copies_until_a_field_differs() raises:
    var l = _limits()
    assert_true(l == l.copy())
    var m = l.copy()
    m.max_whole_node = Optional[UInt64](4)
    assert_false(l == m)
    m = l.copy()
    m.capable_hosts = 9
    assert_false(l == m)
    m = l.copy()
    m.keep_for_ordinary = 0
    assert_false(l == m)
    m = l.copy()
    m.max_draining = 1
    assert_false(l == m)
    m = l.copy()
    m.per_consumer = _no_per()
    assert_false(l == m)
    var c = _counts(1, 2, 3)
    assert_true(c == _counts(1, 2, 3))
    assert_false(c == _counts(0, 2, 3))
    assert_false(c == _counts(1, 0, 3))
    assert_false(c == _counts(1, 2, 0))
    var o = _ord(2, "a", "b")
    assert_true(o == _ord(2, "a", "b"))
    assert_false(o == _ord(3, "a", "b"))
    assert_false(o == _ord(2, "a"))
    assert_false(o == _ord(2, "a", "c"))


def main() raises:
    test_capable_count_excludes_tainted_denied_releasing_and_counts_lost()
    test_ceiling_is_the_smaller_of_the_two()
    test_with_no_max_whole_node_the_capable_hosts_are_the_ceiling()
    test_ceiling_saturates_at_zero()
    test_below_every_limit_is_allowed()
    test_ceiling_blocks_at_the_limit_and_not_below()
    test_keep_for_ordinary_blocks_when_it_is_what_binds()
    test_keeping_more_than_the_capable_hosts_blocks_everything_as_keep_for_ordinary()
    test_with_nothing_kept_the_capable_hosts_bound_is_the_ceiling()
    test_max_whole_node_wins_the_name_when_both_bind()
    test_with_no_max_whole_node_the_capable_hosts_block_at_the_limit_and_not_below()
    test_max_draining_blocks_at_the_limit_and_not_below()
    test_per_consumer_blocks_at_the_limit_and_not_below()
    test_no_per_consumer_limit_never_blocks()
    test_the_first_cap_in_order_names_a_request_every_cap_blocks()
    test_excess_drops_newest_reservations_first()
    test_no_excess_drops_nothing()
    test_excess_never_returns_a_held_mark_when_held_alone_exceed_the_ceiling()
    test_equal_times_drop_the_greater_request_id_first()
    test_a_host_id_equal_to_a_request_id_is_not_the_same_mark()
    test_older_request_with_only_this_host_blocks()
    test_newer_request_with_only_this_host_does_not_block()
    test_an_older_request_with_another_host_to_go_to_does_not_block()
    test_an_older_request_whose_only_host_is_another_does_not_block()
    test_allow_last_capable_never_blocks()
    test_one_blocking_request_among_others_blocks()
    test_the_variants_have_their_words_and_their_order()
    test_a_mark_knows_its_kind_and_equals_its_copy_until_a_field_differs()
    test_the_records_equal_their_copies_until_a_field_differs()
    print("test_caps: PASS")
