# =============================================================================
# test_whole_jobs_taint.mojo: the whole-host jobs of the engine and the hosts a taint closes: a tainted host is never the host a job waits on, a grant there is put back, and a host whose taint was cleared takes a job again. The clocks are the test's: milliseconds passed by hand.
#
# Covers js_placer/engine_whole_jobs.mojo and js_placer/engine_whole.mojo (`sync_taints`); the port of crates/js-sched-placer/src/whole_jobs_taint_tests.rs.
#
# Differences from Rust:
#
#   - The hosts of a test are `busy(name, seq)` entries; a set of hosts is a list of names.
#   - `assert_eq!` of a set of hosts the steps mark is a check that every mark is on `b` and one at least is written.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import JobId
from js_placer.engine_hosts import host_gone, host_up
from js_placer.engine_jobs import job_failed
from js_placer.testing import Tables, at, host
from js_placer.testing_engine import candidate, engine, mark, whole
from js_placer.testing_whole_jobs import (
    busy,
    commit_of,
    granted_on,
    marks_of,
    no_marks,
    only_mark,
    pass_tainted,
    same_steps,
    strs,
)
from js_sched.scheduler.view import state
from js_sched.scheduler.whole_api import whole_mark
from js_sched.state import OpState


def _is_queued(var found: Optional[OpState]) -> Bool:
    # Whether `found` is the state of an operation that waits queued.
    return Bool(found) and found.value() == OpState.Queued()


# Asserts that a job is committed on the open host and not granted the tainted one. `a` and `b` are quiet, `a` is tainted: the first pass commits the job on `b`, and nothing is granted on `a`. Catches komira-ai/jobscheduler#834: a job granted a quiet host a taint closes, which never becomes open, waits on that grant for ever while another quiet host is open.
def test_a_job_is_committed_on_the_open_host_and_not_granted_the_tainted_one() raises:
    var tables = Tables()
    var j = whole(tables, "j")
    var e = engine([busy("a"), busy("b")])
    var steps = pass_tainted(e, j, no_marks(), strs("a", "b"), strs("b"), strs("a"), 1_000)
    assert_true(same_steps(steps, [commit_of(j, "b")]))
    assert_equal(granted_on(e, "a"), 0)


# Asserts that a grant on a host that is then tainted is put back on the same operation. `a` is quiet but not open, `b` busy: `j` is granted `a` and keeps it, as a host that is only not open yet. Once `a` is tainted the grant is put back on the same operation, which waits queued and marks `b` in that very pass (the one other host), and when `b`'s allocation ends the job is committed on `b`. Catches a grant made on a host before its taint that is left standing (a cordon alone keeps it), and one put back as a new request (its queue time lost).
def test_a_grant_on_a_host_that_is_then_tainted_is_put_back() raises:
    var tables = Tables()
    var j = whole(tables, "j")
    var e = engine([busy("a"), busy("b", 2)])
    var kept = pass_tainted(e, j, no_marks(), strs("a", "b"), strs("b"), List[String](), 1_000)
    assert_equal(len(kept), 0)
    assert_equal(granted_on(e, "a"), 1)
    var operation = e.whole_jobs.get(j.id).value()
    var put_back = pass_tainted(e, j, no_marks(), strs("a", "b"), strs("b"), strs("a"), 2_000)
    var marked = only_mark(put_back)
    assert_true(marked.host == host("b"))
    assert_equal(granted_on(e, "a"), 0)
    assert_true(e.whole_jobs.get(j.id).value() == operation)
    assert_true(_is_queued(state(e.sched, operation)))
    job_failed(e, JobId.parse("held-2"))
    var steps = pass_tainted(e, j, marks_of(marked), strs("a", "b"), strs("b"), strs("a"), 3_000)
    assert_true(same_steps(steps, [commit_of(j, "b")]))


# Asserts that a job with every host tainted stays queued and writes nothing. `a` and `b` are quiet and both tainted: pass after pass, the first included, writes nothing, marks nothing, grants nothing, and keeps the job queued on the one operation. Catches a job that writes on every pass while every host is tainted (a mark made, deleted and made again, a grant churned), and one ended or forgotten for it.
def test_a_job_with_every_host_tainted_stays_queued_and_writes_nothing() raises:
    var tables = Tables()
    var j = whole(tables, "j")
    var e = engine([busy("a"), busy("b")])
    var both = strs("a", "b")
    assert_equal(len(pass_tainted(e, j, no_marks(), both, List[String](), both, 1_000)), 0)
    var operation = e.whole_jobs.get(j.id).value()
    assert_false(Bool(whole_mark(e.sched, operation)))
    var times = List[UInt64]()
    times.append(2_000)
    times.append(20_000)
    times.append(120_000)
    for now_ms in times:
        assert_equal(len(pass_tainted(e, j, no_marks(), both, List[String](), both, now_ms)), 0)
        assert_true(_is_queued(state(e.sched, operation)))
        assert_false(Bool(whole_mark(e.sched, operation)))
        assert_equal(granted_on(e, "a"), 0)
        assert_equal(granted_on(e, "b"), 0)
    assert_true(e.whole_jobs.get(j.id).value() == operation)


# Asserts that a host whose taint was cleared takes a job again. `a` alone is tainted, then its taint is cleared and it is open: the next pass commits the job on `a`. Catches a cordon the engine never lifts once the taint is cleared (the host would be lost to whole-host jobs for good).
def test_a_host_whose_taint_was_cleared_takes_a_job_again() raises:
    var tables = Tables()
    var j = whole(tables, "j")
    var e = engine([busy("a")])
    assert_equal(len(pass_tainted(e, j, no_marks(), strs("a"), List[String](), strs("a"), 1_000)), 0)
    assert_equal(granted_on(e, "a"), 0)
    var steps = pass_tainted(e, j, no_marks(), strs("a"), strs("a"), List[String](), 2_000)
    assert_true(same_steps(steps, [commit_of(j, "a")]))


# Asserts that a tainted host the registry forgot and that comes back still tainted is cordoned again. `a` is tainted, forgotten and back: the first pass marks the busy `b` and not `a`, the job is committed on `b` once `b`'s allocation ends, and `a` is granted nothing. Catches a host the registry forgot and that comes back still tainted, which the engine would believe still cordoned (forgetting the worker drops its cordon).
def test_a_tainted_host_forgotten_and_back_is_cordoned_again() raises:
    var tables = Tables()
    var j = whole(tables, "j")
    var e = engine([busy("a"), busy("b", 2)])
    var first = pass_tainted(e, j, no_marks(), strs("a", "b"), strs("b"), strs("a"), 1_000)
    var marked = only_mark(first)
    assert_true(marked.host == host("b"))
    var a = candidate("a", List[UInt64]())
    host_gone(e, a.host)
    host_up(e, a.host, a.shape, at(1_500))
    job_failed(e, JobId.parse("held-2"))
    var steps = pass_tainted(e, j, marks_of(marked), strs("a", "b"), strs("b"), strs("a"), 2_000)
    assert_true(same_steps(steps, [commit_of(j, "b")]))
    assert_equal(granted_on(e, "a"), 0)


# Asserts that with the other hosts busy a job marks one of them and not the tainted host. Four hosts, `a` tainted and quiet, `b`, `c` and `d` busy: in the first pass that sees it the job marks one of the busy hosts, never `a`, the next pass (given the mark) writes nothing, and the job is committed there once that host's allocation ends. Catches a job held to the tainted host while the others are busy: it would take the tainted host's grant as soon as it is the one quiet host, and keep it after another frees.
def test_with_the_other_hosts_busy_a_job_marks_one_of_them_and_not_the_tainted_host() raises:
    var tables = Tables()
    var j = whole(tables, "j")
    var e = engine([busy("a"), busy("b", 2), busy("c", 3), busy("d", 4)])
    var all = strs("a", "b", "c", "d")
    var open = strs("b", "c", "d")
    var steps = pass_tainted(e, j, no_marks(), all, open, strs("a"), 1_000)
    var marked = only_mark(steps)
    assert_true(marked.host != host("a"))
    assert_equal(granted_on(e, "a"), 0)
    var name = String(marked.host.as_str())
    var seq = 4
    if name == "b":
        seq = 2
    elif name == "c":
        seq = 3
    var stored = marks_of(marked)
    var kept = pass_tainted(e, j, stored, all, open, strs("a"), 1_500)
    assert_equal(len(kept), 0, "the mark is kept")
    job_failed(e, JobId.parse("held-" + String(seq)))
    var done = pass_tainted(e, j, stored, all, open, strs("a"), 21_000)
    assert_true(same_steps(done, [commit_of(j, name)]))


# Asserts that a mark on a host that is then tainted moves off it. `j`'s mark on the busy `a` is stored and `a` is then tainted: the pass writes the job's mark on `b`, the one other host, and not on `a`. Catches a stored mark left on a host that a taint then closes: the job would wait there for a host that is never given to it.
def test_a_mark_on_a_host_that_is_then_tainted_moves_off_it() raises:
    var tables = Tables()
    var j = whole(tables, "j")
    var e = engine([busy("a", 1), busy("b", 2)])
    var stored = marks_of(mark(j, "a", 5_000, 65_000, Optional[UInt64]()))
    var both = strs("a", "b")
    var kept = pass_tainted(e, j, stored, both, both, List[String](), 20_000)
    assert_equal(len(kept), 0, "the stored mark is kept")
    var steps = pass_tainted(e, j, stored, both, strs("b"), strs("a"), 21_000)
    var marks = 0
    for step in steps:
        if step.is_mark():
            marks += 1
            assert_true(step.mark.value().host == host("b"))
    assert_true(marks >= 1)


def main() raises:
    test_a_job_is_committed_on_the_open_host_and_not_granted_the_tainted_one()
    test_a_grant_on_a_host_that_is_then_tainted_is_put_back()
    test_a_job_with_every_host_tainted_stays_queued_and_writes_nothing()
    test_a_host_whose_taint_was_cleared_takes_a_job_again()
    test_a_tainted_host_forgotten_and_back_is_cordoned_again()
    test_with_the_other_hosts_busy_a_job_marks_one_of_them_and_not_the_tainted_host()
    test_a_mark_on_a_host_that_is_then_tainted_moves_off_it()
    print("test_whole_jobs_taint: PASS")
