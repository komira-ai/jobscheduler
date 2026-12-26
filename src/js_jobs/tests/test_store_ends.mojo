# =============================================================================
# test_store_ends.mojo: the ends a job store tells (`tell_ends`): the listener
# is set once.
#
# The port of one of the three tests of crates/js-jobs/src/store/ends_tests.rs.
# The other two (`each_call_that_ends_a_job_tells_the_record_it_committed_once`,
# `a_call_that_ends_no_job_tells_nothing`) are deferred to the suite port: they
# need `Rig`, the whole-host placement with `fail_prepare_with` and, for the
# second, the `Interfere` store's `fail_next`.
#
# Differences from the Rust code:
#   - The listener is an `EndRecorder`; the told records are read with
#     `take_told()`.
#   - The job store is over a plain `Fake`; `Rig.running` is `_running` below
#     (queue, place on `host-a`, move to starting and then to running).
#   - An exit carries `Output()` (Rust's `output()` fixture is only compared
#     with itself in the tests that were deferred).
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal

from clock import ManualClock

from js_state import Fake, Flaw
from js_types import HostId, JobId

from js_jobs.store.job_store import JobStore
from js_jobs.store.jobs import NewJob
from js_jobs.codec.fixtures import full_spec
from js_jobs.ids import RandomIds
from js_jobs.record import Booked
from js_jobs.result import JobEnd, Output
from js_jobs.states import JobState
from js_jobs.store.core import EndRecorder

comptime _Jobs = JobStore[Fake, RandomIds]


def _running(jobs: _Jobs, text: String) raises -> JobId:
    """Records the job `text`, places it on `host-a` and moves it to running."""
    var id = JobId.parse(text)
    _ = jobs.insert_queued(
        NewJob(
            id=Optional[JobId](id.copy()),
            spec=full_spec(),
            priority=0,
            client=None,
        )
    )
    var share = Booked.shape(2000, UInt64(1) << 30, UInt64(1) << 32, 1, 0)
    _ = jobs.place(id, HostId.new("host-a"), share)
    _ = jobs.transition(id, JobState.Placed, JobState.Starting)
    _ = jobs.transition(id, JobState.Starting, JobState.Running)
    return id^


def test_a_second_listener_is_ignored_by_the_job_store_and_its_views() raises:
    """The listener is set once: a second one, given to the job store or to a
    view of it, is ignored, and the first is told of the ends of both. Catches
    a second listener that replaces the first (a test's recorder taking the
    server's counts) or that a view keeps apart."""
    var jobs = _Jobs.new(
        ArcPointer[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE)), RandomIds()
    )
    var first = EndRecorder()
    jobs.tell_ends(first)
    var second = EndRecorder()
    var view = jobs.guarded_absent(HostId.new("host-a"))
    view.tell_ends(second)

    var here = _running(jobs, "here")
    _ = jobs.end_job(here, JobEnd.exited(0, Output()))
    var there = _running(jobs, "there")
    _ = view.end_job(there, JobEnd.exited(1, Output()))

    var told = first.take_told()
    assert_equal(len(told), 2)
    assert_equal(told[0].id.as_str(), here.as_str())
    assert_equal(told[1].id.as_str(), there.as_str())
    assert_equal(second.count(), 0)


def main() raises:
    test_a_second_listener_is_ignored_by_the_job_store_and_its_views()
    print("test_store_ends: PASS")
