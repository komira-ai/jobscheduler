# =============================================================================
# test_start_line.mojo: the start line of the built program names the size of
# each lane it started (docs/design/mojo-jobscheduler.md, step J26), on the
# Postgres store and on the SQLite file beside the state file.
#
# The program has no flag for its workers (the Rust server takes the
# runtime's default): the worker count is the one komira's work-stealing
# runtime picks with none given, `host_probe.service_worker_count()`, which
# the test reads in its own process, whose CPUs and quota the program
# inherits. The store lane has the store's sessions, 8
# (`js_store.lane.DEFAULT_SESSIONS`), on either store; the Listen and Pass
# lanes have one thread each. The version is what the program's `--version`
# prints.
# =============================================================================

from std.testing import assert_equal, assert_true

from host_probe.service_workers import service_worker_count
from js_state_testdb import TestServer
from js_store.lane import DEFAULT_SESSIONS

from js_server_wire.pg import state_database
from js_server_wire.running import Running
from js_server_wire.setup import PROGRAM, files, job_args, joined, scratch, staged, store_args


def _version() raises -> String:
    """The version the program's `--version` prints (its last word)."""
    var args: List[String] = ["--version"]
    var running = Running.start(staged(String(PROGRAM)), args)
    var line = running.stdout_line("js-lease-server")
    var exit = running.wait()
    assert_equal(Int(exit.exit_code), 0)
    var words = line.split(" ")
    return String(words[len(words) - 1])


def _expected(version: String) raises -> String:
    return (
        "INFO js-lease-server: starting "
        + version
        + ": workers "
        + String(service_worker_count())
        + ", store "
        + String(DEFAULT_SESSIONS)
        + ", listen 1, pass 1"
    )


def _start_line_of(args: List[String]) raises -> String:
    """The program's start line, once it is listening; it is then stopped
    with SIGTERM and must exit 0."""
    var running = Running.start(staged(String(PROGRAM)), args)
    _ = running.stdout_line("listening on")
    var line = running.stderr_line("js-lease-server: starting")
    running.terminate()
    var exit = running.wait()
    assert_equal(Int(exit.exit_code), 0, running.stderr)
    return line^


def test_the_start_line_on_postgres_names_each_lane() raises:
    """With `--store` naming a Postgres database: the runtime's default
    workers, the store's 8 sessions, one Listen and one Pass thread, in the
    words of J26's start line."""
    var server = TestServer.start()
    var url = state_database(server, "start_line")
    var dir = scratch("start_line_postgres")
    files(dir)
    var args = joined(job_args(dir, "1h"), store_args(dir, url))
    assert_equal(_start_line_of(args), _expected(_version()))
    server.stop()


def test_the_start_line_on_the_sqlite_file_beside_the_state_file() raises:
    """With no `--store`, the job tables are the SQLite file beside the state
    file: the same lanes, the store lane of the store's 8 sessions."""
    var dir = scratch("start_line_sqlite")
    files(dir)
    var line = _start_line_of(job_args(dir, "1h"))
    assert_equal(line, _expected(_version()))


def main() raises:
    test_the_start_line_on_postgres_names_each_lane()
    test_the_start_line_on_the_sqlite_file_beside_the_state_file()
    print("test_start_line: PASS")
