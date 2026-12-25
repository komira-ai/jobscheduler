# =============================================================================
# test_fake_flaws_c1_c4.mojo: clauses C1 to C4 fail on a fake with the defect
#   each one catches.
#
# The ported should_panic tests of crates/js-state/tests/fake_conformance.rs
# (non_linearizable_cas_fails_c1, partial_transaction_fails_c2,
#   a_counter_that_survives_an_abort_fails_c2, forgotten_counter_fails_c3,
#   caller_clock_expiry_fails_c4, a_key_live_at_its_exact_expiry_fails_c4).
# Each runs one clause on a fake with one deliberate defect (js_state.Flaw) and
# requires the clause to raise an Error whose text contains the Rust expected
# string (should_panic(expected) is a substring match), so a test also pins the
# reason the clause fails. A clause that does not raise fails the test with a
# message naming the flaw.
# =============================================================================

from std.testing import assert_true

from js_state import Flaw
from js_state_conformance import (
    FakeBackend,
    c1_linearizable_cas,
    c2_atomic_txn,
    c3_monotonic_counter,
    c4_store_clock_expiry,
)


def _expect(flaw: String, got: String, expected: String) raises:
    """Requires that the clause on the flawed fake raised an Error holding
    `expected`; an empty `got` is a clause that passed."""
    assert_true(
        got.byte_length() > 0,
        String("the clause did not fail on the fake with flaw ") + flaw,
    )
    assert_true(
        expected in got,
        String("flaw ") + flaw + String(": expected ") + expected
        + String(" in ") + got,
    )


def _run_c1_linearizable_cas(flaw: Flaw) -> String:
    """Runs `c1_linearizable_cas` on the fake with `flaw`; returns the text of the Error
    it raised, empty when it passed."""
    try:
        c1_linearizable_cas(FakeBackend(flaw))
    except e:
        return String(e)
    return String("")


def _run_c2_atomic_txn(flaw: Flaw) -> String:
    """Runs `c2_atomic_txn` on the fake with `flaw`; returns the text of the Error
    it raised, empty when it passed."""
    try:
        c2_atomic_txn(FakeBackend(flaw))
    except e:
        return String(e)
    return String("")


def _run_c3_monotonic_counter(flaw: Flaw) -> String:
    """Runs `c3_monotonic_counter` on the fake with `flaw`; returns the text of the Error
    it raised, empty when it passed."""
    try:
        c3_monotonic_counter(FakeBackend(flaw))
    except e:
        return String(e)
    return String("")


def _run_c4_store_clock_expiry(flaw: Flaw) -> String:
    """Runs `c4_store_clock_expiry` on the fake with `flaw`; returns the text of the Error
    it raised, empty when it passed."""
    try:
        c4_store_clock_expiry(FakeBackend(flaw))
    except e:
        return String(e)
    return String("")


def test_non_linearizable_cas_fails_c1() raises:
    """A compare-and-set that checks and writes in separate critical sections
    fails C1 with "C1 race". Catches a CAS that lets two racers both win."""
    _expect(
        "NON_LINEARIZABLE_CAS",
        _run_c1_linearizable_cas(Flaw.NON_LINEARIZABLE_CAS),
        "C1 race",
    )


def test_partial_transaction_fails_c2() raises:
    """A transaction that applies operations until one fails fails C2 with "C2
    aborted". Catches a transaction that leaves the writes before the failed
    one behind."""
    _expect(
        "PARTIAL_TXN",
        _run_c2_atomic_txn(Flaw.PARTIAL_TXN),
        "C2 aborted",
    )


def test_a_counter_that_survives_an_abort_fails_c2() raises:
    """A counter kept outside the transaction fails C2: an aborted increment
    is not rolled back, so the next value skips it. Catches a counter that
    survives an abort."""
    _expect(
        "COUNTER_SURVIVES_ABORT",
        _run_c2_atomic_txn(Flaw.COUNTER_SURVIVES_ABORT),
        "C2 counter: a counter incremented in an aborted transaction changed",
    )


def test_forgotten_counter_fails_c3() raises:
    """A counter that is not durable fails C3 with "C3 restart". Catches a
    value reissued after restart."""
    _expect(
        "COUNTER_NOT_DURABLE",
        _run_c3_monotonic_counter(Flaw.COUNTER_NOT_DURABLE),
        "C3 restart",
    )


def test_caller_clock_expiry_fails_c4() raises:
    """Expiry judged by a clock that is not the store's current one fails C4
    with "C4 expiry". Catches a store that trusts the caller's time."""
    _expect(
        "CALLER_CLOCK_EXPIRY",
        _run_c4_store_clock_expiry(Flaw.CALLER_CLOCK_EXPIRY),
        "C4 expiry",
    )


def test_a_key_live_at_its_exact_expiry_fails_c4() raises:
    """A key still live at the reading that equals its expiry fails C4 at the
    boundary. Catches a `<` against `<=` mix-up, the one place the other C4
    steps step over."""
    _expect(
        "INCLUSIVE_EXPIRY",
        _run_c4_store_clock_expiry(Flaw.INCLUSIVE_EXPIRY),
        "C4 boundary: a key whose ttl ends exactly now is expired, and get",
    )


def main() raises:
    test_non_linearizable_cas_fails_c1()
    test_partial_transaction_fails_c2()
    test_a_counter_that_survives_an_abort_fails_c2()
    test_forgotten_counter_fails_c3()
    test_caller_clock_expiry_fails_c4()
    test_a_key_live_at_its_exact_expiry_fails_c4()
    print("test_fake_flaws_c1_c4: PASS")
