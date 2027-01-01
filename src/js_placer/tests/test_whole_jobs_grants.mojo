# =============================================================================
# test_whole_jobs_grants.mojo: the whole-host jobs of the engine and the grants of quiet hosts: a grant committed when its host is open, a commit that lands or fails, the bars a job and its mark carry, and the platform a job names.
#
# Covers js_placer/engine_whole_jobs.mojo, js_placer/engine_whole.mojo and js_placer/whole_jobs.mojo; the port of the tests of crates/js-sched-placer/src/whole_jobs_tests.rs that grant and commit hosts. The clocks are the test's: milliseconds passed by hand.
#
# Differences from Rust:
#
#   - The hosts of a test are `busy(name, seq)` entries; a set of hosts or marks is a list.
#   - The two steps of the platform test are looked up in the answer, where Rust sorts the answer by its debug text.
#   - `pending_on` answers the lease ids of the grants, so their term is the lease's term.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Exclusion, JobId, JobRecord
from js_placer.engine_jobs import job_failed
from js_placer.engine_hosts import host_gone
from js_placer.engine_whole import WHOLE_TERM, feed, pending_on
from js_placer.engine_whole_jobs import whole_job_failed, whole_job_placed
from js_placer.map import worker
from js_placer.testing import Tables, at, host, store
from js_placer.testing_engine import engine, engine_over, hosts, mark, run, run_with, whole
from js_placer.testing_whole_jobs import (
    busy,
    commit_of,
    fleet_of,
    marks_of,
    no_marks,
    one,
    platform_host,
    same_steps,
    strs,
    two,
    whole_on,
    written,
)
from js_placer.whole_jobs import WholeJobStep
from js_sched.input import Event
from js_sched.scheduler.view import leases_on, queued_len, state
from js_sched.scheduler.whole_api import whole_mark
from js_sched.scheduler.whole_restore import whole_barred
from js_sched.state import OpState
from js_sched.whole.bar import Bar
from js_types import HostId


def _has(steps: List[WholeJobStep], step: WholeJobStep) -> Bool:
    # Whether `steps` holds `step`.
    for found in steps:
        if found == step:
            return True
    return False


# Asserts that a job granted a quiet host is committed once the host is open. `b` is quiet: `j` is granted it in the whole-node term; with only `a` open nothing is committed and the grant stays; with `b` open the commit is the one step. Catches a job granted a quiet host that is not committed (it would hold the host for ever), one committed on a host that may not take a job now, a grant dropped because its host is not open, and a grant numbered in another term.
def test_a_job_granted_a_quiet_host_is_committed_when_the_host_is_open() raises:
    var tables = Tables()
    var j = whole(tables, "j")
    var e = engine([busy("a", 1), busy("b")])
    var queue = one(j)
    var both = hosts(strs("a", "b"))
    var only_a = hosts(strs("a"))
    var waiting = run_with(e, queue, no_marks(), both, only_a, 1_000)
    assert_equal(len(waiting), 0)
    var b = worker(host("b"))
    var pending = pending_on(e, b)
    assert_equal(len(pending), 1)
    assert_equal(pending[0].term, WHOLE_TERM)
    assert_true(same_steps(run(e, queue, no_marks(), 2_000), [commit_of(j, "b")]))
    var again = pending_on(e, b)
    assert_equal(len(again), 1)
    assert_true(again[0] == pending[0])


# Asserts that a commit that landed holds the host and one that failed puts the grant back. After the commit lands, the engine holds the allocation on `b` with its ports, the job leaves the queue and a heartbeat lists the lease; after a failure the grant is put back, the job stays queued, and the next pass commits it again. A job the engine does not queue changes nothing either way. Catches a commit that landed and left the job queued in the engine (it would be granted a second host), a hold the heartbeats do not list, a commit that failed and left its grant standing (the host would be held for a job that is not placed), and a grant that is not made again once put back.
def test_a_commit_that_landed_holds_the_host_and_one_that_failed_puts_the_grant_back() raises:
    var tables = Tables()
    var j = whole(tables, "j")
    var e = engine([busy("a", 1), busy("b")])
    var queue = one(j)
    var b = host("b")
    _ = run(e, queue, no_marks(), 1_000)
    whole_job_failed(e, j.id)
    assert_equal(len(pending_on(e, worker(b))), 0)
    assert_equal(len(e.whole_jobs), 1)
    whole_job_failed(e, j.id)
    assert_true(same_steps(run(e, queue, no_marks(), 2_000), [commit_of(j, "b")]))
    var ports = List[UInt16]()
    ports.append(8080)
    whole_job_placed(e, j.id, b, ports.copy())
    assert_true(e.whole_jobs.is_empty())
    assert_true(e.holds_jobs_on(b))
    assert_equal(len(e.job_leases_on(b)), 1)
    assert_equal(len(leases_on(e.sched, worker(b))), 1)
    whole_job_placed(e, j.id, b, ports^)
    whole_job_failed(e, j.id)
    assert_equal(len(e.job_leases_on(b)), 1)


# Asserts that a job without a grant is left alone when its commit fails, and leaves the queue with no hold when its host is forgotten before the commit lands. A marked `j` keeps its mark through `whole_job_failed`; a job whose host was forgotten leaves the queue with its operation cancelled and holds nothing, for the next pass to take the allocation up from the table. Catches a job whose commit failed while it had no grant (a marked job) disturbing its mark, and a commit that landed after the engine lost the grant holding a lease that is not there.
def test_a_job_without_a_grant_is_left_alone_or_leaves_the_queue_with_no_hold() raises:
    var tables = Tables()
    var j = whole(tables, "j")
    var marked = engine([busy("a", 1), busy("b", 2)])
    _ = run(marked, one(j), no_marks(), 20_000)
    var operation = marked.whole_jobs.get(j.id).value()
    whole_job_failed(marked, j.id)
    assert_true(Bool(whole_mark(marked.sched, operation)))
    var e = engine([busy("a", 1), busy("b")])
    _ = run(e, one(j), no_marks(), 1_000)
    var op = e.whole_jobs.get(j.id).value()
    host_gone(e, host("b"))
    whole_job_placed(e, j.id, host("b"), List[UInt16]())
    assert_true(e.whole_jobs.is_empty())
    assert_false(e.holds_jobs_on(host("b")))
    assert_false(Bool(state(e.sched, op)))


# Asserts that the bars of a job's failed prepares and those of its stored mark are merged by strength. `j` is kept off `a` by a hard bar until 100 s, and its stored mark on `b` records `a` for life: the scheduler bars `a` for life, and since `a` is barred the pass writes nothing new for a mark that already records it. Catches the bars of a job's failed prepares dropped when it is queued again (it would be granted the host that failed), those of its stored mark dropped, and the weaker of two bars on one host kept.
def test_the_bars_of_a_job_and_of_its_mark_are_merged_by_strength() raises:
    var tables = Tables()
    var j = whole(tables, "j")
    _ = j.prepare_bars.insert(host("a"), Exclusion.until(store(100_000)))
    var held = mark(j, "b", 5_000, 65_000, Optional[UInt64]())
    _ = held.exclusions.insert(host("a"), Exclusion.for_life())
    var e = engine([busy("a", 1), busy("b", 2)])
    assert_equal(len(run(e, one(j), marks_of(held), 20_000)), 0)
    var barred = whole_barred(e.sched, e.whole_jobs.get(j.id).value(), at(20_000))
    assert_equal(len(barred), 1)
    assert_true(barred.key_at(0) == worker(host("a")))
    assert_true(barred.value_at(0) == Bar.ForLife)


# Asserts that a job whose prepare failed on a host is marked on another. `j` was barred from `a` until 100 s: it marks `b`, and the mark written names `a` as excluded until then. Catches a job's failed prepares not kept off its host when it is queued again (its next mark would be on the host that failed).
def test_a_job_is_marked_on_another_host_than_the_one_its_prepare_failed_on() raises:
    var tables = Tables()
    var j = whole(tables, "j")
    var until = Exclusion.until(store(100_000))
    _ = j.prepare_bars.insert(host("a"), until)
    var e = engine([busy("a", 1), busy("b", 2)])
    var steps = run(e, one(j), no_marks(), 20_000)
    assert_equal(len(steps), 1)
    var marked = written(steps[0])
    assert_true(marked.host == host("b"))
    assert_equal(len(marked.exclusions), 1)
    assert_true(marked.exclusions.get(host("a")).value() == until)


# Asserts that a back-off a job's row carries is kept soft in the mark written. `j` is backed off `a` until 100 s, so it marks `b`, and the mark written keeps `a` as a back-off until then. Catches a back-off a job's row carries (one an older build wrote when a hold could be given up) dropped, or written back as a hard exclusion.
def test_a_back_off_on_a_jobs_row_is_kept_soft_in_the_mark_written() raises:
    var tables = Tables()
    var j = whole(tables, "j")
    var backoff = Exclusion.backoff(store(100_000))
    _ = j.prepare_bars.insert(host("a"), backoff)
    var e = engine([busy("a", 1), busy("b", 2)])
    var steps = run(e, one(j), no_marks(), 20_000)
    assert_equal(len(steps), 1)
    var marked = written(steps[0])
    assert_true(marked.host == host("b"))
    assert_equal(len(marked.exclusions), 1)
    assert_true(marked.exclusions.get(host("a")).value() == backoff)


# Asserts that a grant a round of another term made is put back for a job too. `j` marks `a`; the allocation on `a` is let go and a plain tick grants `a` to `j` outside the whole-host term: it is put back at once, and the next pass commits it in the whole-host term. Catches a grant a round of another term made (a job placed in it) kept for the job, numbered as the next allocation.
def test_a_grant_outside_the_whole_round_is_put_back_for_a_job_too() raises:
    var tables = Tables()
    var j = whole(tables, "j")
    var e = engine([busy("a", 1), busy("b", 2)])
    var queue = one(j)
    _ = run(e, queue, no_marks(), 20_000)
    var operation = e.whole_jobs.get(j.id).value()
    job_failed(e, JobId.parse("held-1"))
    _ = feed(e, at(21_000), Event.Tick())
    var queued = state(e.sched, operation)
    assert_true(Bool(queued) and queued.value() == OpState.Queued())
    var steps = run(e, queue, no_marks(), 22_000)
    assert_true(same_steps(steps, [commit_of(j, "a")]))
    assert_equal(pending_on(e, worker(host("a")))[0].term, WHOLE_TERM)


# Asserts that the engine queues a whole-host job only while it is queued. With `j` queued and marked the engine queues its operation; once `j` has left the queue the next pass cancels the operation, and the scheduler queues nothing. Catches the whole-host round run for no job, an operation kept for a job that left the queue, and a mark kept for it.
def test_the_engine_queues_a_whole_host_job_only_while_it_is_queued() raises:
    var tables = Tables()
    var j = whole(tables, "j")
    var e = engine([busy("a", 1), busy("b", 2)])
    _ = run(e, one(j), no_marks(), 20_000)
    assert_equal(len(e.whole_jobs), 1)
    assert_equal(queued_len(e.sched), 1)
    _ = run(e, List[JobRecord](), no_marks(), 22_000)
    assert_true(e.whole_jobs.is_empty())
    assert_equal(queued_len(e.sched), 0)


# Asserts that a whole-host job is granted only a host of the platform it names. With a quiet Linux host `a` and a quiet Mac `b`, a job that names Linux on x86_64 is committed on `a` alone and one that names macOS on arm64 on `b` alone, whichever is queued first. Catches a whole-host job granted a host of another platform, as it was when every whole-machine request asked nothing of its host.
def test_a_whole_host_job_is_granted_only_a_host_of_the_platform_it_names() raises:
    var tables = Tables()
    var linux = whole_on(tables, "linux", "linux", "x86_64")
    var mac = whole_on(tables, "mac", "macos", "arm64")
    for order in range(2):
        var queue = two(mac, linux) if order == 0 else two(linux, mac)
        var fleet = fleet_of(platform_host("a", "linux", "x86_64"), platform_host("b", "macos", "arm64"))
        var e = engine_over(fleet)
        var steps = run(e, queue, no_marks(), 1_000)
        assert_equal(len(steps), 2, String(order))
        assert_true(_has(steps, commit_of(linux, "a")), String(order))
        assert_true(_has(steps, commit_of(mac, "b")), String(order))


# Asserts that a whole-host job that names a platform no host has is granted none. A job that names Linux on arm64 beside two hosts of other platforms is queued and granted none. Catches a whole-host job that names a platform no host has granted a host anyway.
def test_a_whole_host_job_of_a_platform_no_host_has_is_granted_none() raises:
    var tables = Tables()
    var arm = whole_on(tables, "arm", "linux", "arm64")
    var fleet = fleet_of(platform_host("a", "linux", "x86_64"), platform_host("b", "macos", "arm64"))
    var e = engine_over(fleet)
    var queue = one(arm)
    assert_equal(len(run(e, queue, no_marks(), 1_000)), 0)
    assert_equal(len(run(e, queue, no_marks(), 2_000)), 0)
    for name in strs("a", "b"):
        assert_equal(len(pending_on(e, worker(host(name)))), 0, name)


# Asserts that a whole-host job whose constraints are no platform requirements is not queued. Such a job is not queued: no host is granted to it, and a well-formed whole-host job beside it still is. Catches a whole-host job whose constraints are no platform requirements queued with no needs, so that any host could be granted to it.
def test_a_whole_host_job_whose_constraints_are_no_platform_requirements_is_not_queued() raises:
    var tables = Tables()
    var odd = whole(tables, "odd")
    _ = odd.spec.constraints.capabilities.insert("no-such-key", "1")
    var plain = whole(tables, "plain")
    var e = engine([busy("a"), busy("b")])
    var queue = two(odd, plain)
    var steps = run(e, queue, no_marks(), 1_000)
    assert_equal(len(steps), 1)
    assert_true(steps[0].is_commit(), "not a commit")
    assert_true(steps[0].job.value() == plain.id)


def main() raises:
    test_a_job_granted_a_quiet_host_is_committed_when_the_host_is_open()
    test_a_commit_that_landed_holds_the_host_and_one_that_failed_puts_the_grant_back()
    test_a_job_without_a_grant_is_left_alone_or_leaves_the_queue_with_no_hold()
    test_the_bars_of_a_job_and_of_its_mark_are_merged_by_strength()
    test_a_job_is_marked_on_another_host_than_the_one_its_prepare_failed_on()
    test_a_back_off_on_a_jobs_row_is_kept_soft_in_the_mark_written()
    test_a_grant_outside_the_whole_round_is_put_back_for_a_job_too()
    test_the_engine_queues_a_whole_host_job_only_while_it_is_queued()
    test_a_whole_host_job_is_granted_only_a_host_of_the_platform_it_names()
    test_a_whole_host_job_of_a_platform_no_host_has_is_granted_none()
    test_a_whole_host_job_whose_constraints_are_no_platform_requirements_is_not_queued()
    print("test_whole_jobs_grants: PASS")
