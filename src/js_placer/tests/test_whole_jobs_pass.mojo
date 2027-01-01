# =============================================================================
# test_whole_jobs_pass.mojo: the whole-host jobs of the engine, driven as the placer's pass drives them: the queued jobs and stored marks of the tables handed over at each pass, and the writes the engine answers.
#
# Covers js_placer/engine_whole_jobs.mojo and js_placer/whole_jobs.mojo; the port of the tests of crates/js-sched-placer/src/whole_jobs_tests.rs that decide which jobs are queued and which marks are written, kept and deleted. The clocks are the test's: milliseconds passed by hand.
#
# Differences from Rust:
#
#   - The hosts of a test are `busy(name, seq)` entries; a set of hosts or marks is a list.
#   - `assert_eq!` of two lists of steps is `same_steps`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Exclusion, JobRecord
from js_placer.engine_whole_jobs import whole_jobs
from js_placer.map import worker
from js_placer.testing import Tables, at, host, store
from js_placer.testing_engine import beat, engine, hosts, mark, run, run_with, settings, share, waiting, whole
from js_placer.testing_whole_jobs import (
    busy,
    marks_of,
    no_marks,
    one,
    pass_with,
    same_steps,
    strs,
    two,
    unmark_of,
    written,
)
from js_placer.whole_jobs import WholeJobStep, WholeJobs
from js_sched.scheduler.cancel import cancel_whole
from js_sched.scheduler.snapshot import queue_snapshot
from js_sched.scheduler.view import max_wall, queued_len, request, state
from js_sched.scheduler.whole_view import WholeReason, whole_summary, whole_state
from js_sched.scheduler.whole_api import whole_mark
from js_state import StoreTime
from js_types import HostId, JobId
from js_types.sched import LeaseKind, WorkKey
from js_whole import WholeNodeConfig


# Asserts that settings are swapped in only when they differ, a pool with none queues nothing, and a stored mark of a job that is not queued is deleted when the pool has no settings. With none, the pass deletes the stray mark and queues nothing; with settings they are taken once and again only when they differ. Catches settings swapped in again when they have not changed, a pool with none given a queue, and a stored mark left behind for a job that is not queued because the pool has no settings.
def test_the_pool_settings_are_taken_and_only_when_they_differ() raises:
    var tables = Tables()
    var j = whole(tables, "j")
    var gone = whole(tables, "gone")
    var e = engine([busy("a", 1), busy("b", 2)])
    var queue = one(j)
    var stray = marks_of(mark(gone, "a", 5_000, 65_000, Optional[UInt64]()))
    var steps = pass_with(e, queue, stray, Optional[WholeNodeConfig](), 20_000)
    assert_true(same_steps(steps, [unmark_of(gone)]))
    assert_false(Bool(e.whole_settings))
    assert_true(e.whole_jobs.is_empty())
    assert_equal(queued_len(e.sched), 0)
    var first = settings()
    _ = pass_with(e, queue, no_marks(), Optional[WholeNodeConfig](first.copy()), 20_000)
    assert_true(e.whole_settings.value() == first)
    assert_equal(len(e.whole_jobs), 1)
    _ = pass_with(e, queue, no_marks(), Optional[WholeNodeConfig](first.copy()), 21_000)
    assert_true(e.whole_settings.value() == first)
    var second = first.copy()
    second.max_replace = 5
    _ = pass_with(e, queue, no_marks(), Optional[WholeNodeConfig](second.copy()), 22_000)
    assert_true(e.whole_settings.value() == second)


# Asserts that a stored mark of a job that is not a queued whole-host job is deleted (a cancelled, placed or ended job's, or a job that does not need the whole host), the mark of a queued whole-host job is not deleted with them, and a mark is not rewritten because its times differ below the millisecond the scheduler counts in. `gone` is not queued and `plain` needs a share: both marks are deleted, in the order of the table; `j`'s mark, made half a millisecond after its millisecond, is restored and written no more. Catches a stray mark left in the table.
def test_a_stored_mark_of_a_job_that_is_not_a_queued_whole_host_job_is_deleted() raises:
    var tables = Tables()
    var j = whole(tables, "j")
    var plain = share(tables, "plain")
    var gone = whole(tables, "gone")
    var e = engine([busy("a", 1), busy("b", 2)])
    var queue = List[JobRecord]()
    queue.append(j.copy())
    queue.append(plain.copy())
    var held = mark(j, "a", 5_000, 65_000, Optional[UInt64]())
    held.made = StoreTime(UInt64(5_000_500_000))
    var marks = marks_of(mark(gone, "b", 5_000, 65_000, Optional[UInt64]()))
    marks.append(held^)
    marks.append(mark(plain, "b", 5_000, 65_000, Optional[UInt64]()))
    var steps = run(e, queue, marks, 20_000)
    assert_true(same_steps(steps, [unmark_of(gone), unmark_of(plain)]))
    var keys = e.whole_jobs.keys()
    assert_equal(len(keys), 1)
    assert_true(keys[0] == j.id)
    var kept = whole_mark(e.sched, e.whole_jobs.get(j.id).value()).value().copy()
    assert_true(kept.worker == worker(host("a")))
    assert_true(kept.made == at(5_000))
    assert_true(kept.deadline == at(65_000))


# Asserts that a queued whole-host job is queued once, as a whole-machine request named for the job, from the time it was submitted, with its wall limit, and kept from no host. `j`, submitted at 3 s, is a whole-machine request named for the job; the pass at 5 s, the first to see it, marks `a` at once, and the view shows it holding `a` from 5 s, never early; it may run ten minutes; a pass that is given the mark writes nothing and has one operation however many passes see it; and at 6 s its age in the queue is three seconds, the time since its submit. Catches a job queued as another kind of request, with another name, from the time the pass found it (its age would start again at every restart), without its wall limit, queued again at each pass, or kept from a host until some time after its submit.
def test_a_queued_whole_host_job_is_queued_once_from_its_submit_time() raises:
    var tables = Tables()
    tables.set_ms(3_000)
    var j = whole(tables, "j")
    var e = engine([busy("a", 1), busy("b", 2)])
    var queue = one(j)
    var steps = run(e, queue, no_marks(), 5_000)
    assert_equal(len(steps), 1)
    var first = written(steps[0])
    assert_true(first.host == host("a"))
    assert_true(first.made == store(5_000))
    var operation = e.whole_jobs.get(j.id).value()
    var asked = request(e.sched, operation).value().copy()
    assert_true(asked.kind == LeaseKind.WholeMachine)
    assert_true(asked.key == WorkKey.new("job", "j"))
    var shown = whole_state(e.sched, operation).value().copy()
    assert_true(shown.is_holding(), "not holding")
    assert_true(shown.worker.value() == worker(host("a")))
    assert_true(shown.made == at(5_000))
    assert_true(shown.deadline == at(65_000))
    assert_true(shown.draining)
    assert_equal(max_wall(e.sched, operation).value(), UInt64(600) * 1_000_000_000)
    var stored = marks_of(first)
    assert_true(len(run(e, queue, stored, 6_000)) == 0)
    assert_true(e.whole_jobs.get(j.id).value() == operation)
    assert_equal(queued_len(e.sched), 1)
    assert_equal(queue_snapshot(e.sched).oldest_age.value(), UInt64(3) * 1_000_000_000)


# Asserts that a whole-host job that fits nowhere marks a busy host in the first pass that sees it, whatever the deprecated `drain_after` is set to (none, 30 s, an hour): `j`, submitted at 10 s and passed at 10 s itself, has a mark written on `a` made at 10 s with its deadline a minute on, is shown holding `a` from then, and the summary counts it as holding with nothing waiting early. Catches a request kept from a host until its `drain_after` has passed since its submit.
def test_a_whole_host_job_marks_a_busy_host_in_the_first_pass_whatever_drain_after_is() raises:
    var afters = List[UInt64]()
    afters.append(0)
    afters.append(30_000)
    afters.append(3_600_000)
    for after in afters:
        var tables = Tables()
        tables.set_ms(10_000)
        var j = whole(tables, "j")
        var e = engine([busy("a", 1), busy("b", 2)])
        var cfg = settings()
        cfg.drain_after_ms = after
        var steps = pass_with(e, one(j), no_marks(), Optional[WholeNodeConfig](cfg^), 10_000)
        var label = String(after)
        assert_equal(len(steps), 1, label)
        var marked = written(steps[0])
        assert_true(marked.host == host("a"), label)
        assert_true(marked.made == store(10_000), label)
        assert_true(marked.deadline == store(70_000), label)
        var shown = whole_state(e.sched, e.whole_jobs.get(j.id).value()).value().copy()
        assert_true(shown.is_holding(), label)
        assert_true(shown.made == at(10_000) and shown.deadline == at(70_000), label)
        var summary = whole_summary(e.sched).value().copy()
        assert_equal(summary.marks, 1, label)
        assert_equal(len(summary.waiting), 1, label)
        assert_true(summary.waiting[0].reason == WholeReason.Holding(), label)
        assert_equal(summary.waiting[0].count, 1, label)


# Asserts that a mark is written when made and not rewritten at or past its deadline. `j` marks `a` at 20 s with a deadline a minute on and the mark is written once; the next pass writes nothing, and neither does a pass at the deadline or long past it. Catches a mark made and never written, a written mark that is written again at every pass, and a mark given up or moved at its deadline (a write of a mark on another host, or a back-off on `a`).
def test_a_mark_is_written_when_made_and_not_rewritten_at_or_past_its_deadline() raises:
    var tables = Tables()
    var j = whole(tables, "j")
    var e = engine([busy("a", 1), busy("b", 2)])
    var queue = one(j)
    var steps = run(e, queue, no_marks(), 20_000)
    assert_equal(len(steps), 1)
    var first = written(steps[0])
    assert_true(first.job == j.id)
    assert_true(first.host == host("a"))
    assert_true(first.made == store(20_000))
    assert_true(first.deadline == store(80_000))
    assert_false(Bool(first.tail_end))
    assert_true(first.exclusions.is_empty())
    var stored = marks_of(first)
    assert_equal(len(run(e, queue, stored, 25_000)), 0)
    assert_equal(len(run(e, queue, stored, 80_000)), 0)
    assert_equal(len(run(e, queue, stored, 400_000)), 0)


# Asserts that a stored mark whose host said hello is taken back exactly as stored. `j`'s stored mark on `a`, made at 5 s with a tail ending at 90 s, is restored as stored when `a` said hello, and writes nothing. Catches a stored mark taken back on a host that never said hello, a deadline or tail changed on the way back in (the store raised the deadline at boot; adding a grace would stretch a drain at every restart loop), and the mark lost.
def test_a_stored_mark_whose_host_said_hello_is_restored_as_it_is_stored() raises:
    var tables = Tables()
    var j = whole(tables, "j")
    var e = engine([busy("a", 1), busy("b", 2)])
    var queue = one(j)
    var stored = marks_of(mark(j, "a", 5_000, 65_000, Optional[UInt64](90_000)))
    assert_equal(len(run(e, queue, stored, 20_000)), 0)
    var kept = whole_mark(e.sched, e.whole_jobs.get(j.id).value()).value().copy()
    assert_true(kept.worker == worker(host("a")))
    assert_true(kept.made == at(5_000))
    assert_true(kept.deadline == at(65_000))
    assert_true(kept.tail_end.value() == at(90_000))


# Asserts that a stored mark whose host says no hello waits until the time stored with it. With no hello, `j`'s stored mark with no wait is given one at 4 s, until 19 s, and the job is not queued; with that wait stored, nothing is decided at 18.999 s; at 19 s the mark is deleted and the job, queued without it, is marked afresh. Catches a stored mark given no wait (a restart or another server would begin it again), one given a wait by another clock or grace than the store's time plus `regain_grace`, a mark dropped before its stored wait ends while its host may still say hello, one kept past it (a host that never comes back would hold the job's place for ever), and a job whose mark is dropped that is not marked again.
def test_a_stored_mark_whose_host_never_says_hello_waits_until_its_stored_time() raises:
    var tables = Tables()
    var j = whole(tables, "j")
    var e = engine([busy("a", 1), busy("b", 2)])
    var queue = one(j)
    var stored = marks_of(mark(j, "a", 5_000, 65_000, Optional[UInt64]()))
    var none = hosts(List[String]())
    var open = hosts(strs("a", "b"))
    var first = run_with(e, queue, stored, none, open, 4_000)
    var wait = WholeJobStep.WaitForHello(j.id.copy(), host("a"), store(19_000))
    assert_true(same_steps(first, [wait^]))
    assert_true(e.whole_jobs.is_empty())
    var waits = marks_of(waiting(stored[0].copy(), 19_000))
    var early = run_with(e, queue, waits, none, open, 18_999)
    assert_equal(len(early), 0)
    assert_true(e.whole_jobs.is_empty())
    var steps = run_with(e, queue, waits, none, open, 19_000)
    assert_equal(len(steps), 2)
    assert_true(steps[0] == unmark_of(j))
    var again = written(steps[1])
    assert_true(again.host == host("a"))
    assert_true(again.made == store(19_000))
    assert_false(Bool(again.hello_by))
    assert_equal(len(e.whole_jobs), 1)


# Asserts that a waiting mark stands when the store's clock cannot be read. With no reading, a stored mark with no wait and one whose wait ended long ago both stand, nothing is written, and neither job is queued. Catches a mark that waits for its host's hello given a wait or dropped by a pass that could not read the store's clock (it would judge the wait by no clock at all).
def test_a_waiting_mark_stands_when_the_store_clock_cannot_be_read() raises:
    var tables = Tables()
    var j = whole(tables, "j")
    var k = whole(tables, "k")
    var e = engine([busy("a", 1), busy("b", 2)])
    var queue = two(j, k)
    var stored = marks_of(mark(j, "a", 5_000, 65_000, Optional[UInt64]()))
    stored.append(waiting(mark(k, "b", 5_000, 65_000, Optional[UInt64]()), 6_000))
    var input = WholeJobs(
        queue^,
        stored^,
        hosts(List[String]()),
        hosts(strs("a", "b")),
        List[HostId](),
        Optional[WholeNodeConfig](settings()),
        Optional[StoreTime](),
    )
    beat(e, strs("a", "b"), 100_000)
    assert_equal(len(whole_jobs(e, input, at(100_000))), 0)
    assert_true(e.whole_jobs.is_empty())


# Asserts that a mark taken back after its host said hello is written without the wait it was given. `j`'s mark on `a`, waiting until 19 s, is taken back at 12 s once `a` said hello: the job is queued with it, and the mark is written again as stored but for the wait. Catches a stored mark taken back after its host said hello that keeps the wait it was given while the host was silent (a later silence would then drop the mark at once, with no grace), and one whose other fields move on the way back.
def test_a_mark_taken_back_after_its_hello_is_written_without_its_wait() raises:
    var tables = Tables()
    var j = whole(tables, "j")
    var e = engine([busy("a", 1), busy("b", 2)])
    var queue = one(j)
    var held = mark(j, "a", 5_000, 65_000, Optional[UInt64](90_000))
    var stored = marks_of(waiting(held.copy(), 19_000))
    var steps = run(e, queue, stored, 12_000)
    assert_equal(len(steps), 1)
    assert_true(written(steps[0]) == held)
    var kept = whole_mark(e.sched, e.whole_jobs.get(j.id).value()).value().copy()
    assert_true(kept.made == at(5_000) and kept.deadline == at(65_000))
    assert_equal(len(run(e, queue, marks_of(held), 13_000)), 0)


# Asserts that a stored mark the scheduler cannot hold is replaced, or deleted when no host is left to mark. With the mark on `z`, which said hello and is no worker: a job that may already hold a host is marked on one the engine knows, and the stored mark is replaced; a job barred from every host it could hold, which marks none, has the stored mark deleted. Catches a stored mark on a host the engine cannot hold left standing under a job that holds no mark (the table would show a host held for it that holds nothing), or a job that is left unmarked for good.
def test_a_stored_mark_the_scheduler_cannot_hold_is_replaced_or_deleted() raises:
    var tables = Tables()
    var j = whole(tables, "j")
    var e = engine([busy("a", 1), busy("b", 2)])
    var queue = one(j)
    var stored = marks_of(mark(j, "z", 5_000, 65_000, Optional[UInt64]()))
    var known = hosts(strs("a", "b", "z"))
    var open = hosts(strs("a", "b"))
    var steps = run_with(e, queue, stored, known, open, 20_000)
    assert_equal(len(steps), 1)
    assert_true(written(steps[0]).host == host("a"))
    var barred = whole(tables, "w")
    for name in strs("a", "b"):
        _ = barred.prepare_bars.insert(host(name), Exclusion.for_life())
    var stored_w = marks_of(mark(barred, "z", 5_000, 65_000, Optional[UInt64]()))
    var fresh = engine([busy("a", 1), busy("b", 2)])
    var deleted = run_with(fresh, one(barred), stored_w, known, open, 20_000)
    assert_true(same_steps(deleted, [unmark_of(barred)]))


# Asserts that the operation of a job that left the queue or was dropped by the scheduler is replaced. `j` leaves the queue and its operation goes; a second job whose operation was cancelled in the scheduler is queued again under a new one. Catches the operation of a job that was cancelled, placed elsewhere or ended left in the scheduler (it would hold a mark and block a host for a job that is gone), and a job whose operation the scheduler dropped never queued again.
def test_the_operation_of_a_job_that_left_the_queue_or_was_dropped_is_replaced() raises:
    var tables = Tables()
    var j = whole(tables, "j")
    var k = whole(tables, "k")
    var e = engine([busy("a", 1), busy("b", 2)])
    _ = run(e, two(j, k), no_marks(), 5_000)
    var operation = e.whole_jobs.get(j.id).value()
    var other = e.whole_jobs.get(k.id).value()
    _ = run(e, one(k), no_marks(), 6_000)
    var keys = e.whole_jobs.keys()
    assert_equal(len(keys), 1)
    assert_true(keys[0] == k.id)
    assert_false(Bool(state(e.sched, operation)))
    _ = cancel_whole(e.sched, other)
    _ = run(e, one(k), no_marks(), 7_000)
    assert_true(e.whole_jobs.get(k.id).value() != other)
    assert_equal(queued_len(e.sched), 1)


def main() raises:
    test_the_pool_settings_are_taken_and_only_when_they_differ()
    test_a_stored_mark_of_a_job_that_is_not_a_queued_whole_host_job_is_deleted()
    test_a_queued_whole_host_job_is_queued_once_from_its_submit_time()
    test_a_whole_host_job_marks_a_busy_host_in_the_first_pass_whatever_drain_after_is()
    test_a_mark_is_written_when_made_and_not_rewritten_at_or_past_its_deadline()
    test_a_stored_mark_whose_host_said_hello_is_restored_as_it_is_stored()
    test_a_stored_mark_whose_host_never_says_hello_waits_until_its_stored_time()
    test_a_waiting_mark_stands_when_the_store_clock_cannot_be_read()
    test_a_mark_taken_back_after_its_hello_is_written_without_its_wait()
    test_a_stored_mark_the_scheduler_cannot_hold_is_replaced_or_deleted()
    test_the_operation_of_a_job_that_left_the_queue_or_was_dropped_is_replaced()
    print("test_whole_jobs_pass: PASS")
