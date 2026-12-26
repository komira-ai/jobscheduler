# =============================================================================
# test_pools.mojo: the checks of the admission of a host to a pool of a bounded size, on the fake and on SQLite.
#
# Runs every check of crates/js-jobs/src/suite/pools.rs (ported in
# js_jobs_suite) once on the in-memory fake without a flaw and once on the SQLite
# back end, one test per check and back end, as crates/js-jobs/tests/fake_jobs.rs
# and sqlite_jobs.rs run them.
#
# Differences from the Rust tests: the fake runs without a flaw only; the checks
# that Rust runs against a fake with a deliberate defect are in the package's
# flawed-fake tests. A failed assertion of a check is an Error whose text starts
# with the check's name, which the runner shows.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend
from js_jobs_suite.pools import (
    a_pool_admits_new_hosts_up_to_its_cap_and_a_known_host_always,
    an_admission_that_loses_the_pool_row_counts_again,
    pool_admits_judges_as_the_admission_does_and_writes_nothing,
    two_servers_admitting_hosts_one_slot_from_the_cap_admit_exactly_one,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_a_pool_admits_new_hosts_up_to_its_cap_and_a_known_host_always_on_fake() raises:
    """A pool admits a host new to it while it holds fewer than its cap and
    refuses it at the cap, writing nothing; a known host is admitted again
    whatever the count; a cap of 0 admits no new host; the rows of another
    pool and the rows this build cannot read are not counted; a failed commit
    writes nothing. On the in-memory fake without a flaw. Catches a cap
    counted off by one, a count that includes another pool's rows or rows that
    cannot be read, a re-hello of a known host refused because its pool is
    full, and a refusal that leaves a row behind."""
    a_pool_admits_new_hosts_up_to_its_cap_and_a_known_host_always(FakeBackend(Flaw.NONE))


def test_a_pool_admits_new_hosts_up_to_its_cap_and_a_known_host_always_on_sqlite() raises:
    """A pool admits a host new to it while it holds fewer than its cap and
    refuses it at the cap, writing nothing; a known host is admitted again
    whatever the count; a cap of 0 admits no new host; the rows of another
    pool and the rows this build cannot read are not counted; a failed commit
    writes nothing. On the SQLite back end. Catches a cap counted off by one,
    a count that includes another pool's rows or rows that cannot be read, a
    re-hello of a known host refused because its pool is full, and a refusal
    that leaves a row behind."""
    a_pool_admits_new_hosts_up_to_its_cap_and_a_known_host_always(SqliteBackend())


def test_an_admission_that_loses_the_pool_row_counts_again_on_fake() raises:
    """A hello whose commit loses the pool's admission row to another server's
    admission counts the pool again: refused when the other's row fills the
    pool, admitted on the second round when room is left. On the in-memory
    fake without a flaw. Catches an admission that commits on a count made
    before the other's row, and one that gives up when it loses the race
    instead of counting again."""
    an_admission_that_loses_the_pool_row_counts_again(FakeBackend(Flaw.NONE))


def test_an_admission_that_loses_the_pool_row_counts_again_on_sqlite() raises:
    """A hello whose commit loses the pool's admission row to another server's
    admission counts the pool again: refused when the other's row fills the
    pool, admitted on the second round when room is left. On the SQLite back
    end. Catches an admission that commits on a count made before the other's
    row, and one that gives up when it loses the race instead of counting
    again."""
    an_admission_that_loses_the_pool_row_counts_again(SqliteBackend())


def test_two_servers_admitting_hosts_one_slot_from_the_cap_admit_exactly_one_on_fake() raises:
    """Two servers that admit new hosts to a pool one slot from its cap at the
    same moment admit exactly one, over many pools, with the two hellos
    released together; the pool holds its cap and no more. On the in-memory
    fake without a flaw. Catches an admission that counts the pool without the
    admission row's version, so that both commit and the pool passes its cap."""
    two_servers_admitting_hosts_one_slot_from_the_cap_admit_exactly_one(FakeBackend(Flaw.NONE))


def test_two_servers_admitting_hosts_one_slot_from_the_cap_admit_exactly_one_on_sqlite() raises:
    """Two servers that admit new hosts to a pool one slot from its cap at the
    same moment admit exactly one, over many pools, with the two hellos
    released together; the pool holds its cap and no more. On the SQLite back
    end. Catches an admission that counts the pool without the admission row's
    version, so that both commit and the pool passes its cap."""
    two_servers_admitting_hosts_one_slot_from_the_cap_admit_exactly_one(SqliteBackend())


def test_pool_admits_judges_as_the_admission_does_and_writes_nothing_on_fake() raises:
    """pool_admits answers what hello_node_in_pool would, writing nothing: a new
    host below the cap, not at it, a known host whatever the count, other
    pools not counted, and a failed read is the store's error. On the in-
    memory fake without a flaw. Catches a judge that admits a new host at the
    cap (the hello would then write a binding and be refused only at its row),
    one that refuses a known host's re-hello, and one that writes."""
    pool_admits_judges_as_the_admission_does_and_writes_nothing(FakeBackend(Flaw.NONE))


def test_pool_admits_judges_as_the_admission_does_and_writes_nothing_on_sqlite() raises:
    """pool_admits answers what hello_node_in_pool would, writing nothing: a new
    host below the cap, not at it, a known host whatever the count, other
    pools not counted, and a failed read is the store's error. On the SQLite
    back end. Catches a judge that admits a new host at the cap (the hello
    would then write a binding and be refused only at its row), one that
    refuses a known host's re-hello, and one that writes."""
    pool_admits_judges_as_the_admission_does_and_writes_nothing(SqliteBackend())


def main() raises:
    """Runs every test of the file."""
    test_a_pool_admits_new_hosts_up_to_its_cap_and_a_known_host_always_on_fake()
    test_a_pool_admits_new_hosts_up_to_its_cap_and_a_known_host_always_on_sqlite()
    test_an_admission_that_loses_the_pool_row_counts_again_on_fake()
    test_an_admission_that_loses_the_pool_row_counts_again_on_sqlite()
    test_two_servers_admitting_hosts_one_slot_from_the_cap_admit_exactly_one_on_fake()
    test_two_servers_admitting_hosts_one_slot_from_the_cap_admit_exactly_one_on_sqlite()
    test_pool_admits_judges_as_the_admission_does_and_writes_nothing_on_fake()
    test_pool_admits_judges_as_the_admission_does_and_writes_nothing_on_sqlite()
    print("test_pools: PASS")
