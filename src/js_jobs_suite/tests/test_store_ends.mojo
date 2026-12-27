# =============================================================================
# test_store_ends.mojo: the ends a job store tells (`tell_ends`) that need the
# suite's `Rig`: each call that ends a job tells the record it committed once,
# and a call that ends nothing tells nothing.
#
# The port of `each_call_that_ends_a_job_tells_the_record_it_committed_once`
# and `a_call_that_ends_no_job_tells_nothing` of
# crates/js-jobs/src/store/ends_tests.rs. The third test of that file,
# `a_second_listener_is_ignored_by_the_job_store_and_its_views`, is in
# src/js_jobs/tests/test_store_ends.mojo.
#
# Differences from the Rust tests:
# - The listener is an `EndRecorder` (`take_told()` is Rust's `taken`).
# - `fail_prepare_with` is given a `Beside` that gives no row (`NoRows`).
# - A result of a call that Rust compares whole (`Err(..)`) is the
#   `JobStoreError` the call raised.
# =============================================================================

from js_jobs.error import JobStoreError
from js_jobs.record import Booked
from js_jobs.record_rows import JobRecord
from js_jobs.states import EndReason, Exclusion, JobState, StartFailure
from js_jobs.result import JobEnd
from js_jobs.store.core import EndRecorder
from js_jobs.store.jobs import NoRows
from js_jobs.store.whole import Placement
from js_jobs.store.whole_prepare import FailedPrepare
from js_jobs._ordered import OrderedMap
from js_state import Flaw, StoreError
from js_state_conformance import FakeBackend
from js_types import HostId, JobId

from js_jobs_suite.fixtures import exited, host, secs, whole_host_spec
from js_jobs_suite.harness import Rig, rig
from js_jobs_suite.interfere import INJECTED
from js_state_conformance import Backend


def _stored[B: Backend](r: Rig[B], id: JobId) raises -> JobRecord:
    """The job `id` as the store holds it."""
    var job = r.jobs.get_job(id)
    if job is None:
        raise Error("the job is held")
    return job.take()


def _failed(terminal: Bool) -> FailedPrepare:
    """A failed prepare of a job's first prepare, terminal or not."""
    return FailedPrepare(1, OrderedMap[HostId, Exclusion](), terminal, None)


def _whole_placed[B: Backend](r: Rig[B], text: String, on: String) raises -> JobId:
    """Records the whole-host job `text` and places it on `on`."""
    var id = r.queue_spec(text, whole_host_spec())
    var placement = Placement()
    placement.prepare_timeout_ns = Optional[UInt64](secs(60))
    _ = r.jobs.place_with(id, host(on), Booked.whole_host(), placement^)
    return id^


def test_each_call_that_ends_a_job_tells_the_record_it_committed_once() raises:
    """Every call that ends a job tells the record it committed, once and in
    the order of the commits: an exit through `end_job`, a queued job failed
    to start through `end_and_unmark`, the cancel of a queued job, a loss
    through `end_and_free`, the last failed prepare of a whole-host job, and a
    loss through a guarded view of the job store, which tells whom its job
    store names. Each told record is the one the store holds. Catches a path
    that ends a job without telling (its end would be missing from
    `js_jobs_ended_total`), a record told before its end was written, and a
    view that drops the listener."""
    var r = rig(FakeBackend(Flaw.NONE))
    var told = EndRecorder()
    r.jobs.tell_ends(told)

    var ran = r.running("ran")
    var exit = r.jobs.end_job(ran, exited(0))
    var waits = r.queue("waits")
    var refused = r.jobs.end_and_unmark(
        waits, JobEnd.failed_to_start(StartFailure.NoCapacity)
    )
    var asked = r.queue("asked")
    var cancelled = r.jobs.request_cancel(asked)
    var gone = r.running("gone")
    var lost = r.jobs.end_and_free(gone, JobEnd.lost(), EndReason.HostAbsent)[0].copy()
    var whole = _whole_placed(r, "whole", "host-b")
    var beside = NoRows()
    var over = r.jobs.fail_prepare_with(whole, _failed(True), beside)[0].copy()
    var viewed = r.running("viewed")
    var view = r.jobs.guarded_absent(host("host-a"))
    var silent = view.end_job(viewed, JobEnd.host_silent())

    var states = List[JobState]()
    states.append(exit.state)
    states.append(refused.state)
    states.append(cancelled.state)
    states.append(lost.state)
    states.append(over.state)
    states.append(silent.state)
    var want = List[JobState]()
    want.append(JobState.Succeeded)
    want.append(JobState.failed_to_start(StartFailure.NoCapacity))
    want.append(JobState.Cancelled)
    want.append(JobState.Lost)
    want.append(JobState.failed_to_start(StartFailure.ExclusiveNotReady))
    want.append(JobState.Lost)
    for i in range(len(want)):
        if states[i] != want[i]:
            raise Error(
                "end " + String(i) + " left the job " + String(states[i])
                + ", not " + String(want[i])
            )
    var ids = List[JobId]()
    ids.append(ran.copy())
    ids.append(waits.copy())
    ids.append(asked.copy())
    ids.append(gone.copy())
    ids.append(whole.copy())
    ids.append(viewed.copy())
    var ends = List[JobRecord]()
    ends.append(exit^)
    ends.append(refused^)
    ends.append(cancelled^)
    ends.append(lost^)
    ends.append(over^)
    ends.append(silent^)
    var got = told.take_told()
    if len(got) != len(ends):
        raise Error(
            "told " + String(len(got)) + " records, not " + String(len(ends))
        )
    for i in range(len(ends)):
        if _stored(r, ids[i]) != ends[i]:
            raise Error("the record of end " + String(i) + " is not the stored job")
        if got[i] != ends[i]:
            raise Error("the record told for end " + String(i) + " is not the stored job")


def test_a_call_that_ends_no_job_tells_nothing() raises:
    """A call that ends no job tells nothing: an end of a job that has ended
    (through `end_job`, `end_and_unmark`, `end_and_free`, which still frees its
    allocation, and a cancel), a cancel of a running job, which asks for the
    cancel and ends nothing yet, a failed prepare that sends its job back to
    the queue, and an end whose commit fails. Catches an end counted twice (a
    resend of a result the store already holds), a cancel counted before the
    host stops the job, and an end counted that never committed."""
    var r = rig(FakeBackend(Flaw.NONE))
    var told = EndRecorder()
    r.jobs.tell_ends(told)

    var ran = r.running("ran")
    _ = r.jobs.end_job(ran, exited(3))
    if len(told.take_told()) != 1:
        raise Error("the end itself is told")
    _ = r.jobs.end_job(ran, exited(0))
    _ = r.jobs.end_and_unmark(ran, JobEnd.lost())
    var freed = r.jobs.end_and_free(ran, JobEnd.lost(), EndReason.Exited)[1].copy()
    if not (freed.end_reason is not None and freed.end_reason.value() == EndReason.Exited):
        raise Error("the freed allocation does not hold the reason it was freed for")
    _ = r.jobs.request_cancel(ran)

    var running = r.running("running")
    var asked = r.jobs.request_cancel(running)
    if not (asked.state == JobState.Running and asked.cancel_requested):
        raise Error("a cancel of a running job is not an intent")

    var whole = _whole_placed(r, "whole", "host-b")
    var beside = NoRows()
    var again = r.jobs.fail_prepare_with(whole, _failed(False), beside)[0].copy()
    if again.state != JobState.Queued:
        raise Error("a failed prepare that is not the last did not requeue the job")

    var failing = r.running("failing")
    r.store[].fail_next()
    var refused = Optional[JobStoreError]()
    try:
        _ = r.jobs.end_job(failing, exited(0))
    except e:
        refused = Optional[JobStoreError](e.copy())
    if refused is None or not (
        refused.value()
        == JobStoreError.store(StoreError.failed(String(INJECTED)))
    ):
        raise Error("an end whose commit fails did not answer the store's error")
    if _stored(r, failing).state != JobState.Running:
        raise Error("an end whose commit fails changed the job")
    if len(told.take_told()) != 0:
        raise Error("a call that ends no job told a record")


def main() raises:
    test_each_call_that_ends_a_job_tells_the_record_it_committed_once()
    test_a_call_that_ends_no_job_tells_nothing()
    print("test_store_ends: PASS")
