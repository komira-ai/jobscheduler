# =============================================================================
# test_store_sessions.mojo: a store call of the built program that finds every
# session taken waits for one, and the store lane does not grow
# (docs/design/mojo-jobscheduler.md, step J26: the store lane has the store's
# sessions, 8, `js_store.lane.DEFAULT_SESSIONS`).
#
# The test locks the store's table (`pg.HeldLock`), so every store call of
# the program waits on the lock holding the session it took, and sends more
# heartbeats at once than there are sessions, each on a connection of its own
# to the agent listener (whose connections each have a thread). It reads
# `pg_stat_activity` until 8 sessions of the program wait on the lock, and at
# every read the program has no more than 8 sessions open: the calls past the
# eighth wait for a session rather than open one. Once the lock goes, every
# heartbeat is answered. Nothing is timed: each read of the database is one
# step of a bounded count.
# =============================================================================

from std.testing import assert_equal, assert_true

from async_rt.runtime.named_thread import NamedThread, ThreadBody
from js_state_testdb import TestServer
from js_store.lane import DEFAULT_SESSIONS

from js_server_wire.agent import Certs, HostSession, hello_json
from js_server_wire.calls import AgentCaller, Answer
from js_server_wire.pg import HeldLock, sessions, waiting
from js_server_wire.running import LINE_POLLS, Running
from js_server_wire.setup import PROGRAM, files, job_args, joined, scratch, staged, store_args, tls_args

comptime _CALLS = 2 * DEFAULT_SESSIONS
"""How many heartbeats are sent at once: twice the sessions."""


struct _Beat(ThreadBody):
    """One heartbeat of `farm-1` on a connection of its own."""

    var port: UInt16
    var cert: Optional[Tuple[String, String]]
    var body: String
    var answer: Optional[Answer]
    var failure: String

    def __init__(out self, port: UInt16, cert: Optional[Tuple[String, String]], body: String):
        self.port = port
        self.cert = cert.copy()
        self.body = body.copy()
        self.answer = None
        self.failure = String()

    def run(mut self) raises:
        try:
            var host = AgentCaller(self.port, self.cert)
            self.answer = host.post("/v1/agent/heartbeat", self.body)
        except e:
            self.failure = String(e)


def test_calls_past_the_sessions_wait_for_one_and_the_lane_does_not_grow() raises:
    """With the store's table locked and twice as many heartbeats in flight
    as the store has sessions: 8 sessions of the program come to wait on the
    lock, the program never has more than 8 open, and every heartbeat is
    answered 200 once the lock goes."""
    var server = TestServer.start()
    server.create_database("sessions")
    var dir = scratch("sessions")
    files(dir)
    var certs = Certs(dir)
    var args = joined(job_args(dir, "1h"), store_args(dir, server.config_url("sessions")))
    args = joined(args^, tls_args(dir, certs.ca()))
    var running = Running.start(staged(String(PROGRAM)), args)
    var listening = running.stdout_line("listening on ")
    var port = UInt16(atol(String(listening.split(":")[len(listening.split(":")) - 1])))
    var host = AgentCaller(port, certs.of("farm_1"))
    var welcomed = host.post("/v1/agent/hello", hello_json("farm-1"))
    assert_equal(welcomed.status, 200, welcomed.body)
    var beat = HostSession.of("farm-1", welcomed.body).beat()

    var lock = HeldLock(server, "sessions")
    var beats = List[NamedThread[_Beat]]()
    for i in range(_CALLS):
        beats.append(NamedThread[_Beat](String("beat-") + String(i), _Beat(port, certs.of("farm_1"), beat)))
    var most = 0
    var reached = False
    for _ in range(LINE_POLLS):
        var open = sessions(server, "sessions")
        if open > most:
            most = open
        if waiting(server, "sessions") == DEFAULT_SESSIONS:
            reached = True
            break
        running.poll()
    assert_true(reached, "8 sessions of the program wait on the lock")
    assert_true(most <= DEFAULT_SESSIONS, "the program opened " + String(most) + " sessions")
    assert_equal(sessions(server, "sessions"), DEFAULT_SESSIONS)
    lock.release()
    for i in range(len(beats)):
        var done = beats[i].join()
        assert_equal(done.failure, "", "heartbeat " + String(i))
        assert_equal(done.answer.value().status, 200, done.answer.value().body)
    running.terminate()
    var exit = running.wait()
    assert_equal(Int(exit.exit_code), 0, running.stderr)
    server.stop()


def main() raises:
    test_calls_past_the_sessions_wait_for_one_and_the_lane_does_not_grow()
    print("test_store_sessions: PASS")
