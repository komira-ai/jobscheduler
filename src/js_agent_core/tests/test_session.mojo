# The session's exchanges over a scripted transport, ported from the session tests of
# crates/js-agent/src/session_tests.rs (hello, welcome, heartbeat, a lost session, refusals,
# retries): what each tick sends, how long it asks the loop to wait, and what it notes. No worker is
# given here (test_session_jobs.mojo gives one); the jitter draws nothing, so each wait is half its
# backoff's ceiling.
#
# Catches: a heartbeat that does not name the welcome's epoch and secret, a `seq` not raised for
# every beat or not started again after a welcome, a held reply not answered at once, a lost
# session not said hello again at once (or said hello again in a loop to a server that welcomes and
# refuses), a `Retry-After` the wait ignores or obeys past its bound, a refusal for good that is
# retried, an unusable welcome or reply that is trusted, a hello that breaks the wire sent anyway,
# and a drain that sends more than one heartbeat.

from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock

from js_agent_core.fake import FixedJitter, ScriptedTransport
from js_agent_core.session import HEARTBEAT_PATH, HELLO_PATH, Session
from js_agent_core.verdict import Fatal, Note
from js_wire import Heartbeat, Hello, Phase, ProtocolRange

comptime _S = Session[ScriptedTransport, FixedJitter, ManualClock]

# The shared fixture `agent/hello_minimal.json` of crates/js-agent-wire, without its line end.
comptime HELLO = (
    '{"protocol":{"min":1,"max":1},"host_id":"mac-01","pool":"builders","agent_version":"0.1.0",'
    '"shape":{"cpu_millis":8000,"memory_bytes":17179869184,"gpus":0},"capabilities":{},"gpu_devices":[],'
    '"labels":{},"phase":"serving","held":[]}'
)


def _welcome(epoch: Int) -> String:
    """A welcome as the server sends it: the shared fixture's, of epoch `epoch`."""
    return (
        '{"type":"welcome","protocol":1,"epoch":'
        + String(epoch)
        + ',"heartbeat_interval_ms":5000,"grace_ms":15000,"pool":"builders","session":"session-000'
        + String(epoch)
        + '"}'
    )


def _session(transport: ScriptedTransport) raises -> _S:
    return _S(Hello.decode(HELLO), transport.copy(), FixedJitter(0), ManualClock(start_ns=UInt64(1) << 50))


def _beat(transport: ScriptedTransport, index: Int) raises -> Heartbeat:
    var posted = transport.posted()
    assert_equal(posted[index].path, String(HEARTBEAT_PATH))
    return Heartbeat.decode(posted[index].body)


def test_a_welcome_registers_and_each_heartbeat_names_its_session() raises:
    var transport = ScriptedTransport()
    transport.answer(200, _welcome(9))
    transport.answer(200, "{}")
    transport.answer(200, "{}")
    var session = _session(transport)
    var welcomed = session.tick()
    assert_true(welcomed.is_wait())
    assert_equal(welcomed.after_ms, 5000)
    assert_true(welcomed.note.value() == Note.registered(9, 5000))
    var beat = session.tick()
    assert_equal(beat.after_ms, 5000)
    assert_false(Bool(beat.note))
    _ = session.tick()
    var posted = transport.posted()
    assert_equal(len(posted), 3)
    assert_equal(posted[0].path, String(HELLO_PATH))
    assert_equal(posted[0].body, String(HELLO), "the hello is the shared fixture, byte for byte")
    var first = _beat(transport, 1)
    assert_equal(first.host_id, "mac-01")
    assert_equal(first.epoch, 9)
    assert_equal(first.session, "session-0009")
    assert_true(first.phase == Phase.Serving)
    assert_equal(first.seq.value(), 1)
    assert_false(Bool(first.tainted), "a session with no worker says nothing of a taint")
    assert_equal(len(first.jobs), 0)
    assert_equal(_beat(transport, 2).seq.value(), 2)


def test_a_held_reply_asks_for_the_next_heartbeat_at_once() raises:
    var transport = ScriptedTransport()
    transport.answer(200, _welcome(9))
    transport.answer(200, '{"beat_now":true}')
    transport.answer(200, "{}")
    var session = _session(transport)
    _ = session.tick()
    assert_equal(session.tick().after_ms, 0)
    assert_equal(session.tick().after_ms, 5000)


def test_a_lost_session_says_hello_again_at_once_after_an_accepted_heartbeat() raises:
    var transport = ScriptedTransport()
    transport.answer(200, _welcome(9))
    transport.answer(200, "{}")
    transport.answer(409, '{"error":"stale-epoch"}')
    transport.answer(200, _welcome(7))
    transport.answer(200, "{}")
    transport.answer(403, '{"error":"session-mismatch"}')
    var session = _session(transport)
    _ = session.tick()
    _ = session.tick()
    var lost = session.tick()
    assert_equal(lost.after_ms, 0)
    assert_true(lost.note.value() == Note.lost(String("stale-epoch")))
    assert_true(session.tick().note.value() == Note.registered(7, 5000))
    _ = session.tick()
    var mismatch = session.tick()
    assert_equal(mismatch.after_ms, 0)
    assert_true(mismatch.note.value() == Note.lost(String("session-mismatch")))
    var posted = transport.posted()
    assert_equal(posted[3].path, String(HELLO_PATH))
    var again = _beat(transport, 4)
    assert_equal(again.epoch, 7)
    assert_equal(again.session, "session-0007")
    assert_equal(again.seq.value(), 1, "seq starts again at 1 after a welcome")


def test_a_session_lost_before_any_accepted_heartbeat_backs_off() raises:
    var transport = ScriptedTransport()
    transport.answer(200, _welcome(1))
    transport.answer(409, '{"error":"unknown-host"}')
    transport.answer(200, _welcome(2))
    transport.answer(409, '{"error":"unknown-host"}')
    transport.answer(200, _welcome(3))
    transport.answer(200, "{}")
    transport.answer(409, '{"error":"unknown-host"}')
    var session = _session(transport)
    _ = session.tick()
    assert_equal(session.tick().after_ms, 500, "a heartbeat refused straight after a hello backs off")
    _ = session.tick()
    assert_equal(session.tick().after_ms, 1000, "a welcome after a young session does not end the run")
    _ = session.tick()
    _ = session.tick()
    assert_equal(session.tick().after_ms, 0, "an accepted heartbeat ends the run")


def test_retry_after_is_the_floor_of_a_retried_wait() raises:
    var transport = ScriptedTransport()
    transport.answer(403, '{"error":"pool-full"}', UInt64(10_000))
    transport.answer(200, _welcome(9))
    transport.answer(503, '{"error":"overloaded"}', UInt64(30_000))
    transport.answer(429, "", UInt64(300_000))
    transport.answer(200, "{}")
    var session = _session(transport)
    var full = session.tick()
    assert_equal(full.after_ms, 10_000)
    assert_equal(String(full.note.value()), "hello failed: status 403 (pool-full)")
    _ = session.tick()
    var shed = session.tick()
    assert_equal(shed.after_ms, 30_000)
    assert_equal(String(shed.note.value()), "heartbeat failed: status 503 (overloaded)")
    assert_equal(session.tick().after_ms, 120_000, "a Retry-After past its bound waits the bound")
    _ = session.tick()
    assert_equal(_beat(transport, 4).epoch, 9, "a retried heartbeat keeps its session")
    assert_equal(_beat(transport, 4).seq.value(), 3, "a retry raises seq too")


def test_a_refusal_only_the_operator_resolves_ends_the_session() raises:
    var bare = ScriptedTransport()
    bare.answer(401, "")
    var bare_session = _session(bare)
    var refused = bare_session.tick()
    assert_true(refused.is_fatal())
    assert_true(refused.fatal.value() == Fatal(String("hello"), 401, String("unreadable"), None, None, None))
    var old = ScriptedTransport()
    old.answer(400, '{"error":"unsupported-protocol","supported":{"min":2,"max":3}}')
    var old_session = _session(old)
    var unsupported = old_session.tick()
    assert_true(unsupported.is_fatal())
    assert_true(unsupported.fatal.value().supported.value() == ProtocolRange(2, 3))
    var bound = ScriptedTransport()
    bound.answer(200, _welcome(9))
    bound.answer(403, '{"error":"host-bound"}')
    var session = _session(bound)
    _ = session.tick()
    var beat = session.tick()
    assert_true(beat.is_fatal())
    assert_equal(beat.fatal.value().what, "heartbeat")
    assert_equal(beat.fatal.value().code, "host-bound")


def test_an_unreachable_server_and_an_unusable_answer_are_retried() raises:
    var transport = ScriptedTransport()
    transport.lose("connection refused")
    transport.answer(200, "not json")
    transport.answer(200, '{"epoch":1,"heartbeat_interval_ms":5000,"grace_ms":15000,"pool":"builders"}')
    transport.answer(200, _welcome(9))
    transport.answer(200, "[]")
    transport.answer(200, "")
    transport.lose("connection reset")
    transport.answer(200, "{}")
    var session = _session(transport)
    assert_equal(String(session.tick().note.value()), "hello failed: connection refused")
    assert_equal(String(session.tick().note.value()), "hello failed: unusable message (invalid-welcome)")
    var no_secret = String(session.tick().note.value())
    assert_true(no_secret.startswith("hello failed: unusable message (invalid-"), no_secret)
    _ = session.tick()
    assert_equal(String(session.tick().note.value()), "heartbeat failed: unusable message (invalid-reply)")
    assert_equal(String(session.tick().note.value()), "heartbeat failed: unusable message (invalid-reply)")
    assert_equal(String(session.tick().note.value()), "heartbeat failed: connection reset")
    var kept = session.tick()
    assert_true(kept.is_wait())
    assert_equal(transport.posted()[7].path, String(HEARTBEAT_PATH), "the session is kept through each")


def test_a_hello_that_breaks_the_wire_is_never_sent() raises:
    var transport = ScriptedTransport()
    var hello = Hello.decode(HELLO)
    hello.host_id = String("not an id")
    var session = _S(hello^, transport.copy(), FixedJitter(0), ManualClock(start_ns=UInt64(1) << 50))
    var step = session.tick()
    assert_equal(String(step.note.value()), "hello failed: unusable message (invalid-hello)")
    assert_equal(len(transport.posted()), 0)


def test_without_a_worker_commands_are_counted_and_ignored() raises:
    var transport = ScriptedTransport()
    transport.answer(200, _welcome(9))
    transport.answer(200, '{"commands":[{"type":"job_stop","job_id":"a"},{"type":"job_stop","job_id":"b"}]}')
    var session = _session(transport)
    _ = session.tick()
    var step = session.tick()
    assert_true(step.note.value() == Note.ignored(2))
    assert_equal(len(session.job_lines()), 0)
    assert_false(session.drain_left())
    assert_false(Bool(session.drain_plan()))


def test_the_draining_heartbeat_is_sent_once_answered_or_not() raises:
    var transport = ScriptedTransport()
    transport.answer(200, _welcome(9))
    transport.answer(200, "{}")
    transport.answer(200, _welcome(9))
    transport.lose("connection reset")
    var session = _session(transport)
    assert_false(Bool(session.drain()), "no session: nothing is sent")
    assert_equal(len(transport.posted()), 0)
    _ = session.tick()
    assert_true(session.drain().value() == Note.draining(True))
    assert_true(_beat(transport, 1).phase == Phase.Draining)
    _ = session.tick()
    assert_equal(transport.posted()[2].path, String(HELLO_PATH), "the drained session is gone")
    assert_true(session.drain().value() == Note.draining(False))
    assert_equal(len(transport.posted()), 4)


def test_the_agent_process_rides_every_hello() raises:
    var transport = ScriptedTransport()
    transport.answer(200, _welcome(9))
    transport.answer(200, "{}")
    transport.answer(409, '{"error":"host-lost"}')
    transport.answer(200, _welcome(9))
    var session = _session(transport)
    session.set_agent_process(Optional[String]("proc-1"))
    for _ in range(4):
        _ = session.tick()
    var posted = transport.posted()
    assert_equal(Hello.decode(posted[0].body).agent_process.value(), "proc-1")
    assert_equal(Hello.decode(posted[3].body).agent_process.value(), "proc-1")


def main() raises:
    test_a_welcome_registers_and_each_heartbeat_names_its_session()
    test_a_held_reply_asks_for_the_next_heartbeat_at_once()
    test_a_lost_session_says_hello_again_at_once_after_an_accepted_heartbeat()
    test_a_session_lost_before_any_accepted_heartbeat_backs_off()
    test_retry_after_is_the_floor_of_a_retried_wait()
    test_a_refusal_only_the_operator_resolves_ends_the_session()
    test_an_unreachable_server_and_an_unusable_answer_are_retried()
    test_a_hello_that_breaks_the_wire_is_never_sent()
    test_without_a_worker_commands_are_counted_and_ignored()
    test_the_draining_heartbeat_is_sent_once_answered_or_not()
    test_the_agent_process_rides_every_hello()
    print("test_session: PASS")
