# =============================================================================
# test_host_live.mojo: the checks of the hello of a host whose row is live,
# on the in-memory fake and on SQLite.
#
# The runner of the checks of crates/js-jobs/src/suite/host_live.rs: crates/js-jobs/tests/fake_jobs.rs
# and tests/sqlite_jobs.rs run them through the macro `job_store_tests!`; here each check is one test on
# each back end, so a failure names its check and its back end.
#
# Differences from the Rust tests: a check that fails raises an Error whose text starts with its name,
# which the test lets out; the SQLite back end gives each store a directory of its own.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend

from js_jobs_suite.sqlite_backend import SqliteBackend
from js_jobs_suite.host_live import (
    a_hello_of_a_live_host_is_refused_unless_it_names_the_rows_process,
    a_hello_that_loses_the_row_to_another_process_is_refused,
)


def test_a_hello_of_a_live_host_is_refused_unless_it_names_the_rows_process_on_fake() raises:
    """On the in-memory fake: a hello of a host whose row was heard within the grace is refused,
    writing nothing, unless it names the row's agent process; the row's own process takes the
    host over at once with the next epoch, the host is still live at exactly the grace and open
    to any process a moment later, and a failed clock or commit writes nothing. Catches a hello
    written over a live host's row (two agent processes holding one host), a re-hello of the
    same process refused until the grace runs out, an agent that names no process matched to a
    row that names none, an off-by-one at the grace, and a liveness judged by any clock but the
    store's.
    """
    a_hello_of_a_live_host_is_refused_unless_it_names_the_rows_process(FakeBackend(Flaw.NONE))


def test_a_hello_of_a_live_host_is_refused_unless_it_names_the_rows_process_on_sqlite() raises:
    """On the SQLite store: a hello of a host whose row was heard within the grace is refused,
    writing nothing, unless it names the row's agent process; the row's own process takes the
    host over at once with the next epoch, the host is still live at exactly the grace and open
    to any process a moment later, and a failed clock or commit writes nothing. Catches a hello
    written over a live host's row (two agent processes holding one host), a re-hello of the
    same process refused until the grace runs out, an agent that names no process matched to a
    row that names none, an off-by-one at the grace, and a liveness judged by any clock but the
    store's.
    """
    a_hello_of_a_live_host_is_refused_unless_it_names_the_rows_process(SqliteBackend())


def test_a_hello_that_loses_the_row_to_another_process_is_refused_on_fake() raises:
    """On the in-memory fake: a hello whose write loses the row to another server's hello, of a
    host known or new, is judged on the row read again: refused when the other's hello was of
    another agent process, written with the epoch after the other's when it was of the same
    process. Catches a judgement made only on the row read before the write, so that two servers
    each admit a hello of one host by two agent processes at once.
    """
    a_hello_that_loses_the_row_to_another_process_is_refused(FakeBackend(Flaw.NONE))


def test_a_hello_that_loses_the_row_to_another_process_is_refused_on_sqlite() raises:
    """On the SQLite store: a hello whose write loses the row to another server's hello, of a host
    known or new, is judged on the row read again: refused when the other's hello was of another
    agent process, written with the epoch after the other's when it was of the same process.
    Catches a judgement made only on the row read before the write, so that two servers each
    admit a hello of one host by two agent processes at once.
    """
    a_hello_that_loses_the_row_to_another_process_is_refused(SqliteBackend())


def main() raises:
    test_a_hello_of_a_live_host_is_refused_unless_it_names_the_rows_process_on_fake()
    test_a_hello_of_a_live_host_is_refused_unless_it_names_the_rows_process_on_sqlite()
    test_a_hello_that_loses_the_row_to_another_process_is_refused_on_fake()
    test_a_hello_that_loses_the_row_to_another_process_is_refused_on_sqlite()
    print("test_host_live: PASS")
