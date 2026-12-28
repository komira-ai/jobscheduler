# The cell between the session and the dispatch poller, and the poller's reading of an answer,
# over a scripted transport; ported from crates/js-agent/src/dispatch/cell.rs and poll.rs and
# their tests: a welcome that says `dispatch_poll` gives a route and one that does not takes it
# away, the close ends every wait, a new welcome or the close given from another thread while a
# pause sleeps ends it, the poller's lines are capped and the drop said; an answer that is not a
# reply is a failure, a message that breaks the wire is neither delivered nor acknowledged,
# messages the worker has no room for are held and handed over before the next poll, and messages
# for a worker that ended are dropped. Every wait is on a manual clock and ends on the cell's signal
# or a deadline already passed. A pause reads its clock once for its deadline and again just before
# it sleeps; a `SeamClock` marks that second reading, and the thread that ends the pause acts only
# once it was taken.
#
# Catches: a poller still polling the session of an old welcome, a close that leaves the poller
# waiting, a pause that sleeps through a new welcome or the close, lines that pile up without a
# bound, an invalid answer taken for "no messages" (its acknowledgements would be dropped), an
# invalid message acknowledged (the server would think a start delivered that never ran), a held
# answer polled past (its messages would be lost), and a route whose text prints the session
# secret.

from std.testing import assert_equal, assert_false, assert_true

from async_rt.runtime.named_thread import NamedThread, ThreadBody
from clock import ManualClock

from js_agent_core.dispatch import LINES_CAP, Cell, Route
from js_agent_core.fake import (
    FakeChecks,
    FakeRuntime,
    FakeWorker,
    FixedJitter,
    IMAGE,
    ScriptedTransport,
    SeamClock,
    boot,
    fresh_config,
    job_start,
    reply_of,
)
from js_agent_core.poller import Next, Poller
from js_agent_core.worker import QUEUE, Handoff
from js_wire import DispatchPoll, Welcome

comptime _P = Poller[FixedJitter, ManualClock]
comptime START_NS: UInt64 = UInt64(1) << 50


def _welcome(epoch: Int, poll: Bool) raises -> Welcome:
    return Welcome.decode(
        '{"type":"welcome","protocol":1,"epoch":'
        + String(epoch)
        + ',"heartbeat_interval_ms":5000,"grace_ms":15000,"pool":"builders","session":"session-0001",'
        + '"dispatch_poll":'
        + ("true" if poll else "false")
        + "}"
    )


def _start(job_id: String, allocation_id: String) -> String:
    return (
        '{"kind":"start","job_id":"'
        + job_id
        + '","allocation_id":"'
        + allocation_id
        + '","start":{"job_id":"'
        + job_id
        + '","allocation_id":"'
        + allocation_id
        + '","image":"'
        + String(IMAGE)
        + '","booked":{"cpu_millis":1000,"memory_bytes":1073741824},"wall_ms":86400000}}'
    )


def _stop(job_id: String, allocation_id: String) -> String:
    return '{"kind":"stop","job_id":"' + job_id + '","allocation_id":"' + allocation_id + '"}'


comptime A1 = "11111111111111111111111111111111"
comptime A2 = "22222222222222222222222222222222"
comptime A3 = "33333333333333333333333333333333"


def test_the_cell_follows_the_latest_welcome_until_it_is_closed() raises:
    var cell = Cell()
    var clock = ManualClock(start_ns=START_NS)
    assert_false(Bool(cell.try_route()))
    cell.publish(String("mac-01"), _welcome(9, True))
    var due = cell.try_route().value().copy()
    assert_equal(due.route.epoch, 9)
    assert_equal(String(due.route), "Route { host_id: mac-01, epoch: 9, session: .. }")
    assert_equal(cell.wait_route(clock).value().generation, due.generation)
    assert_false(cell.pause(0, due.generation, clock), "a pause of nothing ends on its deadline")
    cell.publish(String("mac-01"), _welcome(10, False))
    assert_false(Bool(cell.try_route()), "a welcome without dispatch_poll stops the poller")
    assert_true(cell.pause(1_000_000_000, due.generation, clock), "a later welcome cuts a pause short")
    cell.publish(String("mac-01"), _welcome(11, True))
    cell.close()
    assert_false(Bool(cell.try_route()))
    assert_false(Bool(cell.wait_route(clock)), "a closed cell gives no route")
    assert_true(cell.pause(UInt64.MAX, due.generation + 2, clock), "the close cuts a pause short")


comptime THE_SLEEP: Int = 2
"""The reading of a pause's clock that its wait takes just before it sleeps."""


struct _Wake(ThreadBody):
    """Once the pause has passed the mark, so that it sleeps or is about to,
    publishes a later welcome, or closes the cell, from another thread."""

    var cell: Cell
    var clock: SeamClock
    var close: Bool
    var reached: Bool

    def __init__(out self, cell: Cell, clock: SeamClock, close: Bool):
        self.cell = cell.copy()
        self.clock = clock.copy()
        self.close = close
        self.reached = False

    def run(mut self) raises:
        self.reached = self.clock.wait_reached()
        if self.close:
            self.cell.close()
        else:
            self.cell.publish(String("mac-01"), _welcome(10, True))


def _pausing(cell: Cell, time: ManualClock) raises -> UInt64:
    """Publishes a first welcome and takes the signal it gave, so a pause
    after it sleeps until the next one; the welcome's generation."""
    cell.publish(String("mac-01"), _welcome(9, True))
    var generation = cell.try_route().value().generation
    assert_false(cell.pause(0, generation, time), "a pause of nothing takes the signal of the first welcome")
    return generation


def test_a_new_welcome_ends_a_pause_while_it_sleeps() raises:
    var cell = Cell()
    var time = ManualClock(start_ns=START_NS)
    var generation = _pausing(cell, time)
    var clock = SeamClock(time, THE_SLEEP, hold=False)
    var waker = NamedThread[_Wake](String("welcome"), _Wake(cell, clock, False))
    # The manual clock never reaches the limit: only the welcome's signal ends this pause.
    assert_true(cell.pause(1_000_000_000, generation, clock), "a welcome during the pause cuts it short")
    assert_true(waker.join().reached, "the welcome came once the pause was under way")
    assert_equal(time.now_ns(), START_NS, "the clock never moved")
    var due = cell.try_route().value().copy()
    assert_equal(due.generation, generation + 1)
    assert_equal(due.route.epoch, 10)


def test_the_close_ends_a_pause_while_it_sleeps() raises:
    var cell = Cell()
    var time = ManualClock(start_ns=START_NS)
    var generation = _pausing(cell, time)
    var clock = SeamClock(time, THE_SLEEP, hold=False)
    var closer = NamedThread[_Wake](String("close"), _Wake(cell, clock, True))
    # The manual clock never reaches the limit: only the close's signal ends this pause.
    assert_true(cell.pause(UInt64.MAX, generation, clock), "the close during the pause cuts it short")
    assert_true(closer.join().reached, "the close came once the pause was under way")
    assert_true(clock.reached())
    assert_equal(time.now_ns(), START_NS, "the clock never moved")
    assert_false(Bool(cell.try_route()), "a closed cell gives no route")


def test_the_poller_lines_are_capped_and_the_drop_said() raises:
    var cell = Cell()
    var lines = List[String]()
    for i in range(LINES_CAP + 3):
        lines.append("line " + String(i))
    cell.note(lines^)
    var taken = cell.take_lines()
    assert_equal(len(taken), LINES_CAP + 1)
    assert_equal(taken[0], "dispatch: 3 log line(s) were dropped")
    assert_equal(taken[1], "line 0")
    assert_equal(len(cell.take_lines()), 0)


def test_an_answer_that_is_not_a_reply_is_a_failure_and_keeps_the_acks() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=START_NS)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    var transport = ScriptedTransport()
    transport.answer(200, '{"messages":[' + _stop("j1", A1) + "]}")
    transport.answer(200, "not json")
    transport.answer(200, '{"messages":7}')
    transport.answer(200, '{"messages":[{"kind":"stop","job_id":"j2","allocation_id":"bad id"}]}')
    transport.answer(200, '{"messages":[]}')
    var poller = _P(worker.handle(), FixedJitter(100), clock)
    var route = Route(String("mac-01"), 9, String("session-0001"))
    assert_true(poller.poll(transport, route) == Next.again())
    assert_true(poller.poll(transport, route) == Next.after(1_000))
    assert_true(poller.poll(transport, route) == Next.after(2_000))
    assert_true(poller.poll(transport, route) == Next.again(), "a reply of only broken messages has nothing to do")
    assert_true(poller.poll(transport, route) == Next.again())
    var posted = transport.posted()
    for i in range(1, 4):
        var acks = DispatchPoll.decode(posted[i].body).acks.copy()
        assert_equal(len(acks), 1, "the acks wait for a poll that is answered")
        assert_equal(acks[0].allocation_id, String(A1))
    assert_equal(len(DispatchPoll.decode(posted[4].body).acks), 0, "a broken message is not acknowledged")
    var lines = poller.take_lines()
    assert_equal(lines[0], "dispatch: a poll failed (its answer was not a usable reply); the next in 1000 ms (failed polls: 1)")
    assert_equal(String(Next.again()), "again")
    assert_equal(String(Next.after(5)), "after 5 ms")
    assert_equal(String(Next.room(4)), "room 4")
    assert_true(Next.room(4).is_room())
    assert_true(Next.again() != Next.room(0))
    worker.shutdown()


def test_messages_the_worker_has_no_room_for_are_held_until_it_takes_them() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=START_NS)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    fake.hold_creates()
    assert_true(worker.try_deliver(reply_of(job_start("r1", "a"))) == Handoff.Taken)
    assert_true(fake.wait_entered(1))
    for i in range(QUEUE):
        assert_true(worker.try_deliver(reply_of(job_start("q" + String(i), "a"))) == Handoff.Taken)
    var transport = ScriptedTransport()
    transport.answer(200, '{"messages":[' + _stop("j2", A2) + "," + _start("j3", A3) + "]}")
    transport.answer(200, '{"messages":[]}')
    var poller = _P(worker.handle(), FixedJitter(0), clock)
    var route = Route(String("mac-01"), 9, String("session-0001"))
    var full = poller.poll(transport, route)
    assert_true(full.is_room())
    assert_equal(poller.counts().undelivered, 1)
    assert_true(poller.poll(transport, route).is_room(), "nothing is polled while the worker has no room")
    assert_equal(len(transport.posted()), 1)
    clock.advance_ns(250_000_000)
    fake.release_creates()
    assert_true(worker.settle())
    assert_false(Bool(poller.hand_over()), "the held messages were taken")
    assert_true(poller.poll(transport, route).is_again())
    var acks = DispatchPoll.decode(transport.posted()[1].body).acks.copy()
    assert_equal(len(acks), 2)
    assert_equal(acks[0].allocation_id, String(A3), "a start is acknowledged before a stop")
    assert_equal(acks[1].allocation_id, String(A2))
    var lines = poller.take_lines()
    assert_equal(lines[0], "dispatch: the job worker has no room for 2 message(s) (undelivered answers: 1)")
    assert_equal(lines[1], "dispatch: the job worker took 2 held message(s) 250 ms after they arrived")
    assert_false(Bool(poller.hand_over()), "nothing is held any more")
    worker.shutdown()


def test_messages_for_a_worker_that_ended_are_dropped() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=START_NS)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    fake.hold_creates()
    assert_true(worker.try_deliver(reply_of(job_start("r1", "a"))) == Handoff.Taken)
    assert_true(fake.wait_entered(1))
    for i in range(QUEUE):
        assert_true(worker.try_deliver(reply_of(job_start("q" + String(i), "a"))) == Handoff.Taken)
    var transport = ScriptedTransport()
    transport.answer(200, '{"messages":[' + _stop("j2", A2) + "]}")
    transport.answer(200, '{"messages":[' + _stop("j4", A1) + "]}")
    var poller = _P(worker.handle(), FixedJitter(0), clock)
    var route = Route(String("mac-01"), 9, String("session-0001"))
    assert_true(poller.poll(transport, route).is_room())
    fake.release_creates()
    worker.shutdown()
    assert_false(Bool(poller.hand_over()))
    var gone = poller.poll(transport, route)
    assert_true(gone.is_again())
    var lines = poller.take_lines()
    assert_equal(lines[1], "dispatch: the job worker ended: 1 held message(s) dropped")
    assert_equal(lines[2], "dispatch: the job worker is gone: dropped 1 message(s) (undelivered answers: 2)")
    assert_true(poller.failed(UInt64(9_000)) == Next.after(9_000))


def main() raises:
    test_the_cell_follows_the_latest_welcome_until_it_is_closed()
    test_a_new_welcome_ends_a_pause_while_it_sleeps()
    test_the_close_ends_a_pause_while_it_sleeps()
    test_the_poller_lines_are_capped_and_the_drop_said()
    test_an_answer_that_is_not_a_reply_is_a_failure_and_keeps_the_acks()
    test_messages_the_worker_has_no_room_for_are_held_until_it_takes_them()
    test_messages_for_a_worker_that_ended_are_dropped()
    print("test_dispatch_cell: PASS")
