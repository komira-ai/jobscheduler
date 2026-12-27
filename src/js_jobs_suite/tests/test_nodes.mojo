# =============================================================================
# test_nodes.mojo: the checks of the job store suite's nodes module, each on the
# in-memory store and on the SQLite store.
#
# The ported runners of crates/js-jobs/tests/fake_jobs.rs and
# crates/js-jobs/tests/sqlite_jobs.rs, which run every check of
# crates/js-jobs/src/suite/nodes.rs through `job_store_tests!`, as one test per check and
# back end so that a failure names its check and its store.
#
# Differences from the Rust tests: Rust's macro runs every check of every suite
# file on each store in one test binary; here the checks of this module have a
# file of their own. The SQLite store gets a directory of its own for every check
# (src/js_jobs_suite/js_jobs_suite/sqlite_backend.mojo). A failing check raises
# an `Error` whose text starts with the check's name.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend

from js_jobs_suite.sqlite_backend import SqliteBackend
from js_jobs_suite.nodes_a import (
    two_servers_beating_one_host_at_once_apply_each_beat_once,
    a_beat_or_hello_that_loses_its_version_reads_the_row_again,
    a_beat_of_an_old_epoch_after_a_newer_hello_is_stale,
    a_beat_through_one_server_is_read_by_another,
)
from js_jobs_suite.nodes_b import (
    a_hosts_orphans_are_kept_by_its_beats_and_hellos,
    each_hello_writes_its_own_agent_version,
    heard_at_is_the_store_clock_and_judges_live_nodes,
    a_node_row_without_the_optional_fields_reads_and_keeps_a_later_builds_field,
    forget_node_deletes_only_the_row_it_read_and_a_failed_write_changes_nothing,
)


def test_two_servers_beating_one_host_at_once_apply_each_beat_once_on_fake() raises:
    """On the in-memory store, two servers that beat one host at once apply
    each beat once: of two beats of one sequence one is applied and the
    other superseded, the newer of two adjacent sequences is always applied,
    the row's version moves on every round and no applied beat's update is
    lost. Catches a beat written over a row it did not read, a lost race
    that applies its beat anyway, and a version answered that is not the
    row's."""
    two_servers_beating_one_host_at_once_apply_each_beat_once(FakeBackend(Flaw.NONE))


def test_two_servers_beating_one_host_at_once_apply_each_beat_once_on_sqlite() raises:
    """On the SQLite store, two servers that beat one host at once apply each
    beat once: of two beats of one sequence one is applied and the other
    superseded, the newer of two adjacent sequences is always applied, the
    row's version moves on every round and no applied beat's update is lost.
    Catches a beat written over a row it did not read, a lost race that
    applies its beat anyway, and a version answered that is not the row's."""
    two_servers_beating_one_host_at_once_apply_each_beat_once(SqliteBackend())


def test_a_beat_or_hello_that_loses_its_version_reads_the_row_again_on_fake() raises:
    """On the in-memory store, a beat or hello whose write loses its version to
    another server reads the row again and is judged on it: a repeated
    sequence is superseded without its update made again, a newer one is
    applied over the other's row, two unsequenced beats are both applied,
    and two hellos take two epochs. Catches a lost race answered as applied,
    an update made on the row before the race, and two hellos that share an
    epoch."""
    a_beat_or_hello_that_loses_its_version_reads_the_row_again(FakeBackend(Flaw.NONE))


def test_a_beat_or_hello_that_loses_its_version_reads_the_row_again_on_sqlite() raises:
    """On the SQLite store, a beat or hello whose write loses its version to
    another server reads the row again and is judged on it: a repeated
    sequence is superseded without its update made again, a newer one is
    applied over the other's row, two unsequenced beats are both applied,
    and two hellos take two epochs. Catches a lost race answered as applied,
    an update made on the row before the race, and two hellos that share an
    epoch."""
    a_beat_or_hello_that_loses_its_version_reads_the_row_again(SqliteBackend())


def test_a_beat_of_an_old_epoch_after_a_newer_hello_is_stale_on_fake() raises:
    """On the in-memory store, a hello starts the host's session afresh, a beat
    of an old epoch is stale and one of an epoch no hello gave has no
    session, neither writes nor calls its update, and the new epoch's
    sequence is judged on its own beats. Catches an old session's beat
    applied after a newer hello, a sequence carried across a hello, and a
    hello that keeps the last session's listing state."""
    a_beat_of_an_old_epoch_after_a_newer_hello_is_stale(FakeBackend(Flaw.NONE))


def test_a_beat_of_an_old_epoch_after_a_newer_hello_is_stale_on_sqlite() raises:
    """On the SQLite store, a hello starts the host's session afresh, a beat of
    an old epoch is stale and one of an epoch no hello gave has no session,
    neither writes nor calls its update, and the new epoch's sequence is
    judged on its own beats. Catches an old session's beat applied after a
    newer hello, a sequence carried across a hello, and a hello that keeps
    the last session's listing state."""
    a_beat_of_an_old_epoch_after_a_newer_hello_is_stale(SqliteBackend())


def test_a_beat_through_one_server_is_read_by_another_on_fake() raises:
    """On the in-memory store, a hello and a beat applied through one server
    are read by another server's read_node and live_nodes with the version
    the write answered, and the other server judges a beat on that row.
    Catches a server that answers a host's session from what it wrote itself
    rather than from the row, and a beat that drops the agent version."""
    a_beat_through_one_server_is_read_by_another(FakeBackend(Flaw.NONE))


def test_a_beat_through_one_server_is_read_by_another_on_sqlite() raises:
    """On the SQLite store, a hello and a beat applied through one server are
    read by another server's read_node and live_nodes with the version the
    write answered, and the other server judges a beat on that row. Catches
    a server that answers a host's session from what it wrote itself rather
    than from the row, and a beat that drops the agent version."""
    a_beat_through_one_server_is_read_by_another(SqliteBackend())


def test_a_hosts_orphans_are_kept_by_its_beats_and_hellos_on_fake() raises:
    """On the in-memory store, a host's orphans are written by a settle, read
    back on every server, and kept with their first-seen times and an
    operator's ask to end one by a beat and by a later hello. Catches
    orphans a backend drops, an age that starts again at each hello, and an
    operator's end a hello forgets."""
    a_hosts_orphans_are_kept_by_its_beats_and_hellos(FakeBackend(Flaw.NONE))


def test_a_hosts_orphans_are_kept_by_its_beats_and_hellos_on_sqlite() raises:
    """On the SQLite store, a host's orphans are written by a settle, read back
    on every server, and kept with their first-seen times and an operator's
    ask to end one by a beat and by a later hello. Catches orphans a backend
    drops, an age that starts again at each hello, and an operator's end a
    hello forgets."""
    a_hosts_orphans_are_kept_by_its_beats_and_hellos(SqliteBackend())


def test_each_hello_writes_its_own_agent_version_on_fake() raises:
    """On the in-memory store, each hello writes the agent version it gives: a
    settle keeps it, a later hello with another version replaces it and one
    with none leaves none. Catches a version carried across a hello into the
    next session and a settle that drops it."""
    each_hello_writes_its_own_agent_version(FakeBackend(Flaw.NONE))


def test_each_hello_writes_its_own_agent_version_on_sqlite() raises:
    """On the SQLite store, each hello writes the agent version it gives: a
    settle keeps it, a later hello with another version replaces it and one
    with none leaves none. Catches a version carried across a hello into the
    next session and a settle that drops it."""
    each_hello_writes_its_own_agent_version(SqliteBackend())


def test_heard_at_is_the_store_clock_and_judges_live_nodes_on_fake() raises:
    """On the in-memory store, heard_at is the store's clock at the hello or
    applied beat and live_nodes judges it by that clock, live up to the
    grace and not a moment past it, and a store whose clock cannot be read
    fails the hello, the beat and the list and writes nothing. Catches a
    heard_at stamped from the process's clock, a liveness judged by it, an
    off-by-one at the grace, and a stamp made from no reading."""
    heard_at_is_the_store_clock_and_judges_live_nodes(FakeBackend(Flaw.NONE))


def test_heard_at_is_the_store_clock_and_judges_live_nodes_on_sqlite() raises:
    """On the SQLite store, heard_at is the store's clock at the hello or
    applied beat and live_nodes judges it by that clock, live up to the
    grace and not a moment past it, and a store whose clock cannot be read
    fails the hello, the beat and the list and writes nothing. Catches a
    heard_at stamped from the process's clock, a liveness judged by it, an
    off-by-one at the grace, and a stamp made from no reading."""
    heard_at_is_the_store_clock_and_judges_live_nodes(SqliteBackend())


def test_a_node_row_without_the_optional_fields_reads_and_keeps_a_later_builds_field_on_fake() raises:
    """On the in-memory store, a node row an earlier build wrote reads with
    every other field at its default and is beaten and said hello to, a
    later build's field is kept by both, and a row this build cannot read is
    an error to read, hello and beat, left out of live_nodes and forgotten
    at its version. Catches a row without the optional fields refused, a
    later build's field lost on a rewrite, and an unreadable row written
    over, taken as absent, or failing the whole list."""
    a_node_row_without_the_optional_fields_reads_and_keeps_a_later_builds_field(FakeBackend(Flaw.NONE))


def test_a_node_row_without_the_optional_fields_reads_and_keeps_a_later_builds_field_on_sqlite() raises:
    """On the SQLite store, a node row an earlier build wrote reads with every
    other field at its default and is beaten and said hello to, a later
    build's field is kept by both, and a row this build cannot read is an
    error to read, hello and beat, left out of live_nodes and forgotten at
    its version. Catches a row without the optional fields refused, a later
    build's field lost on a rewrite, and an unreadable row written over,
    taken as absent, or failing the whole list."""
    a_node_row_without_the_optional_fields_reads_and_keeps_a_later_builds_field(SqliteBackend())


def test_forget_node_deletes_only_the_row_it_read_and_a_failed_write_changes_nothing_on_fake() raises:
    """On the in-memory store, forget_node deletes a host's row only at the
    version it is given, an absent row deletes nothing, and a failed commit
    is the store's error and changes nothing for a forget, a hello and a
    beat. Catches a forget that deletes a row a beat has just written, and a
    failed write answered as done."""
    forget_node_deletes_only_the_row_it_read_and_a_failed_write_changes_nothing(FakeBackend(Flaw.NONE))


def test_forget_node_deletes_only_the_row_it_read_and_a_failed_write_changes_nothing_on_sqlite() raises:
    """On the SQLite store, forget_node deletes a host's row only at the
    version it is given, an absent row deletes nothing, and a failed commit
    is the store's error and changes nothing for a forget, a hello and a
    beat. Catches a forget that deletes a row a beat has just written, and a
    failed write answered as done."""
    forget_node_deletes_only_the_row_it_read_and_a_failed_write_changes_nothing(SqliteBackend())


def main() raises:
    test_two_servers_beating_one_host_at_once_apply_each_beat_once_on_fake()
    test_two_servers_beating_one_host_at_once_apply_each_beat_once_on_sqlite()
    test_a_beat_or_hello_that_loses_its_version_reads_the_row_again_on_fake()
    test_a_beat_or_hello_that_loses_its_version_reads_the_row_again_on_sqlite()
    test_a_beat_of_an_old_epoch_after_a_newer_hello_is_stale_on_fake()
    test_a_beat_of_an_old_epoch_after_a_newer_hello_is_stale_on_sqlite()
    test_a_beat_through_one_server_is_read_by_another_on_fake()
    test_a_beat_through_one_server_is_read_by_another_on_sqlite()
    test_a_hosts_orphans_are_kept_by_its_beats_and_hellos_on_fake()
    test_a_hosts_orphans_are_kept_by_its_beats_and_hellos_on_sqlite()
    test_each_hello_writes_its_own_agent_version_on_fake()
    test_each_hello_writes_its_own_agent_version_on_sqlite()
    test_heard_at_is_the_store_clock_and_judges_live_nodes_on_fake()
    test_heard_at_is_the_store_clock_and_judges_live_nodes_on_sqlite()
    test_a_node_row_without_the_optional_fields_reads_and_keeps_a_later_builds_field_on_fake()
    test_a_node_row_without_the_optional_fields_reads_and_keeps_a_later_builds_field_on_sqlite()
    test_forget_node_deletes_only_the_row_it_read_and_a_failed_write_changes_nothing_on_fake()
    test_forget_node_deletes_only_the_row_it_read_and_a_failed_write_changes_nothing_on_sqlite()
    print("test_nodes: PASS")
