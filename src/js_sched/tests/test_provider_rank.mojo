# =============================================================================
# test_provider_rank.mojo: `ProviderRank`, a machine provider and its position
# in the order its platform lists the providers.
#
# crates/js-sched/src/provider_rank.rs has no unit test of the struct; the
# tests of crates/js-sched/tests/provider_rank.rs place work with a scheduler
# and come with it. These tests run the struct: its accessors, equality, and
# the order of the derived `Ord` (position first, then provider).
#
# Catches: a rank that orders by provider before position; an equality that
# ignores the position or the provider; a position or provider not kept.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.provider_rank import ProviderRank
from js_types import ProviderId


def _rank(name: String, position: UInt32) raises -> ProviderRank:
    return ProviderRank.new(ProviderId.new(name), position)


def test_a_rank_keeps_its_provider_and_position() raises:
    var rank = _rank("aws", 3)
    assert_equal(rank.position(), UInt32(3))
    assert_equal(rank.provider().as_str(), "aws")
    var direct = ProviderRank(ProviderId.new("gcp"), 0)
    assert_equal(direct.position(), UInt32(0))
    assert_equal(direct.provider().as_str(), "gcp")


def test_ranks_are_equal_only_with_the_same_provider_and_position() raises:
    assert_true(_rank("aws", 1) == _rank("aws", 1))
    assert_false(_rank("aws", 1) != _rank("aws", 1))
    assert_true(_rank("aws", 1) != _rank("aws", 2))
    assert_true(_rank("aws", 1) != _rank("gcp", 1))


def test_ranks_order_by_position_then_provider() raises:
    # Position decides first, though the provider sorts the other way.
    assert_true(_rank("zzz", 0) < _rank("aaa", 1))
    assert_true(_rank("aaa", 1) > _rank("zzz", 0))
    assert_true(_rank("aaa", 1) < _rank("bbb", 1))
    assert_true(_rank("bbb", 1) > _rank("aaa", 1))
    assert_true(_rank("aaa", 1) <= _rank("aaa", 1))
    assert_true(_rank("aaa", 1) >= _rank("aaa", 1))
    assert_true(_rank("aaa", 1) <= _rank("bbb", 1))
    assert_true(_rank("bbb", 1) >= _rank("aaa", 1))
    assert_false(_rank("aaa", 2) <= _rank("zzz", 1))
    assert_false(_rank("aaa", 1) >= _rank("zzz", 2))
    assert_false(_rank("aaa", 1) < _rank("aaa", 1))


def main() raises:
    test_a_rank_keeps_its_provider_and_position()
    test_ranks_are_equal_only_with_the_same_provider_and_position()
    test_ranks_order_by_position_then_provider()
    print("test_provider_rank: PASS")
