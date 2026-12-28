# =============================================================================
# test_fake_conformance.mojo: the in-memory fake against the conformance suite.
#
# The ported tests of crates/js-state/tests/fake_conformance.rs
# (`the_correct_fake_passes_every_clause`, `errors_say_what_failed`), plus one
# test per clause on the correct fake, so a failure names its clause. The tests
# of the fake with a deliberate defect are in test_fake_flaws_c1_c4.mojo,
# test_fake_flaws_c5_c7.mojo, test_fake_flaws_c8.mojo and
# test_fake_flaws_c8_more.mojo.
#
# Differences from the Rust tests: the per-clause tests are new (Rust runs the
# clauses only through `run_all` on the fake); an assertion failure of a clause
# is an Error that the test lets out, so the runner shows the clause's message.
# =============================================================================

from std.testing import assert_equal

from js_state import Conflict, Flaw, StoreError
from js_state_conformance import (
    FakeBackend,
    a_stamped_txn_is_built_from_the_store_clock_and_applied_as_built,
    c1_linearizable_cas,
    c2_atomic_txn,
    c3_monotonic_counter,
    c4_store_clock_expiry,
    c5_feed_trim,
    c5_ordered_feed,
    c5_prefix_edges,
    c6_durable_ack,
    c7_group_commit,
    c8_bounded_range_scan,
    get_many_reads_each_live_key_once_in_key_order,
    run_all,
)


def test_the_correct_fake_passes_every_clause() raises:
    """The fake without a defect passes every clause of the suite. Catches a
    fake, or a clause, that disagrees with the store's contract."""
    run_all(FakeBackend(Flaw.NONE))


def test_the_correct_fake_passes_c1() raises:
    """The fake without a defect passes C1, the linearizable compare-and-set."""
    c1_linearizable_cas(FakeBackend(Flaw.NONE))


def test_the_correct_fake_passes_c2() raises:
    """The fake without a defect passes C2, the atomic transaction."""
    c2_atomic_txn(FakeBackend(Flaw.NONE))


def test_the_correct_fake_passes_c3() raises:
    """The fake without a defect passes C3, the monotonic counter."""
    c3_monotonic_counter(FakeBackend(Flaw.NONE))


def test_the_correct_fake_passes_c4() raises:
    """The fake without a defect passes C4, expiry by the store clock."""
    c4_store_clock_expiry(FakeBackend(Flaw.NONE))


def test_the_correct_fake_passes_c5_ordered_feed() raises:
    """The fake without a defect passes C5, the ordered change feed."""
    c5_ordered_feed(FakeBackend(Flaw.NONE))


def test_the_correct_fake_passes_c5_prefix_edges() raises:
    """The fake without a defect passes the C5 prefix scans at the byte-order
    edges."""
    c5_prefix_edges(FakeBackend(Flaw.NONE))


def test_the_correct_fake_passes_c5_feed_trim() raises:
    """The fake without a defect passes the C5 trim and stale-cursor clause."""
    c5_feed_trim(FakeBackend(Flaw.NONE))


def test_the_correct_fake_passes_c6() raises:
    """The fake without a defect passes C6, the durable acknowledgement."""
    c6_durable_ack(FakeBackend(Flaw.NONE))


def test_the_correct_fake_passes_c7() raises:
    """The fake without a defect passes C7, the group commit."""
    c7_group_commit(FakeBackend(Flaw.NONE))


def test_the_correct_fake_passes_c8() raises:
    """The fake without a defect passes C8, the bounded range scan."""
    c8_bounded_range_scan(FakeBackend(Flaw.NONE))


def test_the_correct_fake_passes_get_many() raises:
    """The fake without a defect reads each live key once, in key order."""
    get_many_reads_each_live_key_once_in_key_order(FakeBackend(Flaw.NONE))


def test_the_correct_fake_passes_the_stamped_txn_clause() raises:
    """The fake without a defect builds a stamped transaction from the store
    clock and applies it as built."""
    a_stamped_txn_is_built_from_the_store_clock_and_applied_as_built(
        FakeBackend(Flaw.NONE)
    )


def test_errors_say_what_failed() raises:
    """Each error says what failed: a conflict names its operation and key, a
    failure carries the backend's words, and a lost connection says so."""
    var conflict = Conflict(2, "k")
    assert_equal(
        String(conflict), "operation 2 on \"k\" failed its precondition"
    )
    assert_equal(
        String(StoreError.failed("disk full")),
        "state store failure: disk full",
    )
    assert_equal(
        String(StoreError.disconnected("connection closed")),
        "state store connection lost: connection closed",
    )


def main() raises:
    test_the_correct_fake_passes_every_clause()
    test_the_correct_fake_passes_c1()
    test_the_correct_fake_passes_c2()
    test_the_correct_fake_passes_c3()
    test_the_correct_fake_passes_c4()
    test_the_correct_fake_passes_c5_ordered_feed()
    test_the_correct_fake_passes_c5_prefix_edges()
    test_the_correct_fake_passes_c5_feed_trim()
    test_the_correct_fake_passes_c6()
    test_the_correct_fake_passes_c7()
    test_the_correct_fake_passes_c8()
    test_the_correct_fake_passes_get_many()
    test_the_correct_fake_passes_the_stamped_txn_clause()
    test_errors_say_what_failed()
    print("test_fake_conformance: PASS")
