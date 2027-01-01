# The loop around the session and the drain at a stop request, ported from the tests of the drive
# loop in crates/js-agent/src/run.rs: each tick's note is logged with the wait it asks for and the
# loop waits that long; a stop request ends a session with no worker after one draining heartbeat;
# a session with a worker drains: the worker takes no new job, the heartbeats go on while a run or
# an unacknowledged result is left, the runs are stopped once the drain's wait has passed and the
# loop ends after its settle time or once a heartbeat listed nothing; a refusal for good stops every
# run; a worker that ended ends the loop; runs a check blocked hold no drain and are named when
# they are all that is left. Time passes only in a scripted sleeper, which counts the
# waits asked for; the worker's state is settled before each check.
#
# Catches: a stop that ends without telling the server (it would lease the host until the grace
# ran out), a drain that ends while a result is unacknowledged without saying so, a drain that never
# stops its runs or never ends, a drain that waits out its whole time on runs only the taint's end
# frees, a refusal for good that leaves runs going, and a log line that
# differs from the Rust agent's.

from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock

from js_agent_core.checks import CheckFinding
from js_agent_core.contact import Contact
from js_agent_core.drive import Exit, Sleeper, Wake, drive
from js_agent_core.fake import (
    FakeChecks,
    FakeRuntime,
    FakeWorker,
    FixedJitter,
    ScriptedTransport,
    boot,
    fresh_config,
    job_start,
    reply_of,
)
from js_agent_core.session import WORKER_ENDED, Drain, Session
from js_agent_core.verdict import Fatal
from js_agent_core.worker import Handoff
from js_wire import Ack, Heartbeat, HeartbeatReply, Hello, JobResultAck, Phase

comptime _S = Session[ScriptedTransport, FixedJitter, ManualClock]
comptime HELLO = (
    '{"protocol":{"min":1,"max":1},"host_id":"mac-01","pool":"builders","agent_version":"0.1.0",'
    '"shape":{"cpu_millis":8000,"memory_bytes":17179869184,"gpus":0},"capabilities":{},"gpu_devices":[],'
    '"labels":{},"phase":"serving","held":[]}'
)
comptime WELCOME = (
    '{"type":"welcome","protocol":1,"epoch":9,"heartbeat_interval_ms":5000,"grace_ms":15000,'
    '"pool":"builders","session":"session-0001"}'
)
comptime START_NS: UInt64 = UInt64(1) << 50


struct ScriptedSleeper(Sleeper):
    """Wakes as its script says, then with a stop request; records each wait
    asked for."""

    var wakes: List[Wake]
    var asked: List[UInt64]

    def __init__(out self, var wakes: List[Wake]):
        self.wakes = wakes^
        self.asked = List[UInt64]()

    def sleep(mut self, ms: UInt64) -> Wake:
        var at = len(self.asked)
        self.asked.append(ms)
        if at < len(self.wakes):
            return self.wakes[at]
        return Wake.Stop


def _session(transport: ScriptedTransport) raises -> _S:
    return _S(Hello.decode(HELLO), transport.copy(), FixedJitter(0), ManualClock(start_ns=START_NS))


def test_a_stop_ends_a_session_without_jobs_after_one_draining_heartbeat() raises:
    var transport = ScriptedTransport()
    transport.answer(200, WELCOME)
    transport.answer(503, '{"error":"overloaded"}', UInt64(30_000))
    transport.answer(200, "{}")
    var session = _session(transport)
    var sleeper = ScriptedSleeper([Wake.Elapsed])
    var log = String()
    var exit = drive(session, sleeper, log)
    assert_true(exit == Exit.stopped())
    assert_equal(String(exit), "stopped")
    assert_equal(len(sleeper.asked), 2)
    assert_equal(sleeper.asked[0], 5000)
    assert_equal(sleeper.asked[1], 30_000)
    assert_equal(
        log,
        "js-agent: registered, epoch 9, heartbeat every 5000ms; next in 5000ms\n"
        "js-agent: heartbeat failed: status 503 (overloaded); next in 30000ms\n"
        "js-agent: draining: the server was told\n",
    )
    var posted = transport.posted()
    assert_equal(len(posted), 3)
    assert_true(Heartbeat.decode(posted[2].body).phase == Phase.Draining)


def test_a_stop_before_any_welcome_sends_nothing_more() raises:
    var transport = ScriptedTransport()
    transport.lose("connection refused")
    var session = _session(transport)
    var sleeper = ScriptedSleeper(List[Wake]())
    var log = String()
    assert_true(drive(session, sleeper, log).is_stopped())
    assert_equal(log, "js-agent: hello failed: connection refused; next in 500ms\n")
    assert_equal(len(transport.posted()), 1)


def test_a_refusal_for_good_stops_every_run() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=START_NS)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    assert_true(worker.try_deliver(reply_of(job_start("j1", "a1"))) == Handoff.Taken)
    assert_true(worker.settle())
    var transport = ScriptedTransport()
    transport.answer(403, '{"error":"unknown-pool"}')
    var session = _session(transport)
    session.set_jobs(worker.handle(), Drain(10_000, 5_000), Contact())
    var sleeper = ScriptedSleeper(List[Wake]())
    var log = String()
    var exit = drive(session, sleeper, log)
    assert_true(exit.is_fatal())
    assert_true(exit == Exit.refused(Fatal(String("hello"), 403, String("unknown-pool"), None, None, None)))
    assert_equal(String(exit), "the server refused the hello with status 403 (unknown-pool); not retrying")
    assert_equal(len(sleeper.asked), 0)
    assert_true(worker.settle())
    assert_false(fake.running("j1"), "every run was asked to stop")
    assert_true(worker.try_deliver(reply_of(job_start("j2", "a2"))) == Handoff.Taken)
    assert_true(worker.settle())
    assert_equal(fake.launches("j2"), 0, "the worker takes no new job")
    worker.shutdown()


def test_a_worker_that_ended_ends_the_loop() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=START_NS)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    var transport = ScriptedTransport()
    var session = _session(transport)
    session.set_jobs(worker.handle(), Drain(10_000, 5_000), Contact())
    worker.shutdown()
    var sleeper = ScriptedSleeper(List[Wake]())
    var log = String()
    var exit = drive(session, sleeper, log)
    assert_true(exit == Exit.failed(String(WORKER_ENDED)))
    assert_true(exit.is_failed())
    assert_equal(String(exit), String(WORKER_ENDED))


def test_a_drain_stops_the_runs_after_its_wait_and_ends_after_its_settle_time() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=START_NS)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    assert_true(worker.try_deliver(reply_of(job_start("j1", "a1"))) == Handoff.Taken)
    assert_true(worker.settle())
    var transport = ScriptedTransport()
    transport.answer(200, WELCOME)
    for _ in range(3):
        transport.answer(200, "{}")
    var session = _session(transport)
    session.set_jobs(worker.handle(), Drain(10_000, 5_000), Contact())
    var sleeper = ScriptedSleeper([Wake.Stop, Wake.Elapsed, Wake.Elapsed])
    var log = String()
    assert_true(drive(session, sleeper, log).is_stopped())
    assert_equal(len(transport.posted()), 4, "the drain heartbeats until its wait and settle time passed")
    for i in range(1, 4):
        assert_true(Heartbeat.decode(transport.posted()[i].body).phase == Phase.Draining)
    assert_true(worker.settle())
    assert_false(fake.running("j1"), "the runs were stopped once the wait passed")
    assert_true(
        log.endswith("js-agent: draining: a run or a result is left; the next start adopts what still exists\n"),
        log,
    )
    worker.shutdown()


def test_a_drain_with_nothing_held_ends_after_one_heartbeat() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=START_NS)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    var transport = ScriptedTransport()
    transport.answer(200, WELCOME)
    transport.answer(200, "{}")
    var session = _session(transport)
    session.set_jobs(worker.handle(), Drain(10_000, 5_000), Contact())
    var sleeper = ScriptedSleeper([Wake.Stop])
    var log = String()
    assert_true(drive(session, sleeper, log).is_stopped())
    assert_equal(len(transport.posted()), 2)
    assert_equal(log, "js-agent: registered, epoch 9, heartbeat every 5000ms; next in 5000ms\n")
    worker.shutdown()


def test_a_second_stop_ends_a_drain() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=START_NS)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    assert_true(worker.try_deliver(reply_of(job_start("j1", "a1"))) == Handoff.Taken)
    assert_true(worker.settle())
    var transport = ScriptedTransport()
    transport.answer(200, WELCOME)
    transport.answer(503, '{"error":"overloaded"}')
    var session = _session(transport)
    session.set_jobs(worker.handle(), Drain(10_000, 5_000), Contact())
    var twice = ScriptedSleeper([Wake.Stop, Wake.Stop])
    var log = String()
    assert_true(drive(session, twice, log).is_stopped())
    assert_true(log.find("js-agent: heartbeat failed: status 503 (overloaded)\n").or_else(-1) >= 0, log)
    assert_true(log.endswith("the next start adopts what still exists\n"))
    assert_true(fake.running("j1"), "a second stop leaves the runs to the next start")

    worker.shutdown()


def test_a_refusal_for_good_during_a_drain_stops_every_run() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=START_NS)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    assert_true(worker.try_deliver(reply_of(job_start("j1", "a1"))) == Handoff.Taken)
    assert_true(worker.settle())
    var transport = ScriptedTransport()
    transport.answer(200, WELCOME)
    transport.answer(403, '{"error":"host-bound"}')
    var session = _session(transport)
    session.set_jobs(worker.handle(), Drain(10_000, 5_000), Contact())
    var sleeper = ScriptedSleeper([Wake.Stop])
    var log = String()
    var exit = drive(session, sleeper, log)
    assert_true(exit.is_fatal())
    assert_equal(exit.fatal.value().code, "host-bound")
    assert_equal(len(sleeper.asked), 1)
    assert_true(worker.settle())
    assert_false(fake.running("j1"), "a refusal for good stops every run")
    worker.shutdown()


def test_a_drain_with_only_blocked_runs_left_ends_at_once_and_says_so() raises:
    var fake = FakeRuntime()
    var checks = FakeChecks()
    var clock = ManualClock(start_ns=START_NS)
    var worker = FakeWorker.start(boot(fresh_config(), fake, checks, clock), clock, UInt64.MAX)
    assert_true(worker.try_deliver(reply_of(job_start("r1", "a1"))) == Handoff.Taken)
    assert_true(worker.settle())
    checks.find("r1", CheckFinding.found_unchecked("processes-unreadable", "no proc"))
    assert_true(fake.exit("r1", 0))
    assert_true(worker.try_deliver(HeartbeatReply()) == Handoff.Taken)
    assert_true(worker.settle())
    var acks = List[JobResultAck]()
    acks.append(JobResultAck("r1", Ack.Accepted))
    assert_true(worker.try_deliver(HeartbeatReply(job_acks=acks^)) == Handoff.Taken)
    assert_true(worker.settle())
    var held = worker.snapshot()
    assert_equal(len(held.blocked), 1, "the check finding blocked the run")
    assert_false(held.is_empty(), "the blocked run is still held")
    var transport = ScriptedTransport()
    transport.answer(200, WELCOME)
    transport.answer(200, "{}")
    var session = _session(transport)
    session.set_jobs(worker.handle(), Drain(10_000, 5_000), Contact())
    assert_false(session.drain_left(), "a blocked run with no result holds no drain")
    assert_true(session.jobs_left())
    var sleeper = ScriptedSleeper([Wake.Stop])
    var log = String()
    assert_true(drive(session, sleeper, log).is_stopped())
    assert_equal(len(transport.posted()), 2, "one draining heartbeat, then the drain ends")
    assert_true(
        log.endswith(
            "js-agent: draining: only the runs whose checks found the taint are left; they leave with the taint,"
            " which the next start reads from the marker again\n"
        ),
        log,
    )
    worker.shutdown()


def main() raises:
    test_a_stop_ends_a_session_without_jobs_after_one_draining_heartbeat()
    test_a_stop_before_any_welcome_sends_nothing_more()
    test_a_refusal_for_good_stops_every_run()
    test_a_worker_that_ended_ends_the_loop()
    test_a_drain_stops_the_runs_after_its_wait_and_ends_after_its_settle_time()
    test_a_drain_with_nothing_held_ends_after_one_heartbeat()
    test_a_second_stop_ends_a_drain()
    test_a_refusal_for_good_during_a_drain_stops_every_run()
    test_a_drain_with_only_blocked_runs_left_ends_at_once_and_says_so()
    print("test_drive: PASS")
