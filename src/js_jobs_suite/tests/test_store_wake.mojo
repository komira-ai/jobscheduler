# =============================================================================
# test_store_wake.mojo: what the job store tells the other servers of its store
# after its commits (`Wake`) that needs the suite's `Interfere`: a submit wakes
# the queue and a write that did not happen wakes nothing, and a submit that
# loses its race tells nothing of its own.
#
# The port of `a_submit_wakes_the_queue_and_a_write_that_did_not_happen_wakes_
# nothing` and `a_submit_that_loses_its_race_tells_nothing_of_its_own` of
# crates/js-jobs/src/store/wake_tests.rs. The other tests of that file are in
# src/js_jobs/tests/test_store_wake.mojo.
#
# Differences from the Rust tests:
# - The second writer of the second test is a `Hook.insert_queued` (HOOKS.md,
#   store/wake_tests.rs:108), which opens a job store over the recording store
#   under the interference, so the winner's notices are recorded.
# - A submit answers whether it recorded the job, or the error it raised (an
#   empty `Optional[Bool]` for an error).
# =============================================================================

from std.memory import ArcPointer

from clock import ManualClock

from js_jobs import RandomIds
from js_jobs.store.job_store import JobStore
from js_jobs.store.jobs import NewJob
from js_jobs.wake import Wake
from js_state import Fake, Flaw, RecordingStore
from js_types import JobId

from js_jobs_suite.fixtures import full_spec, job_id
from js_jobs_suite.hooks import Hook
from js_jobs_suite.interfere import Interfere

comptime _Recorded = RecordingStore[Fake]
comptime _Store = Interfere[_Recorded]


struct _Told(Movable):
    """A job store over a store that records every notice sent, with the
    interference of the suite's rig around the recording."""

    # The store under the interference, which records the notices.
    var recorded: ArcPointer[_Recorded]
    # The store the job store writes to.
    var store: ArcPointer[_Store]
    # The job store.
    var jobs: JobStore[_Store, RandomIds]

    def __init__(
        out self,
        var recorded: ArcPointer[_Recorded],
        var store: ArcPointer[_Store],
        var jobs: JobStore[_Store, RandomIds],
    ):
        """A job store and the stores under it."""
        self.recorded = recorded^
        self.store = store^
        self.jobs = jobs^

    def wakes(self) raises -> List[Wake]:
        """The wakes the notices sent since the last call asked for, in the
        order sent."""
        var notices = self.recorded[].notices()
        self.recorded[].clear()
        var out = List[Wake]()
        for i in range(len(notices)):
            var wake = Wake.of(notices[i])
            if wake is None:
                raise Error("a job store's notice")
            out.append(wake.value().copy())
        return out^

    def submit(self, text: String) raises -> Optional[Bool]:
        """Submits the job `text`; whether this call recorded it, or none when
        the call raised."""
        var job = NewJob(
            id=Optional[JobId](job_id(text)),
            spec=full_spec(),
            priority=0,
            client=None,
        )
        try:
            return Optional[Bool](self.jobs.insert_queued(job).created)
        except:
            return Optional[Bool]()


def _told() raises -> _Told:
    """Opens a job store over a recording store over a fresh fake, under the
    interference."""
    var fake = ArcPointer[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE))
    var wrapped = ArcPointer[_Store](_Store(_Recorded(fake^)))
    var recorded = wrapped[].inner()
    try:
        var jobs = JobStore[_Store, RandomIds].new(wrapped.copy(), RandomIds())
        return _Told(recorded^, wrapped^, jobs^)
    except e:
        raise Error("the job store opens: " + String(e))


def test_a_submit_wakes_the_queue_and_a_write_that_did_not_happen_wakes_nothing() raises:
    """A submit wakes the queue, once its job is recorded; a resubmit of the
    same job, which writes nothing, and a submit whose commit fails send
    nothing. Catches a queue that is woken for a write that did not happen, and
    one never woken by a submit."""
    var told = _told()
    var first = told.submit("job-1")
    if first is None or not first.value():
        raise Error("the first submit did not record the job")
    var wakes = told.wakes()
    if not (len(wakes) == 1 and wakes[0] == Wake.queue()):
        raise Error("a submit did not wake the queue once")
    var again = told.submit("job-1")
    if again is None or again.value():
        raise Error("the same job again was recorded again")
    told.store[].fail_after(0)
    if told.submit("job-2") is not None:
        raise Error("the commit fails")
    if len(told.wakes()) != 0:
        raise Error("a write that did not happen woke something")


def test_a_submit_that_loses_its_race_tells_nothing_of_its_own() raises:
    """A submit that another writer's submit of the same id beat to the commit
    tells nothing of its own: the winner told. Catches a conflicted stamped
    write that sends its notices anyway."""
    var told = _told()
    var raced = NewJob(
        id=Optional[JobId](job_id("job-1")),
        spec=full_spec(),
        priority=0,
        client=None,
    )
    told.store[].before_next(Hook.insert_queued(raced^, want_created=True))
    var answered = told.submit("job-1")
    if answered is None or answered.value():
        raise Error("the other writer's job")
    var wakes = told.wakes()
    if not (len(wakes) == 1 and wakes[0] == Wake.queue()):
        raise Error("the winner's notice alone")


def main() raises:
    test_a_submit_wakes_the_queue_and_a_write_that_did_not_happen_wakes_nothing()
    test_a_submit_that_loses_its_race_tells_nothing_of_its_own()
    print("test_store_wake: PASS")
