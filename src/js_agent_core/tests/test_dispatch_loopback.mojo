# The dispatch long poll against a stand-in server on loopback, over the real transport, ported
# from crates/js-agent/src/dispatch/poll.rs and serve.rs and their tests: a poll names the welcome's
# session, the messages of the answer (the shared fixture) reach the worker, their acknowledgements
# ride the next poll (sorted, as the Rust agent's set orders them) and stay in every poll until one
# is answered, a `Retry-After` is the floor of the wait, and `serve` polls for the route the
# session's welcome published until the cell is closed, waiting for room in a full worker before it
# polls again. The jitter draws nothing and the clock is
# manual: `serve`'s wait after a failure ends only when the test closes the cell.
#
# Catches: messages acknowledged before the worker took them (a full worker would lose a start),
# acknowledgements dropped with a lost answer (the server would send the messages again for ever,
# or a start it thinks unacknowledged would be dispatched twice), a poll that ignores
# `Retry-After`, a poller that polls a session it was never given, and one that never ends.

from std.pathlib import Path
from std.testing import assert_equal, assert_false, assert_true

from async_rt.runtime.named_thread import NamedThread, ThreadBody
from clock import ManualClock

from js_agent_core.dispatch import Cell, Route
from js_agent_core.fake import FakeChecks, FakeRuntime, FakeWorker, FixedJitter, IMAGE, boot, fresh_config, job_start, reply_of
from js_agent_core.poller import Dial, Poller, serve
from js_agent_core.standin import CA_CERT, HOST_CERT, HOST_KEY, Canned, StandIn
from js_agent_core.transport import HttpTransport
from js_agent_core.worker import QUEUE, Handoff, WorkerHandle
from js_wire import DispatchKind, DispatchPoll, Welcome
from js_wire.dispatch import DISPATCH_PATH

comptime _P = Poller[FixedJitter, ManualClock]
comptime START_NS: UInt64 = UInt64(1) << 50


def _fixture(name: String) raises -> String:
    return String(Path("fixtures/wire/" + name).read_text().strip())


def _start_reply(job_id: String, allocation_id: String) -> String:
    return (
        '{"messages":[{"kind":"start","job_id":"'
        + job_id
        + '","allocation_id":"'
        + allocation_id
        + '","start":{"job_id":"'
        + job_id
        + '","allocation_id":"'
        + allocation_id
        + '","image":"'
        + String(IMAGE)
        + '","booked":{"cpu_millis":1000,"memory_bytes":1073741824},"wall_ms":86400000}}]}'
    )


def test_acks_ride_every_poll_until_one_is_answered() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=START_NS)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    var answers = List[Canned]()
    answers.append(Canned.json(200, _fixture("server/dispatch_reply.json")))
    answers.append(Canned.no_answer())
    answers.append(Canned.json(200, _fixture("server/dispatch_reply_minimal.json")))
    answers.append(Canned.waiting(503, "7", '{"error":"overloaded"}'))
    var standin = StandIn.start(answers^)
    var transport = HttpTransport.connect(standin.url(), String(HOST_CERT), String(HOST_KEY), String(CA_CERT))
    var poller = _P(worker.handle(), FixedJitter(0), clock)
    var route = Route(String("mac-01"), 9, String("session-0001"))
    var handle = worker.handle()
    var before = handle.taken()
    assert_true(poller.poll(transport, route).is_again())
    assert_true(worker.settle())
    assert_equal(handle.taken(), before + 2, "the answer's messages reached the worker in one order, then the settle")
    var lost = poller.poll(transport, route)
    assert_true(lost.is_after())
    assert_equal(lost.wait_ms, 500)
    assert_true(poller.poll(transport, route).is_again())
    var shed = poller.poll(transport, route)
    assert_equal(shed.wait_ms, 7_000, "Retry-After is the floor of the wait")
    var heard = standin.finish()
    assert_equal(len(heard), 4)
    var first = DispatchPoll.decode(heard[0].body)
    assert_equal(heard[0].path, String(DISPATCH_PATH))
    assert_equal(first.host_id, "mac-01")
    assert_equal(first.epoch, 9)
    assert_equal(first.session, "session-0001")
    assert_equal(len(first.acks), 0)
    for i in range(1, 3):
        var poll = DispatchPoll.decode(heard[i].body)
        assert_equal(len(poll.acks), 2, "the acks stay until a poll is answered")
        assert_true(poll.acks[0].kind == DispatchKind.Start)
        assert_equal(poll.acks[0].allocation_id, "00112233445566778899aabbccddeeff")
        assert_true(poll.acks[1].kind == DispatchKind.Stop)
        assert_equal(poll.acks[1].allocation_id, "0123456789abcdef0123456789abcdef")
    assert_equal(len(DispatchPoll.decode(heard[3].body).acks), 0, "an answered poll took the acks")
    assert_equal(poller.counts().failed, 2)
    assert_equal(poller.counts().undelivered, 0)
    var lines = poller.take_lines()
    assert_equal(len(lines), 2)
    assert_equal(lines[0], "dispatch: a poll failed (it got no answer); the next in 500 ms (failed polls: 1)")
    assert_equal(lines[1], "dispatch: a poll failed (it was answered 503); the next in 7000 ms (failed polls: 2)")
    assert_equal(len(poller.take_lines()), 0)
    worker.shutdown()


struct _Serving(ThreadBody):
    var cell: Cell
    var dial: Dial
    var worker: Optional[WorkerHandle]
    var clock: ManualClock

    def __init__(out self, cell: Cell, var dial: Dial, var worker: WorkerHandle, clock: ManualClock):
        self.cell = cell.copy()
        self.dial = dial^
        self.worker = worker^
        self.clock = clock.copy()

    def run(mut self) raises:
        serve(self.cell, self.dial, self.worker.take(), FixedJitter(0), self.clock)


def test_serve_polls_the_published_session_until_the_cell_closes() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=START_NS)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    var answers = List[Canned]()
    answers.append(Canned.json(200, _start_reply("job-7", "77777777777777777777777777777777")))
    answers.append(Canned.waiting(503, "7", '{"error":"overloaded"}'))
    var standin = StandIn.start(answers^)
    var cell = Cell()
    var welcome = Welcome.decode(_fixture("server/hello_reply_welcome.json"))
    cell.publish(String("mac-01"), welcome)
    var dial = Dial(standin.url(), String(HOST_CERT), String(HOST_KEY), Optional[String](String(CA_CERT)))
    var thread = NamedThread[_Serving](String("dispatch"), _Serving(cell, dial^, worker.handle(), clock))
    var heard = standin.finish()
    cell.close()
    _ = thread.join()
    assert_true(worker.settle())
    assert_equal(fake.launches("job-7"), 1, "the dispatched start was launched")
    assert_equal(len(heard), 2)
    var acked = DispatchPoll.decode(heard[1].body)
    assert_equal(acked.session, "session-0001")
    assert_equal(len(acked.acks), 1)
    assert_equal(acked.acks[0].allocation_id, "77777777777777777777777777777777")
    var lines = cell.take_lines()
    assert_equal(len(lines), 1)
    assert_equal(lines[0], "dispatch: a poll failed (it was answered 503); the next in 7000 ms (failed polls: 1)")
    worker.shutdown()


def test_serve_without_a_transport_backs_off_and_ends_with_the_cell() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=START_NS)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    var cell = Cell()
    cell.publish(String("mac-01"), Welcome.decode(_fixture("server/hello_reply_welcome.json")))
    var dial = Dial(String("https://localhost:1"), String("missing-cert.pem"), String(HOST_KEY), None)
    var thread = NamedThread[_Serving](String("dispatch"), _Serving(cell, dial^, worker.handle(), clock))
    var lines = List[String]()
    var `guard` = 0
    # A hang guard on tries, never a time: the line comes after one failed dial.
    while len(lines) == 0 and `guard` < 1 << 30:
        lines = cell.take_lines()
        `guard` += 1
    cell.close()
    _ = thread.join()
    assert_equal(len(lines), 1)
    assert_equal(lines[0], "dispatch: a poll failed (no transport could be made); the next in 500 ms (failed polls: 1)")
    worker.shutdown()


def _count(lines: List[String], line: String) -> Int:
    var n = 0
    for each in lines:
        if each == line:
            n += 1
    return n


def test_serve_waits_for_room_in_a_full_worker_and_polls_only_after_the_handover() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=START_NS)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    fake.hold_creates()
    assert_true(worker.try_deliver(reply_of(job_start("r1", "a"))) == Handoff.Taken)
    assert_true(fake.wait_entered(1), "the worker is inside the first create")
    for i in range(QUEUE):
        assert_true(worker.try_deliver(reply_of(job_start("q" + String(i), "a"))) == Handoff.Taken)
    var answers = List[Canned]()
    answers.append(
        Canned.json(200, '{"messages":[{"kind":"stop","job_id":"j9","allocation_id":"99999999999999999999999999999999"}]}')
    )
    answers.append(Canned.json(200, _fixture("server/dispatch_reply_minimal.json")))
    var standin = StandIn.start(answers^)
    var cell = Cell()
    cell.publish(String("mac-01"), Welcome.decode(_fixture("server/hello_reply_welcome.json")))
    var dial = Dial(standin.url(), String(HOST_CERT), String(HOST_KEY), Optional[String](String(CA_CERT)))
    var thread = NamedThread[_Serving](String("dispatch"), _Serving(cell, dial^, worker.handle(), clock))
    var full = String("dispatch: the job worker has no room for 1 message(s) (undelivered answers: 1)")
    var lines = List[String]()
    var tries = 0
    # A hang guard on tries, never a time: the line comes once the first answer met the full queue.
    while _count(lines, full) == 0 and tries < 1 << 30:
        lines.extend(cell.take_lines())
        tries += 1
    assert_equal(_count(lines, full), 1, "the first answer met the full queue")
    fake.release_creates()
    var heard = standin.finish()
    cell.close()
    _ = thread.join()
    lines.extend(cell.take_lines())
    assert_equal(len(heard), 2, "no poll was posted while the worker had no room")
    assert_equal(len(DispatchPoll.decode(heard[0].body).acks), 0)
    var second = DispatchPoll.decode(heard[1].body)
    assert_equal(len(second.acks), 1, "the next poll came after the held message was handed over")
    assert_equal(second.acks[0].allocation_id, "99999999999999999999999999999999")
    assert_equal(_count(lines, full), 1, "the held message was not counted undelivered again")
    assert_equal(
        _count(lines, String("dispatch: the job worker took 1 held message(s) 0 ms after they arrived")),
        1,
        "the held message was handed over once",
    )
    worker.shutdown()


def main() raises:
    test_acks_ride_every_poll_until_one_is_answered()
    test_serve_polls_the_published_session_until_the_cell_closes()
    test_serve_without_a_transport_backs_off_and_ends_with_the_cell()
    test_serve_waits_for_room_in_a_full_worker_and_polls_only_after_the_handover()
    print("test_dispatch_loopback: PASS")
