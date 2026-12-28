# A job's result is sent again until the server acknowledges it, over a stand-in server on
# loopback; ported from crates/js-agent/tests/agent/results.rs. The stand-in reads the heartbeat
# that carries the result and closes the connection without an answer, as a server whose reply was
# lost; the next heartbeat carries the same result under a higher `seq`; the answer that
# acknowledges it takes it out of the heartbeats that follow.
#
# Catches: a result taken as delivered once it was sent (a lost answer would lose the job's exit),
# a resend under the same `seq` (the server would drop it as a replay), and a result still sent
# after its acknowledgement.

from std.pathlib import Path
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock

from js_agent_core.contact import Contact
from js_agent_core.fake import FakeChecks, FakeRuntime, FakeWorker, FixedJitter, boot, fresh_config, job_start, reply_of
from js_agent_core.session import Drain, Session
from js_agent_core.standin import CA_CERT, HOST_CERT, HOST_KEY, Canned, StandIn
from js_agent_core.transport import HttpTransport
from js_agent_core.worker import Handoff
from js_wire import Heartbeat, HeartbeatReply, HeldState, Hello

comptime _S = Session[HttpTransport, FixedJitter, ManualClock]


def _fixture(name: String) raises -> String:
    return String(Path("fixtures/wire/" + name).read_text().strip())


def test_a_result_whose_answer_was_lost_is_sent_again_until_acknowledged() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=UInt64(1) << 50)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    assert_true(worker.try_deliver(reply_of(job_start("job-1", "a1"))) == Handoff.Taken)
    assert_true(worker.settle())
    assert_true(fake.exit("job-1", 3))
    assert_true(worker.try_deliver(HeartbeatReply()) == Handoff.Taken)
    assert_true(worker.settle())
    var answers = List[Canned]()
    answers.append(Canned.json(200, _fixture("server/hello_reply_welcome.json")))
    answers.append(Canned.no_answer())
    answers.append(Canned.json(200, '{"job_acks":[{"job_id":"job-1","ack":"ACCEPTED"}]}'))
    answers.append(Canned.json(200, "{}"))
    var standin = StandIn.start(answers^)
    var transport = HttpTransport.connect(standin.url(), String(HOST_CERT), String(HOST_KEY), String(CA_CERT))
    var session = _S(Hello.decode(_fixture("agent/hello_minimal.json")), transport^, FixedJitter(0), clock)
    session.set_jobs(worker.handle(), Drain(10_000, 5_000), Contact())
    _ = session.tick()
    var lost = session.tick()
    assert_true(String(lost.note.value()).startswith("heartbeat failed: cannot talk to "))
    _ = session.tick()
    assert_true(worker.settle())
    _ = session.tick()
    var heard = standin.finish()
    assert_equal(len(heard), 4)
    var first = Heartbeat.decode(heard[1].body)
    var again = Heartbeat.decode(heard[2].body)
    assert_equal(first.seq.value(), 1)
    assert_equal(again.seq.value(), 2, "the resend has a higher seq")
    for beat in [first.copy(), again.copy()]:
        assert_equal(len(beat.jobs), 1)
        assert_equal(beat.jobs[0].job_id, "job-1")
        assert_true(beat.jobs[0].state == HeldState.ExitedUnacked)
        assert_equal(beat.jobs[0].result.value().exit_code.value(), Int32(3))
    assert_equal(
        first.jobs[0].result.value().encode(), again.jobs[0].result.value().encode(), "the same result is sent again"
    )
    assert_equal(len(Heartbeat.decode(heard[3].body).jobs), 0, "an acknowledged result is not sent again")
    worker.shutdown()


def main() raises:
    test_a_result_whose_answer_was_lost_is_sent_again_until_acknowledged()
    print("test_result_resent: PASS")
