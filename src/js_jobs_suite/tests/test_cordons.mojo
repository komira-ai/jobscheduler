# =============================================================================
# test_cordons.mojo: every check of the cordons module of the job store suite on the
# in-memory store and on the SQLite store.
#
# The runners of crates/js-jobs/tests/fake_jobs.rs and tests/sqlite_jobs.rs, for the checks of
# the cordons module (cordons.rs).
#
# Differences from the Rust tests: Rust's `job_store_tests!` makes one test per check for each
# back end; here each check has a test function per back end, named
# `test_<check>_on_fake` and `test_<check>_on_sqlite`, and `main` calls every one. A failed
# assertion of a check is an Error that the test lets out.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend

from js_jobs_suite.sqlite_backend import SqliteBackend
from js_jobs_suite.cordons import (
    a_cordon_is_placed_and_renewed_by_its_holder,
    another_holders_cordon_is_left_as_it_was,
    a_take_over_makes_the_cordon_the_askers,
    a_cordon_lapses_with_the_store_clock,
    a_lift_ends_a_cordon_by_the_rule,
    a_cordon_request_that_races_or_fails_writes_nothing,
    a_cordon_row_that_cannot_be_read_is_refused_and_kept_in_force,
    restore_cordon_writes_once_and_never_overwrites,
    restore_cordons_carries_the_bindings_once,
    a_placement_on_a_cordoned_host_commits_nothing,
    a_cordon_taken_during_a_placement_makes_it_stale,
)


def test_a_cordon_is_placed_and_renewed_by_its_holder_on_fake() raises:
    """On the in-memory store, a cordon is placed with its holder and a row that expires
    with it, a renewal never shortens it, an unnamed request extends it and drops its
    holder, and every write moves the written mark. Catches a cordon row that outlives its
    lease, a renewal that shortens the cordon, an extension that keeps the holder, and a
    write that leaves the written mark where it was."""
    a_cordon_is_placed_and_renewed_by_its_holder(FakeBackend(Flaw.NONE))


def test_a_cordon_is_placed_and_renewed_by_its_holder_on_sqlite() raises:
    """On the SQLite store, a cordon is placed with its holder and a row that expires with
    it, a renewal never shortens it, an unnamed request extends it and drops its holder, and
    every write moves the written mark. Catches a cordon row that outlives its lease, a
    renewal that shortens the cordon, an extension that keeps the holder, and a write that
    leaves the written mark where it was."""
    a_cordon_is_placed_and_renewed_by_its_holder(SqliteBackend())


def test_another_holders_cordon_is_left_as_it_was_on_fake() raises:
    """On the in-memory store, a request of another holder changes nothing: no commit is
    made, the row and the written mark stay, and the answer says the cordon is held by
    another. Catches a rewrite of another holder's cordon and a refused request that still
    commits."""
    another_holders_cordon_is_left_as_it_was(FakeBackend(Flaw.NONE))


def test_another_holders_cordon_is_left_as_it_was_on_sqlite() raises:
    """On the SQLite store, a request of another holder changes nothing: no commit is made,
    the row and the written mark stay, and the answer says the cordon is held by another.
    Catches a rewrite of another holder's cordon and a refused request that still commits."""
    another_holders_cordon_is_left_as_it_was(SqliteBackend())


def test_a_take_over_makes_the_cordon_the_askers_on_fake() raises:
    """On the in-memory store, a take-over makes the cordon the asker's, the earlier holder
    is then refused, and a cordon with no holder stays unheld whoever asks. Catches a take-
    over that keeps the old holder and a holder that claims an unnamed cordon."""
    a_take_over_makes_the_cordon_the_askers(FakeBackend(Flaw.NONE))


def test_a_take_over_makes_the_cordon_the_askers_on_sqlite() raises:
    """On the SQLite store, a take-over makes the cordon the asker's, the earlier holder is
    then refused, and a cordon with no holder stays unheld whoever asks. Catches a take-over
    that keeps the old holder and a holder that claims an unnamed cordon."""
    a_take_over_makes_the_cordon_the_askers(SqliteBackend())


def test_a_cordon_lapses_with_the_store_clock_on_fake() raises:
    """On the in-memory store, a cordon lapses with the store's clock: the row is gone,
    nothing is listed, a lift finds nothing and a new request places a cordon. Catches a
    cordon judged on another clock than the store's and a lapsed cordon that still holds."""
    a_cordon_lapses_with_the_store_clock(FakeBackend(Flaw.NONE))


def test_a_cordon_lapses_with_the_store_clock_on_sqlite() raises:
    """On the SQLite store, a cordon lapses with the store's clock: the row is gone, nothing
    is listed, a lift finds nothing and a new request places a cordon. Catches a cordon
    judged on another clock than the store's and a lapsed cordon that still holds."""
    a_cordon_lapses_with_the_store_clock(SqliteBackend())


def test_a_lift_ends_a_cordon_by_the_rule_on_fake() raises:
    """On the in-memory store, a lift ends a cordon by the rule: any holder's when none is
    named, the holder's own, never another's, and a lift of nothing writes nothing. Catches
    a lift that ends another holder's cordon and a lift of nothing that commits."""
    a_lift_ends_a_cordon_by_the_rule(FakeBackend(Flaw.NONE))


def test_a_lift_ends_a_cordon_by_the_rule_on_sqlite() raises:
    """On the SQLite store, a lift ends a cordon by the rule: any holder's when none is
    named, the holder's own, never another's, and a lift of nothing writes nothing. Catches
    a lift that ends another holder's cordon and a lift of nothing that commits."""
    a_lift_ends_a_cordon_by_the_rule(SqliteBackend())


def test_a_cordon_request_that_races_or_fails_writes_nothing_on_fake() raises:
    """On the in-memory store, a cordon, a lift or a restore that loses to a write of the
    row is a conflict that writes nothing, and a failed commit or read is the store's error.
    Catches a request that overwrites a row written since its read and a failure taken for
    success."""
    a_cordon_request_that_races_or_fails_writes_nothing(FakeBackend(Flaw.NONE))


def test_a_cordon_request_that_races_or_fails_writes_nothing_on_sqlite() raises:
    """On the SQLite store, a cordon, a lift or a restore that loses to a write of the row
    is a conflict that writes nothing, and a failed commit or read is the store's error.
    Catches a request that overwrites a row written since its read and a failure taken for
    success."""
    a_cordon_request_that_races_or_fails_writes_nothing(SqliteBackend())


def test_a_cordon_row_that_cannot_be_read_is_refused_and_kept_in_force_on_fake() raises:
    """On the in-memory store, a cordon row that does not parse, that a later build wrote or
    that has no expiry is refused and kept in force, and a key that names no host is passed
    over. Catches a row that cannot be read taken for no cordon, which lets a placement
    through, and a stray key that stops the list."""
    a_cordon_row_that_cannot_be_read_is_refused_and_kept_in_force(FakeBackend(Flaw.NONE))


def test_a_cordon_row_that_cannot_be_read_is_refused_and_kept_in_force_on_sqlite() raises:
    """On the SQLite store, a cordon row that does not parse, that a later build wrote or
    that has no expiry is refused and kept in force, and a key that names no host is passed
    over. Catches a row that cannot be read taken for no cordon, which lets a placement
    through, and a stray key that stops the list."""
    a_cordon_row_that_cannot_be_read_is_refused_and_kept_in_force(SqliteBackend())


def test_restore_cordon_writes_once_and_never_overwrites_on_fake() raises:
    """On the in-memory store, restore_cordon writes a cordon when none is in force, answers
    false and leaves a cordon in force as it is, and writes again once the cordon has
    lapsed. Catches a restore that overwrites a cordon in force."""
    restore_cordon_writes_once_and_never_overwrites(FakeBackend(Flaw.NONE))


def test_restore_cordon_writes_once_and_never_overwrites_on_sqlite() raises:
    """On the SQLite store, restore_cordon writes a cordon when none is in force, answers
    false and leaves a cordon in force as it is, and writes again once the cordon has
    lapsed. Catches a restore that overwrites a cordon in force."""
    restore_cordon_writes_once_and_never_overwrites(SqliteBackend())


def test_restore_cordons_carries_the_bindings_once_on_fake() raises:
    """On the in-memory store, restore_cordons carries the given cordons into the table and
    marks the store, and a later call writes nothing. Catches a cordon written back after
    its lift and a restore that runs twice."""
    restore_cordons_carries_the_bindings_once(FakeBackend(Flaw.NONE))


def test_restore_cordons_carries_the_bindings_once_on_sqlite() raises:
    """On the SQLite store, restore_cordons carries the given cordons into the table and
    marks the store, and a later call writes nothing. Catches a cordon written back after
    its lift and a restore that runs twice."""
    restore_cordons_carries_the_bindings_once(SqliteBackend())


def test_a_placement_on_a_cordoned_host_commits_nothing_on_fake() raises:
    """On the in-memory store, a placement of every kind on a cordoned host commits nothing
    and leaves the job queued, and is made once the cordon has lapsed or been lifted.
    Catches a placement that books a cordoned host and one that stays refused after the
    cordon ends."""
    a_placement_on_a_cordoned_host_commits_nothing(FakeBackend(Flaw.NONE))


def test_a_placement_on_a_cordoned_host_commits_nothing_on_sqlite() raises:
    """On the SQLite store, a placement of every kind on a cordoned host commits nothing and
    leaves the job queued, and is made once the cordon has lapsed or been lifted. Catches a
    placement that books a cordoned host and one that stays refused after the cordon ends."""
    a_placement_on_a_cordoned_host_commits_nothing(SqliteBackend())


def test_a_cordon_taken_during_a_placement_makes_it_stale_on_fake() raises:
    """On the in-memory store, a cordon taken between a placement's reads and its commit
    makes the placement stale and writes nothing, and makes a claimed placement answer host
    cordoned. Catches a placement decided on a cordon list read before another server's
    cordon."""
    a_cordon_taken_during_a_placement_makes_it_stale(FakeBackend(Flaw.NONE))


def test_a_cordon_taken_during_a_placement_makes_it_stale_on_sqlite() raises:
    """On the SQLite store, a cordon taken between a placement's reads and its commit makes
    the placement stale and writes nothing, and makes a claimed placement answer host
    cordoned. Catches a placement decided on a cordon list read before another server's
    cordon."""
    a_cordon_taken_during_a_placement_makes_it_stale(SqliteBackend())


def main() raises:
    """Runs every test of the file and prints `test_cordons: PASS`."""
    test_a_cordon_is_placed_and_renewed_by_its_holder_on_fake()
    test_a_cordon_is_placed_and_renewed_by_its_holder_on_sqlite()
    test_another_holders_cordon_is_left_as_it_was_on_fake()
    test_another_holders_cordon_is_left_as_it_was_on_sqlite()
    test_a_take_over_makes_the_cordon_the_askers_on_fake()
    test_a_take_over_makes_the_cordon_the_askers_on_sqlite()
    test_a_cordon_lapses_with_the_store_clock_on_fake()
    test_a_cordon_lapses_with_the_store_clock_on_sqlite()
    test_a_lift_ends_a_cordon_by_the_rule_on_fake()
    test_a_lift_ends_a_cordon_by_the_rule_on_sqlite()
    test_a_cordon_request_that_races_or_fails_writes_nothing_on_fake()
    test_a_cordon_request_that_races_or_fails_writes_nothing_on_sqlite()
    test_a_cordon_row_that_cannot_be_read_is_refused_and_kept_in_force_on_fake()
    test_a_cordon_row_that_cannot_be_read_is_refused_and_kept_in_force_on_sqlite()
    test_restore_cordon_writes_once_and_never_overwrites_on_fake()
    test_restore_cordon_writes_once_and_never_overwrites_on_sqlite()
    test_restore_cordons_carries_the_bindings_once_on_fake()
    test_restore_cordons_carries_the_bindings_once_on_sqlite()
    test_a_placement_on_a_cordoned_host_commits_nothing_on_fake()
    test_a_placement_on_a_cordoned_host_commits_nothing_on_sqlite()
    test_a_cordon_taken_during_a_placement_makes_it_stale_on_fake()
    test_a_cordon_taken_during_a_placement_makes_it_stale_on_sqlite()
    print("test_cordons: PASS")
