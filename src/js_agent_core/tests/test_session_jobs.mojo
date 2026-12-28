# The session with a worker over the fake runtime, ported from the job tests of
# crates/js-agent/src/session_tests.rs: what a heartbeat carries of the worker's snapshot, how a
# reply reaches the worker (without waiting, and noted when the worker has no room), the
# acknowledgement of a taint, the contact stamp for the silence bound, the end of the worker, and
# what a drain closes. Every wait is for the worker's settle answer, bounded by a hang guard, never
# a measured time.
#
# Catches: a heartbeat that leaves out the jobs or their results, a reply the session waits on the
# worker for, a full worker asked again at once (or for longer than the interval), a taint marked
# told that no heartbeat carried, contact stamped by an answer that is not the server's (a proxy's
# page) or missed for a refusal that is, a session that goes on beating for a worker that ended,
# and a drain that leaves the worker taking starts or the poller polling.

from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock

from js_agent_core.checks import CheckFinding
from js_agent_core.contact import Contact
from js_agent_core.dispatch import Cell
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
from js_agent_core.session import HEARTBEAT_PATH, HELLO_PATH, WORKER_ENDED, Drain, Session
from js_agent_core.verdict import Note
from js_agent_core.worker import QUEUE, Handoff
from js_wire import Heartbeat, HeartbeatReply, HeldState, Hello, Phase

comptime _S = Session[ScriptedTransport, FixedJitter, ManualClock]
comptime HELLO = (
    '{"protocol":{"min":1,"max":1},"host_id":"mac-01","pool":"builders","agent_version":"0.1.0",'
    '"shape":{"cpu_millis":8000,"memory_bytes":17179869184,"gpus":0},"capabilities":{},"gpu_devices":[],'
    '"labels":{},"phase":"serving","held":[]}'
)
comptime WELCOME = (
    '{"type":"welcome","protocol":1,"epoch":9,"heartbeat_interval_ms":5000,"grace_ms":15000,'
    '"pool":"builders","session":"session-0001","dispatch_poll":true}'
)
comptime START_NS: UInt64 = UInt64(1) << 50


def _session(transport: ScriptedTransport, clock: ManualClock) raises -> _S:
    return _S(Hello.decode(HELLO), transport.copy(), FixedJitter(0), clock)


def _beat(transport: ScriptedTransport, index: Int) raises -> Heartbeat:
    var posted = transport.posted()
    assert_equal(posted[index].path, String(HEARTBEAT_PATH))
    return Heartbeat.decode(posted[index].body)


def test_each_heartbeat_carries_what_the_worker_publishes_until_it_is_acknowledged() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=START_NS)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    assert_true(worker.try_deliver(reply_of(job_start("j1", "a1"))) == Handoff.Taken)
    assert_true(worker.settle())
    var transport = ScriptedTransport()
    transport.answer(200, WELCOME)
    transport.answer(200, '{"commands":[{"type":"job_stop","job_id":"j1"}]}')
    transport.answer(200, '{"job_acks":[{"job_id":"j1","ack":"ACCEPTED"}]}')
    transport.answer(200, "{}")
    var session = _session(transport, clock)
    session.set_jobs(worker.handle(), Drain(10_000, 5_000), Contact())
    _ = session.tick()
    _ = session.tick()
    assert_true(worker.settle())
    assert_false(fake.running("j1"), "the reply's stop reached the worker")
    _ = session.tick()
    assert_true(worker.settle())
    _ = session.tick()
    var running = _beat(transport, 1)
    assert_equal(len(running.jobs), 1)
    assert_equal(running.jobs[0].job_id, "j1")
    assert_true(running.jobs[0].state == HeldState.Running)
    assert_false(running.tainted.value(), "a session with a worker says whether the host is tainted")
    assert_equal(len(running.held), 0)
    assert_equal(len(running.results), 0)
    var ended = _beat(transport, 2)
    assert_true(ended.jobs[0].state == HeldState.ExitedUnacked)
    assert_true(Bool(ended.jobs[0].result))
    assert_equal(len(_beat(transport, 3).jobs), 0, "the acknowledged result is gone")
    worker.shutdown()


def test_a_reply_the_worker_has_no_room_for_waits_a_growing_backoff_within_the_interval() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=START_NS)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    fake.hold_creates()
    assert_true(worker.try_deliver(reply_of(job_start("r1", "a"))) == Handoff.Taken)
    assert_true(fake.wait_entered(1))
    for i in range(QUEUE):
        assert_true(worker.try_deliver(reply_of(job_start("q" + String(i), "a"))) == Handoff.Taken)
    var transport = ScriptedTransport()
    transport.answer(200, WELCOME)
    var stop = '{"commands":[{"type":"job_stop","job_id":"x"}]}'
    transport.answer(200, stop)
    transport.answer(200, stop)
    transport.answer(200, "{}")
    transport.answer(200, stop)
    var session = _session(transport, clock)
    session.set_jobs(worker.handle(), Drain(10_000, 5_000), Contact())
    _ = session.tick()
    var busy = session.tick()
    assert_true(busy.note.value() == Note.busy())
    assert_equal(busy.after_ms, 500)
    assert_equal(session.tick().after_ms, 1_000, "a worker still full waits longer")
    fake.release_creates()
    assert_true(worker.settle())
    var quiet = session.tick()
    assert_equal(quiet.after_ms, 5_000)
    assert_false(Bool(quiet.note))
    var room = session.tick()
    assert_equal(room.after_ms, 5_000, "a reply the worker took ends the busy run")
    assert_false(Bool(room.note))
    worker.shutdown()


def test_a_taint_ack_counts_only_for_a_heartbeat_that_carried_the_taint() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=START_NS)
    var clean = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    var plain = ScriptedTransport()
    plain.answer(200, WELCOME)
    plain.answer(200, '{"taint_ack":true}')
    var untainted = _session(plain, clock)
    untainted.set_jobs(clean.handle(), Drain(10_000, 5_000), Contact())
    _ = untainted.tick()
    assert_true(clean.settle())
    var handle = clean.handle()
    var before = handle.taken()
    _ = untainted.tick()
    assert_true(clean.settle())
    assert_equal(handle.taken(), before + 1, "a taint_ack for a beat with no taint is not handed over")
    clean.shutdown()

    var checks = FakeChecks()
    var tainted_fake = FakeRuntime()
    var worker = FakeWorker.start(boot(fresh_config(), tainted_fake, checks, clock), clock, UInt64.MAX)
    assert_true(worker.try_deliver(reply_of(job_start("r1", "a"))) == Handoff.Taken)
    assert_true(worker.settle())
    checks.find("r1", CheckFinding.found_residue(String("process-as-job-user"), "left a process"))
    assert_true(tainted_fake.exit("r1", 0))
    assert_true(worker.try_deliver(HeartbeatReply()) == Handoff.Taken)
    assert_true(worker.settle())
    assert_true(Bool(worker.snapshot().taint))
    var transport = ScriptedTransport()
    transport.answer(200, WELCOME)
    transport.answer(200, '{"taint_ack":true}')
    var session = _session(transport, clock)
    session.set_jobs(worker.handle(), Drain(10_000, 5_000), Contact())
    _ = session.tick()
    _ = session.tick()
    assert_true(worker.settle())
    var carried = _beat(transport, 1)
    assert_true(Bool(carried.taint))
    assert_true(carried.tainted.value())
    assert_false(Bool(worker.snapshot().taint), "the ack of a carried taint ends its report")
    assert_true(worker.snapshot().tainted, "the host stays tainted")
    worker.shutdown()


def test_contact_is_stamped_by_every_answer_whose_body_is_a_json_object() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=START_NS)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    var contact = Contact()
    var transport = ScriptedTransport()
    transport.answer(503, '{"error":"overloaded"}')
    transport.answer(502, "")
    transport.answer(502, "<html>bad gateway</html>")
    transport.lose("connection reset")
    transport.answer(200, WELCOME)
    var session = _session(transport, clock)
    session.set_jobs(worker.handle(), Drain(10_000, 5_000), contact.copy())
    assert_false(Bool(contact.last()))
    _ = session.tick()
    var refused_at = START_NS // 1_000_000
    assert_equal(contact.last().value(), refused_at, "a refusal with its code is the server's")
    for _ in range(3):
        clock.advance_ns(1_000_000_000)
        _ = session.tick()
        assert_equal(contact.last().value(), refused_at, "no body, a page or no answer is not contact")
    clock.advance_ns(1_000_000_000)
    _ = session.tick()
    assert_equal(contact.last().value(), refused_at + 4_000)
    worker.shutdown()


def test_a_worker_that_ended_ends_the_session() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=START_NS)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    var transport = ScriptedTransport()
    var session = _session(transport, clock)
    session.set_jobs(worker.handle(), Drain(10_000, 5_000), Contact())
    worker.shutdown()
    var step = session.tick()
    assert_true(step.is_failed())
    assert_equal(step.why, String(WORKER_ENDED))
    assert_equal(len(transport.posted()), 0)


def test_a_drain_closes_the_worker_and_the_dispatch_cell() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=START_NS)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    assert_true(worker.try_deliver(reply_of(job_start("j1", "a1"))) == Handoff.Taken)
    assert_true(worker.settle())
    var cell = Cell()
    var transport = ScriptedTransport()
    transport.answer(200, WELCOME)
    transport.answer(200, '{"commands":[{"type":"job_start","job_id":"j2","allocation_id":"a2","image":"busybox:1@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","booked":{"cpu_millis":1000,"memory_bytes":1073741824},"wall_ms":86400000}]}')
    transport.answer(409, '{"error":"host-lost"}')
    var session = _session(transport, clock)
    session.set_jobs(worker.handle(), Drain(10_000, 5_000), Contact())
    session.set_dispatch(cell.copy())
    assert_true(session.drain_plan().value().wait_ms == 10_000)
    _ = session.tick()
    assert_true(Bool(cell.try_route()), "a welcome that says dispatch_poll gives the poller a route")
    assert_true(session.drain_left(), "a running job holds a drain")
    session.begin_drain()
    assert_false(Bool(cell.try_route()), "a drain closes the cell")
    _ = session.tick()
    assert_true(worker.settle())
    assert_equal(fake.launches("j2"), 0, "a closed worker takes no start")
    var lines = session.job_lines()
    var said = False
    for line in lines:
        if line == "draining: the start of job j2 is not taken":
            said = True
    assert_true(said)
    assert_true(_beat(transport, 1).phase == Phase.Draining)
    _ = session.tick()
    _ = session.tick()
    assert_true(Hello.decode(transport.posted()[3].body).phase == Phase.Draining, "a hello after it says draining")
    session.stop_jobs()
    assert_true(worker.settle())
    assert_false(fake.running("j1"))
    assert_true(session.drain_left(), "a result not yet acknowledged still holds a drain")
    worker.shutdown()


def main() raises:
    test_each_heartbeat_carries_what_the_worker_publishes_until_it_is_acknowledged()
    test_a_reply_the_worker_has_no_room_for_waits_a_growing_backoff_within_the_interval()
    test_a_taint_ack_counts_only_for_a_heartbeat_that_carried_the_taint()
    test_contact_is_stamped_by_every_answer_whose_body_is_a_json_object()
    test_a_worker_that_ended_ends_the_session()
    test_a_drain_closes_the_worker_and_the_dispatch_cell()
    print("test_session_jobs: PASS")
