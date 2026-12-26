# =============================================================================
# test_callback_claims.mojo: the checks of callback_claims on the in-memory fake and on SQLite.
#
# The runners of the checks ported from crates/js-jobs/src/suite/callback_claims.rs:
# crates/js-jobs/tests/fake_jobs.rs and tests/sqlite_jobs.rs run every check of the
# suite on the correct fake and on SQLite; here each check of this module is one
# test per back end.
#
# Differences from the Rust tests: one test per check and back end (Rust runs the
# whole suite in one test per back end); the SQLite back end is
# js_jobs_suite.sqlite_backend.SqliteBackend.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend
from js_jobs_suite.callback_claims_a import (
    a_lapsed_callback_claim_is_taken_again,
    one_claim_per_callback_row,
    a_claim_drops_the_entries_no_row_calls_for,
)
from js_jobs_suite.callback_claims_b import (
    each_answer_is_recorded_by_the_claim_that_holds_the_row,
    the_signing_key_is_erased_when_delivery_ends,
    a_callback_past_its_deadline_expires,
    a_deadline_is_cut_to_the_retention_end,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_a_lapsed_callback_claim_is_taken_again_on_fake() raises:
    """On the in-memory fake: a claim holds a due callback for 30 s and counts
    a try, a lapsed claim is handed out again with the same webhook-id, and
    an answer of a lapsed, answered or earlier claim is stale and writes
    nothing. Catches a lapsed claim that is never handed out again, or an
    answer of a claim that no longer holds the row that is recorded."""
    a_lapsed_callback_claim_is_taken_again(FakeBackend(Flaw.NONE))


def test_a_lapsed_callback_claim_is_taken_again_on_sqlite() raises:
    """On the SQLite store: a claim holds a due callback for 30 s and counts a
    try, a lapsed claim is handed out again with the same webhook-id, and an
    answer of a lapsed, answered or earlier claim is stale and writes
    nothing. Catches a lapsed claim that is never handed out again, or an
    answer of a claim that no longer holds the row that is recorded."""
    a_lapsed_callback_claim_is_taken_again(SqliteBackend())


def test_one_claim_per_callback_row_on_fake() raises:
    """On the in-memory fake: two instances share the due rows, each row to one
    claim, up to each limit, a row claimed in between is left to its
    claimer, and a failed read is the store's error with nothing written.
    Catches a row held by two claims, a limit that is not kept, or a failed
    claim that writes."""
    one_claim_per_callback_row(FakeBackend(Flaw.NONE))


def test_one_claim_per_callback_row_on_sqlite() raises:
    """On the SQLite store: two instances share the due rows, each row to one
    claim, up to each limit, a row claimed in between is left to its
    claimer, and a failed read is the store's error with nothing written.
    Catches a row held by two claims, a limit that is not kept, or a failed
    claim that writes."""
    one_claim_per_callback_row(SqliteBackend())


def test_a_claim_drops_the_entries_no_row_calls_for_on_fake() raises:
    """On the in-memory fake: a claim deletes the due entries whose row is gone
    or no longer calls for them, and leaves an entry that names no job and a
    row this build cannot read as they are. Catches a claim that keeps a
    stale due entry, or deletes an entry a later build wrote."""
    a_claim_drops_the_entries_no_row_calls_for(FakeBackend(Flaw.NONE))


def test_a_claim_drops_the_entries_no_row_calls_for_on_sqlite() raises:
    """On the SQLite store: a claim deletes the due entries whose row is gone
    or no longer calls for them, and leaves an entry that names no job and a
    row this build cannot read as they are. Catches a claim that keeps a
    stale due entry, or deletes an entry a later build wrote."""
    a_claim_drops_the_entries_no_row_calls_for(SqliteBackend())


def test_each_answer_is_recorded_by_the_claim_that_holds_the_row_on_fake() raises:
    """On the in-memory fake: each answer of the holding claim is recorded
    (delivered, abandoned, a failure with its doubling wait up to ten
    minutes), the status follows the row, and a raced or unreadable answer
    is stale or the store's error. Catches an answer that is lost, a wait
    that does not double or does not cap, or an answer recorded for a row
    another writer changed."""
    each_answer_is_recorded_by_the_claim_that_holds_the_row(FakeBackend(Flaw.NONE))


def test_each_answer_is_recorded_by_the_claim_that_holds_the_row_on_sqlite() raises:
    """On the SQLite store: each answer of the holding claim is recorded
    (delivered, abandoned, a failure with its doubling wait up to ten
    minutes), the status follows the row, and a raced or unreadable answer
    is stale or the store's error. Catches an answer that is lost, a wait
    that does not double or does not cap, or an answer recorded for a row
    another writer changed."""
    each_answer_is_recorded_by_the_claim_that_holds_the_row(SqliteBackend())


def test_the_signing_key_is_erased_when_delivery_ends_on_fake() raises:
    """On the in-memory fake: the signing key is erased from the callback row
    at delivered, abandoned and expired, while a failed try keeps it.
    Catches a key that stays in the row after the delivery ends, or one
    erased by a failed try."""
    the_signing_key_is_erased_when_delivery_ends(FakeBackend(Flaw.NONE))


def test_the_signing_key_is_erased_when_delivery_ends_on_sqlite() raises:
    """On the SQLite store: the signing key is erased from the callback row at
    delivered, abandoned and expired, while a failed try keeps it. Catches a
    key that stays in the row after the delivery ends, or one erased by a
    failed try."""
    the_signing_key_is_erased_when_delivery_ends(SqliteBackend())


def test_a_callback_past_its_deadline_expires_on_fake() raises:
    """On the in-memory fake: a callback past its deadline expires at a claim
    or a failed answer, with the key erased, no due entry and no try
    counted. Catches a callback sent after its deadline, or an expiry that
    counts a try."""
    a_callback_past_its_deadline_expires(FakeBackend(Flaw.NONE))


def test_a_callback_past_its_deadline_expires_on_sqlite() raises:
    """On the SQLite store: a callback past its deadline expires at a claim or
    a failed answer, with the key erased, no due entry and no try counted.
    Catches a callback sent after its deadline, or an expiry that counts a
    try."""
    a_callback_past_its_deadline_expires(SqliteBackend())


def test_a_deadline_is_cut_to_the_retention_end_on_fake() raises:
    """On the in-memory fake: the deadline is the job's end plus the deadline
    asked (a day by default), cut to the retention end. Catches a delivery
    deadline that outlives the job's retention."""
    a_deadline_is_cut_to_the_retention_end(FakeBackend(Flaw.NONE))


def test_a_deadline_is_cut_to_the_retention_end_on_sqlite() raises:
    """On the SQLite store: the deadline is the job's end plus the deadline
    asked (a day by default), cut to the retention end. Catches a delivery
    deadline that outlives the job's retention."""
    a_deadline_is_cut_to_the_retention_end(SqliteBackend())


def main() raises:
    test_a_lapsed_callback_claim_is_taken_again_on_fake()
    test_a_lapsed_callback_claim_is_taken_again_on_sqlite()
    test_one_claim_per_callback_row_on_fake()
    test_one_claim_per_callback_row_on_sqlite()
    test_a_claim_drops_the_entries_no_row_calls_for_on_fake()
    test_a_claim_drops_the_entries_no_row_calls_for_on_sqlite()
    test_each_answer_is_recorded_by_the_claim_that_holds_the_row_on_fake()
    test_each_answer_is_recorded_by_the_claim_that_holds_the_row_on_sqlite()
    test_the_signing_key_is_erased_when_delivery_ends_on_fake()
    test_the_signing_key_is_erased_when_delivery_ends_on_sqlite()
    test_a_callback_past_its_deadline_expires_on_fake()
    test_a_callback_past_its_deadline_expires_on_sqlite()
    test_a_deadline_is_cut_to_the_retention_end_on_fake()
    test_a_deadline_is_cut_to_the_retention_end_on_sqlite()
    print("test_callback_claims: PASS")
