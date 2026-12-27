# =============================================================================
# test_node_swap.mojo: the swap-fact check of a presence row, run on the
# in-memory fake and on the SQLite store.
#
# The port of the checks of crates/js-jobs/src/suite/node_swap.rs as run by
# crates/js-jobs/tests/fake_jobs.rs and crates/js-jobs/tests/sqlite_jobs.rs
# (`job_store_tests!`).
#
# Differences from the Rust tests: Rust runs every check through one macro per
# back end; each check is its own test here on each back end
# (`test_<check>_on_fake`, `test_<check>_on_sqlite`), so a failure names its
# check. A check that fails raises an `Error` that the test lets out.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend
from js_jobs_suite.node_swap import (
    a_beat_writes_the_claim_and_swap_size_it_decides,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_a_beat_writes_the_claim_and_swap_size_it_decides_on_fake() raises:
    """A beat that reports a new claim and swap size writes them into the row
    every server reads, a plain beat keeps them, and the next hello writes its
    own. Catches a beat whose claim is not written (another server, or one
    that adopts the host, would place it by the swap of its hello) and a plain
    beat that drops a claim a beat wrote."""
    a_beat_writes_the_claim_and_swap_size_it_decides(FakeBackend(Flaw.NONE))


def test_a_beat_writes_the_claim_and_swap_size_it_decides_on_sqlite() raises:
    """A beat that reports a new claim and swap size writes them into the row
    every server reads, a plain beat keeps them, and the next hello writes its
    own. Catches a beat whose claim is not written (another server, or one
    that adopts the host, would place it by the swap of its hello) and a plain
    beat that drops a claim a beat wrote."""
    a_beat_writes_the_claim_and_swap_size_it_decides(SqliteBackend())


def main() raises:
    test_a_beat_writes_the_claim_and_swap_size_it_decides_on_fake()
    test_a_beat_writes_the_claim_and_swap_size_it_decides_on_sqlite()
    print("test_node_swap: PASS")
