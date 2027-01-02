# =============================================================================
# test_tick.mojo: the built program's own tick, over the wire.
#
# The program (its test build, whose clock reads the offset a file holds)
# ticks every hour and keeps an ended job for a minute. A job is submitted and
# cancelled through the gateway: it has ended, and it is still read, since no
# tick has come. The test then moves the program's clock two hours on and
# calls nothing but the gateway: the job is then gone (404 `unknown-job`),
# deleted by the job pass of the tick the server scheduled and ran itself
# (`Running.tick_if_due`, `TickCall` on the store lane, `agents.tick`), as
# the Rust server's `tick_loop` runs it (crates/js-lease-server/src/ticker.rs).
#
# The wait for the deletion is a bounded number of reads, each after one poll
# of the program's output; no read is timed.
# =============================================================================

from std.testing import assert_equal, assert_true

from http_core.codec.types import HttpMethod
from js_state_testdb import TestServer

from js_server_wire.calls import gateway
from js_server_wire.hosts import known_host_in
from js_server_wire.pg import state_database
from js_server_wire.running import LINE_POLLS, Running, port_of, value_after
from js_server_wire.setup import CLOCKED, files, job_args, joined, scratch, staged, store_args
from js_server_wire_clock import CLOCK_FLAG, advance_file

comptime _HOUR_NS: UInt64 = 3_600 * 1_000_000_000

comptime _JOB = '{"spec":{"jobId":"tick-job","image":"team/app@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","command":"run","needs":{"cpuMillis":"1500","memoryBytes":"1073741824"},"wallLimitSeconds":"600"}}'


def test_a_due_tick_deletes_an_ended_job_past_its_retention() raises:
    """An ended job is read until the program's clock passes its tick; then
    the server's own tick deletes it, and a read is 404 `unknown-job`."""
    var server = TestServer.start()
    var url = state_database(server, "tick")
    known_host_in(url, String("farm-1"))
    var dir = scratch("tick")
    files(dir)
    var clock_file = dir + "clock"
    advance_file(clock_file, 0)
    var args = List[String]()
    args.append(String(CLOCK_FLAG) + "=" + clock_file)
    args = joined(args^, job_args(dir, "1h"))
    args = joined(args^, store_args(dir, url))
    args.append(String("--job-retention"))
    args.append(String("1m"))
    var running = Running.start(staged(String(CLOCKED)), args)
    var said = running.stderr_line("listening for the job service")
    var port = port_of(value_after(said, "addr="))
    var submitted = gateway(port, HttpMethod.post(), String("/v1/jobs"), String(_JOB))
    assert_true(submitted.status == 200 or submitted.status == 201, submitted.body)
    var cancelled = gateway(port, HttpMethod.post(), String("/v1/jobs/tick-job:cancel"), String())
    assert_equal(cancelled.status, 200, cancelled.body)
    var kept = gateway(port, HttpMethod.get(), String("/v1/jobs/tick-job"), String())
    assert_equal(kept.status, 200, kept.body)
    assert_true("JOB_STATE_CANCELLED" in kept.body, kept.body)
    advance_file(clock_file, 2 * _HOUR_NS)
    var status = kept.status
    var body = kept.body
    for _ in range(LINE_POLLS):
        var read = gateway(port, HttpMethod.get(), String("/v1/jobs/tick-job"), String())
        status = read.status
        body = read.body
        if status != 200:
            break
        running.poll()
    running.terminate()
    var exit = running.wait()
    assert_equal(status, 404, body + "\n--- stderr:\n" + running.stderr)
    assert_equal(body, '{"error":"unknown-job"}')
    assert_equal(Int(exit.exit_code), 0, running.stderr)
    server.stop()


def main() raises:
    test_a_due_tick_deletes_an_ended_job_past_its_retention()
    print("test_tick: PASS")
