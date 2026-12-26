# =============================================================================
# test_duties.mojo: every check of duties.mojo, the port of the suite
# module crates/js-jobs/src/suite/duties.rs, on the correct in-memory fake and
# on the SQLite store, one test per check and back end.
#
# The Rust runners are crates/js-jobs/tests/fake_jobs.rs and
# tests/sqlite_jobs.rs, which call every check of every module on each back
# end in one test.
#
# Differences from the Rust tests: each check is a test of its own on each
# back end, so a failure names its check; an assertion failure of a check is
# an Error that the test lets out.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend
from js_jobs_suite.duties import (
    a_duty_is_claimed_by_one_server_for_each_period,
    a_duty_is_due_by_the_store_clock,
    a_failed_claim_is_an_error_and_claims_nothing,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_a_duty_is_claimed_by_one_server_for_each_period_on_fake() raises:
    """a_duty_is_claimed_by_one_server_for_each_period passes on the
    correct in-memory fake: a periodic duty is claimed by the one server
    that finds it due, refused before its period is out, claimed again
    at its end, kept apart from other duties, and lost by a server that
    raced. Catches a claim that two servers both win, one that does not
    wait out its period, and one that lets a duty's claim stand for
    another's."""
    a_duty_is_claimed_by_one_server_for_each_period(FakeBackend(Flaw.NONE))


def test_a_duty_is_claimed_by_one_server_for_each_period_on_sqlite() raises:
    """a_duty_is_claimed_by_one_server_for_each_period passes on the
    SQLite store: a periodic duty is claimed by the one server that
    finds it due, refused before its period is out, claimed again at its
    end, kept apart from other duties, and lost by a server that raced.
    Catches a claim that two servers both win, one that does not wait
    out its period, and one that lets a duty's claim stand for
    another's."""
    a_duty_is_claimed_by_one_server_for_each_period(SqliteBackend())


def test_a_failed_claim_is_an_error_and_claims_nothing_on_fake() raises:
    """a_failed_claim_is_an_error_and_claims_nothing passes on the
    correct in-memory fake: a claim the store fails, or whose store
    cannot read its clock, is an error that writes no row and holds the
    duty from no one. Catches a failed claim taken for a won one, and a
    claim that judges or stamps the row without the store's time."""
    a_failed_claim_is_an_error_and_claims_nothing(FakeBackend(Flaw.NONE))


def test_a_failed_claim_is_an_error_and_claims_nothing_on_sqlite() raises:
    """a_failed_claim_is_an_error_and_claims_nothing passes on the
    SQLite store: a claim the store fails, or whose store cannot read
    its clock, is an error that writes no row and holds the duty from no
    one. Catches a failed claim taken for a won one, and a claim that
    judges or stamps the row without the store's time."""
    a_failed_claim_is_an_error_and_claims_nothing(SqliteBackend())


def test_a_duty_is_due_by_the_store_clock_on_fake() raises:
    """a_duty_is_due_by_the_store_clock passes on the correct in-memory
    fake: a duty's due time is the store's clock plus the period and is
    judged by the store's clock. Catches a due time stamped or compared
    with another clock than the store's."""
    a_duty_is_due_by_the_store_clock(FakeBackend(Flaw.NONE))


def test_a_duty_is_due_by_the_store_clock_on_sqlite() raises:
    """a_duty_is_due_by_the_store_clock passes on the SQLite store: a
    duty's due time is the store's clock plus the period and is judged
    by the store's clock. Catches a due time stamped or compared with
    another clock than the store's."""
    a_duty_is_due_by_the_store_clock(SqliteBackend())


def main() raises:
    test_a_duty_is_claimed_by_one_server_for_each_period_on_fake()
    test_a_duty_is_claimed_by_one_server_for_each_period_on_sqlite()
    test_a_failed_claim_is_an_error_and_claims_nothing_on_fake()
    test_a_failed_claim_is_an_error_and_claims_nothing_on_sqlite()
    test_a_duty_is_due_by_the_store_clock_on_fake()
    test_a_duty_is_due_by_the_store_clock_on_sqlite()
    print("test_duties: PASS")
