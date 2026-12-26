# =============================================================================
# test_store_queue_class.mojo: a job's priority class through the store
# (`insert_queued_classed`): recorded once, kept through a resubmit and a
# requeue, and ordering the queue with the job's age.
#
# The port of the four tests of crates/js-jobs/src/store/queue_class_tests.rs.
# `the_queue_orders_by_class_and_age` is also in
# src/js_jobs/tests/test_store_queue_class.mojo, over rows written directly;
# here the jobs are recorded through the store on an advancing clock, as Rust
# records them.
#
# Differences from the Rust tests:
# - Time is a `ManualClock` advanced in nanoseconds (`secs`).
# - A fourth requeue that Rust matches with `matches!(.., Err(IllegalTransition
#   { .. }))` is the `JobStoreError` the call raised, read with
#   `is_illegal_transition()`.
# =============================================================================

from std.memory import ArcPointer

from clock import ManualClock

from js_jobs import RandomIds
from js_jobs.attempt import FARM_REQUEUES
from js_jobs.class_ import JobClass
from js_jobs.error import JobStoreError
from js_jobs.record import DeclaredPort, JobSpec
from js_jobs.record_rows import JobRecord
from js_jobs.states import (
    AttemptOutcome,
    EndReason,
    JobState,
    ResultReason,
    StartFailure,
)
from js_jobs.store.job_store import JobStore
from js_jobs.store.jobs import NewJob
from js_state import Fake, Flaw
from js_types import JobId, RetryPolicy

from js_jobs_suite.fixtures import attempt_end, full_spec, host, policy, secs, share

comptime _Jobs = JobStore[Fake, RandomIds]


struct _Opened(Movable):
    """A job store over the in-memory fake, with its clock."""

    # The job store.
    var jobs: _Jobs
    # The clock the fake reads; advancing it moves the store's time.
    var clock: ManualClock

    def __init__(out self, var jobs: _Jobs, var clock: ManualClock):
        """A job store and the clock it reads."""
        self.jobs = jobs^
        self.clock = clock^


def _opened() raises -> _Opened:
    """A job store over a fresh in-memory fake, with its clock."""
    var clock = ManualClock()
    var store = ArcPointer[Fake](Fake.with_flaw(clock.copy(), Flaw.NONE))
    try:
        return _Opened(_Jobs.new(store^, RandomIds()), clock^)
    except e:
        raise Error("opens: " + String(e))


def _id(text: String) raises -> JobId:
    """The job id `text`."""
    return JobId.parse(text)


def _new_job(text: String, var spec: JobSpec) raises -> NewJob:
    """The job `text` with `spec`, of priority 0 and no client."""
    return NewJob(
        id=Optional[JobId](_id(text)), spec=spec^, priority=0, client=None
    )


def _submit(
    opened: _Opened, text: String, class_: JobClass, seconds: UInt64
) raises:
    """Records the job `text` of `class_` with the full spec, `seconds` seconds
    after the last one."""
    opened.clock.advance_ns(secs(seconds))
    var inserted = opened.jobs.insert_queued_classed(
        _new_job(text, full_spec()), class_, Optional[JobRecord]()
    )
    if not inserted.created:
        raise Error(text + " was not recorded")
    if inserted.record.class_ != class_:
        raise Error(text + ": the class was not recorded")


def _queue(opened: _Opened) raises -> List[String]:
    """The ids of the queue, in order."""
    var queued = opened.jobs.queued()
    var out = List[String]()
    for i in range(len(queued)):
        out.append(queued[i].id.as_str())
    return out^


def _expect_queue(opened: _Opened, want: List[String], what: String) raises:
    """Raises unless the queue is `want`."""
    var got = _queue(opened)
    if got != want:
        raise Error(what + ": the queue is " + String(len(got)) + " jobs in another order")


def test_a_job_is_recorded_of_its_class_and_a_resubmit_keeps_it() raises:
    """A job is recorded of its class and a resubmit keeps it. Catches a class
    not recorded or not read back, a resubmit that changes the class of the
    stored job, and a plain insert that is not of the default class."""
    var opened = _opened()
    _submit(opened, "kept", JobClass.Release, 1)
    var found = opened.jobs.get_job(_id("kept"))
    if found is None:
        raise Error("present")
    var stored = found.take()
    if stored.class_ != JobClass.Release:
        raise Error("the stored job is not of the class it was recorded with")
    var again = opened.jobs.insert_queued_classed(
        _new_job("kept", full_spec()), JobClass.Default, Optional[JobRecord](stored.copy())
    )
    if again.created or again.record.class_ != JobClass.Release:
        raise Error("a resubmit was not answered with the stored job")
    var read_ = opened.jobs.get_job(_id("kept"))
    if read_ is None or read_.value().class_ != JobClass.Release:
        raise Error("the resubmit changed the class")
    var plain = opened.jobs.insert_queued(_new_job("plain", full_spec()))
    if plain.record.class_ != JobClass.Default:
        raise Error("a plain insert is not of the default class")


def test_the_queue_orders_by_class_and_age() raises:
    """The queue orders by class and age: a release submitted 1000 s after a
    check goes ahead of it, one submitted 2100 s after (more than the
    30-minute step) goes behind it but ahead of a check submitted 1000 s before
    it, and two checks keep their submit order. Catches a queue that orders by
    submit alone (release work behind every older check) and one that orders by
    class alone (an old check behind every later release)."""
    var opened = _opened()
    _submit(opened, "check-old", JobClass.PrCheck, 1_000)
    _submit(opened, "release-near", JobClass.Release, 1_000)
    _submit(opened, "check-new", JobClass.PrCheck, 100)
    _submit(opened, "release-far", JobClass.Release, 1_000)
    var want = List[String]()
    want.append("release-near")
    want.append("check-old")
    want.append("release-far")
    want.append("check-new")
    _expect_queue(opened, want, "the order of the queue")


def test_a_lost_job_requeued_keeps_its_place_ahead_of_younger_jobs_of_its_class() raises:
    """A job sent back to the queue by its retry policy after its host was lost
    keeps its place: it is placed, lost and requeued, and is still first, ahead
    of a job of its class submitted while it ran and of the default-class job
    submitted before it. Catches a requeue that loses its place to younger jobs
    of its class (its order re-taken from the requeue), or that loses its
    class."""
    var opened = _opened()
    var retried = full_spec()
    retried.retry = Optional[RetryPolicy](policy(3))
    retried.ports = List[DeclaredPort]()
    opened.clock.advance_ns(secs(1_000))
    _ = opened.jobs.insert_queued_classed(
        _new_job("lost", retried^), JobClass.PrCheck, Optional[JobRecord]()
    )
    _ = opened.jobs.place(_id("lost"), host("host-a"), share())
    _submit(opened, "younger", JobClass.PrCheck, 100)
    opened.clock.advance_ns(secs(100))
    var lost = attempt_end(
        AttemptOutcome.HostLost,
        Optional[Int32](),
        Optional[ResultReason](),
        Optional[StartFailure](),
    )
    var now = opened.jobs.now()
    var requeued = opened.jobs.retry_txn(_id("lost"), lost^, now)
    if requeued.state != JobState.Queued or requeued.class_ != JobClass.PrCheck:
        raise Error("the lost job was not requeued in its class")
    var want = List[String]()
    want.append("lost")
    want.append("younger")
    _expect_queue(opened, want, "the lost job's place")


def test_a_lost_job_without_a_policy_is_requeued_in_place_three_times() raises:
    """A job the farm lost is requeued although its submitter set no retry
    policy: placed and lost, it is requeued at once as the same job ahead of a
    younger job of its class, three times, and the fourth loss is refused (the
    job ends as lost). Catches a lost job that is not requeued (the client
    would then submit the work again as a new job, behind everything queued
    since), one requeued under another id or behind younger work, and a requeue
    with no bound."""
    var opened = _opened()
    var spec = full_spec()
    spec.retry = Optional[RetryPolicy]()
    spec.ports = List[DeclaredPort]()
    opened.clock.advance_ns(secs(1_000))
    _ = opened.jobs.insert_queued_classed(
        _new_job("lost", spec^), JobClass.PrCheck, Optional[JobRecord]()
    )
    _submit(opened, "younger", JobClass.PrCheck, 100)
    var want = List[String]()
    want.append("lost")
    want.append("younger")
    for requeue in range(1, Int(FARM_REQUEUES) + 1):
        _ = opened.jobs.place(_id("lost"), host("host-" + String(requeue)), share())
        var lost = attempt_end(
            AttemptOutcome.HostLost,
            Optional[Int32](),
            Optional[ResultReason](),
            Optional[StartFailure](),
        )
        var now = opened.jobs.now()
        var requeued = opened.jobs.retry_txn(_id("lost"), lost^, now)
        if requeued.state != JobState.Queued:
            raise Error("requeue " + String(requeue) + ": the job is not queued")
        _expect_queue(opened, want, "requeue " + String(requeue))
        _ = opened.jobs.free(_id("lost"), EndReason.HostAbsent)
    _ = opened.jobs.place(_id("lost"), host("host-last"), share())
    var lost = attempt_end(
        AttemptOutcome.HostLost,
        Optional[Int32](),
        Optional[ResultReason](),
        Optional[StartFailure](),
    )
    var now = opened.jobs.now()
    var refused = Optional[JobStoreError]()
    var lost_id = _id("lost")
    try:
        _ = opened.jobs.retry_txn(lost_id, lost^, now)
    except e:
        refused = Optional[JobStoreError](e^)
    if refused is None or not refused.value().is_illegal_transition():
        raise Error("a fourth requeue: it was not refused as an illegal transition")


def main() raises:
    test_a_job_is_recorded_of_its_class_and_a_resubmit_keeps_it()
    test_the_queue_orders_by_class_and_age()
    test_a_lost_job_requeued_keeps_its_place_ahead_of_younger_jobs_of_its_class()
    test_a_lost_job_without_a_policy_is_requeued_in_place_three_times()
    print("test_store_queue_class: PASS")
