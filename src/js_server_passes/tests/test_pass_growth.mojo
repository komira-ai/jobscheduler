# =============================================================================
# test_pass_growth.mojo: the rows of finished jobs do not outlive their windows.
#
# The port of the test `the_rows_of_finished_jobs_are_gone_once_their_windows_
# pass` of crates/js-lease-server/src/job_pass_growth_tests.rs. A server runs
# three finished jobs, passes every window of the tables (the longest is 90
# days), then runs thirty more and passes every window again: the rows left, by
# kind, are the same, and none of them is a row of a job.
#
# Catches a table that keeps a row per job for ever: the job, attempt,
# allocation and index rows, the usage rows, the callbacks and the dispatch
# queue.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import JobEnd, JobState, Output

from js_server_passes.alloc import Freed, free_allocation
from js_server_passes.limits import JobLimits
from js_server_passes.testing_pass import DAY
from js_server_passes.testing_rig import PassRig

comptime _PAST_EVERY_WINDOW: UInt64 = 91 * DAY
comptime _TICKS = 3


def _run_to_completion(rig: PassRig, prefix: String, count: Int) raises:
    for n in range(count):
        var id = rig.place(prefix + "-" + String(n), "host-a")
        _ = rig.jobs[].transition(id, JobState.Placed, JobState.Starting)
        _ = rig.jobs[].transition(id, JobState.Starting, JobState.Running)
        _ = rig.jobs[].end_job(id, JobEnd.exited(0, Output()))
        _ = free_allocation(rig.jobs[], id, Freed.HostConfirmed)


def _rows_by_kind(rig: PassRig) raises -> Dict[String, Int]:
    var kinds = Dict[String, Int]()
    var rows = rig.store[].scan_prefix("")
    for i in range(len(rows)):
        var key = rows[i].key.copy()
        var kind = String(key.split("/")[0])
        kinds[kind] = kinds.get(kind, 0) + 1
    return kinds^


def _after_every_window(mut rig: PassRig) raises -> Dict[String, Int]:
    rig.advance(_PAST_EVERY_WINDOW)
    for _ in range(_TICKS):
        rig.tick()
    return _rows_by_kind(rig)


def _shown(a: Dict[String, Int]) -> String:
    var out = String()
    for entry in a.items():
        out += entry.key + "=" + String(entry.value) + " "
    return out^


def _same(a: Dict[String, Int], b: Dict[String, Int]) -> Bool:
    if len(a) != len(b):
        return False
    for entry in a.items():
        var other = b.get(entry.key)
        if not other or other.value() != entry.value:
            return False
    return True


def test_the_rows_of_finished_jobs_are_gone_once_their_windows_pass() raises:
    """The rows left after three finished jobs and after thirty more are the
    same, and none of them is a row of a job."""
    var rig = PassRig.clocked(JobLimits.default())
    _run_to_completion(rig, "few", 3)
    var few = _after_every_window(rig)
    _run_to_completion(rig, "many", 30)
    var many = _after_every_window(rig)
    assert_true(
        _same(many, few),
        "the rows left grew with the jobs run: few " + _shown(few) + "many " + _shown(many),
    )
    var kinds: List[String] = ["job", "attempt", "alloc", "idx", "usage", "callback", "dispatch"]
    for kind in kinds:
        assert_false(kind in many, kind + " rows are left: " + _shown(many))


def main() raises:
    test_the_rows_of_finished_jobs_are_gone_once_their_windows_pass()
    print("test_pass_growth: ok")
