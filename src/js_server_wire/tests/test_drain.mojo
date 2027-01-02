# =============================================================================
# test_drain.mojo: SIGTERM drains the built program as the Rust server drains
# (crates/js-lease-server/src/drain.rs): a request running when the stop
# comes is finished and answered, and the program then exits 0.
#
# The request is held running without any timing: the test locks the
# store's table (`pg.HeldLock`), so the program's read of the job waits on
# the lock, and the test sees it waiting in `pg_stat_activity` before it
# sends SIGTERM. Once the program says it is draining, the lock is released:
# the read finishes, its answer is the job, and the program ends.
# =============================================================================

from std.testing import assert_equal, assert_true

from async_rt.runtime.named_thread import NamedThread, ThreadBody
from http_core.codec.types import HttpMethod
from js_state_testdb import TestServer

from js_server_wire.calls import Answer, gateway
from js_server_wire.hosts import known_host_in
from js_server_wire.pg import HeldLock, state_database, waiting
from js_server_wire.running import LINE_POLLS, Running, port_of, value_after
from js_server_wire.setup import PROGRAM, files, job_args, joined, scratch, staged, store_args

comptime _DRAINING = "draining: the readiness route answers 503 until the process exits"
comptime _JOB = '{"spec":{"jobId":"held-job","image":"team/app@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","command":"run","needs":{"cpuMillis":"1500","memoryBytes":"1073741824"},"wallLimitSeconds":"600"}}'


struct _Read(ThreadBody):
    """A read of the job on a thread of its own: it waits while the lock is
    held."""

    var port: UInt16
    var answer: Optional[Answer]
    var failure: String

    def __init__(out self, port: UInt16):
        self.port = port
        self.answer = None
        self.failure = String()

    def run(mut self) raises:
        try:
            self.answer = gateway(self.port, HttpMethod.get(), String("/v1/jobs/held-job"), String())
        except e:
            self.failure = String(e)


def test_a_request_running_at_sigterm_is_answered_and_the_program_exits_0() raises:
    """With one host known (admission takes the job), a read of a job, held
    on the store's lock when SIGTERM comes, is
    answered 200 with the job once the lock goes, after the program said it
    drains; the program then exits 0."""
    var server = TestServer.start()
    var url = state_database(server, "drain")
    known_host_in(url, String("farm-1"))
    var dir = scratch("drain")
    files(dir)
    var args = joined(job_args(dir, "1h"), store_args(dir, url))
    var running = Running.start(staged(String(PROGRAM)), args)
    var said = running.stderr_line("listening for the job service")
    assert_equal(value_after(said, "tls="), "false", said)
    var port = port_of(value_after(said, "addr="))
    var submitted = gateway(port, HttpMethod.post(), String("/v1/jobs"), String(_JOB))
    assert_true(submitted.status == 200 or submitted.status == 201, submitted.body)
    var lock = HeldLock(server, "drain")
    var reader = NamedThread[_Read](String("held-read"), _Read(port))
    var held = False
    for _ in range(LINE_POLLS):
        if waiting(server, "drain") > 0:
            held = True
            break
        running.poll()
    assert_true(held, "the read waits on the lock")
    running.terminate()
    var draining = running.stderr_line(_DRAINING)
    assert_true(_DRAINING in draining)
    lock.release()
    lock.release()
    var read = reader.join()
    for _ in range(20):
        running.poll()
    assert_equal(read.failure, "", running.stderr)
    assert_equal(read.answer.value().status, 200, read.answer.value().body + "\n--- stderr:\n" + running.stderr)
    assert_true("held-job" in read.answer.value().body, read.answer.value().body)
    var exit = running.wait()
    assert_equal(Int(exit.exit_code), 0, running.stderr)
    server.stop()


def main() raises:
    test_a_request_running_at_sigterm_is_answered_and_the_program_exits_0()
    print("test_drain: PASS")
