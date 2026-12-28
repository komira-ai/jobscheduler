# The session against a stand-in server on loopback, over the real transport (TLS, the host's
# certificate, HTTP/1.1), ported from crates/js-agent/tests/agent/session.rs: the hello is the
# shared wire fixture byte for byte, the server's welcome (the shared fixture) registers, each
# heartbeat names the welcome's epoch and session, a held reply brings the next heartbeat at once,
# a lost session says hello again, and a `Retry-After` is the floor of the wait. The jitter draws
# nothing and nothing waits on a time: the test reads the wait each tick asks for.
#
# Catches: a hello that drifts from the Rust agent's bytes, a heartbeat sent to the wrong route or
# without the host certificate, a welcome over the wire that does not register, and a `Retry-After`
# header the session never sees.

from std.pathlib import Path
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock

from js_agent_core.backoff import BASE_MS
from js_agent_core.fake import FixedJitter
from js_agent_core.session import HEARTBEAT_PATH, HELLO_PATH, Session
from js_agent_core.standin import CA_CERT, HOST_CERT, HOST_KEY, Canned, StandIn
from js_agent_core.transport import HttpTransport
from js_agent_core.verdict import Note
from js_wire import Heartbeat, Hello

comptime _S = Session[HttpTransport, FixedJitter, ManualClock]
comptime WIRE: StaticString = "fixtures/wire/"


def _fixture(name: String) raises -> String:
    """A shared wire fixture, without its line end."""
    return String(Path(String(WIRE) + name).read_text().strip())


def _session(standin: StandIn, hello: String) raises -> _S:
    var transport = HttpTransport.connect(standin.url(), String(HOST_CERT), String(HOST_KEY), String(CA_CERT))
    return _S(Hello.decode(hello), transport^, FixedJitter(0), ManualClock(start_ns=UInt64(1) << 50))


def test_hello_heartbeat_and_a_held_reply_over_loopback() raises:
    var hello = _fixture("agent/hello_minimal.json")
    var answers = List[Canned]()
    answers.append(Canned.json(200, _fixture("server/hello_reply_welcome.json")))
    answers.append(Canned.json(200, '{"beat_now":true}'))
    answers.append(Canned.json(200, _fixture("server/heartbeat_reply_minimal.json")))
    var standin = StandIn.start(answers^)
    var session = _session(standin, hello)
    var welcomed = session.tick()
    assert_true(welcomed.note.value() == Note.registered(9, 5000))
    assert_equal(welcomed.after_ms, 5000)
    assert_equal(session.tick().after_ms, 0, "a held reply asks for the next heartbeat at once")
    assert_equal(session.tick().after_ms, 5000)
    var heard = standin.finish()
    assert_equal(len(heard), 3)
    assert_equal(heard[0].path, String(HELLO_PATH))
    assert_equal(heard[0].body, hello, "the hello is the shared fixture, byte for byte")
    for i in range(1, 3):
        assert_equal(heard[i].path, String(HEARTBEAT_PATH))
        var beat = Heartbeat.decode(heard[i].body)
        assert_equal(beat.host_id, "mac-01")
        assert_equal(beat.epoch, 9)
        assert_equal(beat.session, "session-0001")
        assert_equal(beat.seq.value(), UInt64(i))
    for i in range(3):
        assert_true(len(heard[i].client_leaf) > 0, "every request presents the host certificate")


def test_a_lost_session_and_retry_after_over_loopback() raises:
    var hello = _fixture("agent/hello_minimal.json")
    var welcome = _fixture("server/hello_reply_welcome.json")
    var answers = List[Canned]()
    answers.append(Canned.waiting(503, "30", '{"error":"overloaded"}'))
    answers.append(Canned.json(200, welcome))
    answers.append(Canned.json(200, "{}"))
    answers.append(Canned.json(409, '{"error":"stale-epoch"}'))
    answers.append(Canned.json(200, welcome))
    answers.append(Canned.waiting(429, "0", "{}"))
    answers.append(Canned.no_answer())
    var standin = StandIn.start(answers^)
    var session = _session(standin, hello)
    var shed = session.tick()
    assert_equal(shed.after_ms, 30_000, "Retry-After is the floor of the wait")
    assert_equal(String(shed.note.value()), "hello failed: status 503 (overloaded)")
    _ = session.tick()
    _ = session.tick()
    var lost = session.tick()
    assert_equal(lost.after_ms, 0)
    assert_true(lost.note.value() == Note.lost(String("stale-epoch")))
    assert_true(session.tick().note.value() == Note.registered(9, 5000))
    assert_equal(session.tick().after_ms, BASE_MS // 2, "a Retry-After of 0 leaves the backoff")
    var dropped = session.tick()
    assert_true(dropped.is_wait())
    assert_true(String(dropped.note.value()).startswith("heartbeat failed: cannot talk to "))
    var heard = standin.finish()
    assert_equal(len(heard), 7)
    assert_equal(heard[4].path, String(HELLO_PATH))
    assert_equal(heard[4].body, hello)
    assert_equal(Heartbeat.decode(heard[5].body).seq.value(), 1, "seq starts again after the new welcome")
    assert_equal(Heartbeat.decode(heard[6].body).seq.value(), 2)


def main() raises:
    test_hello_heartbeat_and_a_held_reply_over_loopback()
    test_a_lost_session_and_retry_after_over_loopback()
    print("test_session_loopback: PASS")
