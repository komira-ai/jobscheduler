# =============================================================================
# test_alloc.mojo: the one way an allocation is freed (`free_allocation`), the
# reason a free records (`reason_of`) and the answer to the provider reading a
# host absent (`lose_on_absent`).
#
# The port of the tests of crates/js-lease-server/src/job_alloc_tests.rs that
# do not read the usage history: `a_confirmation_frees_with_the_reason_of_the_
# jobs_end`, `a_host_memory_end_frees_its_allocation_for_memory`, `an_attempt_
# run_again_for_memory_frees_for_memory` (its allocation's reason),
# `an_input_failure_frees_as_exited_and_an_unavailable_input_as_refused` and
# `a_confirmation_frees_only_a_job_that_ended_or_was_cancelled`; and tests of
# `lose_on_absent`, whose Rust tests are in job_loss_tests.rs. The usage history
# rows are in test_alloc_history.mojo, test_alloc_history_more.mojo and
# test_alloc_end.mojo; `answer_retired` is in test_alloc_retired.mojo.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import (
    AllocationStep,
    AttemptRecord,
    Booked,
    EndReason,
    JobEnd,
    JobId,
    JobRecord,
    JobResult,
    JobSpec,
    JobState,
    Needs,
    Output,
    ResultReason,
    StartFailure,
    keys,
)
from js_jobs_suite.fixtures import full_spec, host
from js_jobs_suite.harness import Rig, rig
from js_jobs_suite.hooks import Hook
from js_state import Flaw
from js_state_conformance import FakeBackend
from js_types import Resources, RetryPolicy
from js_usage import EndedReason

from js_server_passes.alloc_history import ended_reason
from js_server_passes.alloc import (
    Freed,
    free_allocation,
    lose_on_absent,
    reason_of,
)

comptime _Rig = Rig[FakeBackend]


def _new() raises -> _Rig:
    """A job store over a fresh fake on a manual clock, with a store wrapper
    that can fail a commit or a read."""
    return rig(FakeBackend(Flaw.NONE))


def _policy(max_attempts: UInt32) -> RetryPolicy:
    """A policy of `max_attempts` attempts with the default waits."""
    return RetryPolicy(
        max_attempts=max_attempts,
        initial_backoff_ns=Optional[UInt64](),
        max_backoff_ns=Optional[UInt64](),
    )


def _spec(retry: Optional[RetryPolicy]) -> JobSpec:
    """A job that runs `run --fast` under `retry`, declaring no port, so any
    number of them share a host."""
    var spec = full_spec()
    spec.ports.clear()
    spec.host_ports.clear()
    spec.retry = retry.copy()
    return spec^


def _sized(retry: Optional[RetryPolicy]) raises -> JobSpec:
    """`_spec` with its memory and CPU left to the history."""
    var spec = _spec(retry)
    spec.needs = Needs.shape(Resources.new(0, 0, 0, Optional[String]()))
    return spec^


def _booked(memory: UInt64) -> Booked:
    """A share of the host that books `memory` bytes."""
    return Booked.shape(1500, memory, UInt64(2) << 30, 0, 0)


def _placed(
    r: _Rig, name: String, on: String, spec: JobSpec, booked: Booked
) raises -> JobRecord:
    """Records the job `name` with `spec` and places it on `on` with `booked`;
    its record."""
    var id = r.queue_spec(name, spec)
    _ = r.jobs.place(id, host(on), booked)
    return r.jobs.get_job(id).value().copy()


def _run(r: _Rig, id: JobId) raises -> JobRecord:
    """Moves the placed job `id` to running."""
    _ = r.jobs.transition(id, JobState.Placed, JobState.Starting)
    return r.jobs.transition(id, JobState.Starting, JobState.Running)


def _on_h1(
    r: _Rig, name: String, retry: Optional[RetryPolicy]
) raises -> JobRecord:
    """The job `name` placed on `h1` under `retry`."""
    return _placed(r, name, "h1", _spec(retry), _booked(UInt64(1) << 30))


def _running(
    r: _Rig, name: String, retry: Optional[RetryPolicy]
) raises -> JobRecord:
    """The job `name` placed on `h1` under `retry` and running."""
    var job = _on_h1(r, name, retry)
    return _run(r, job.id)


def _reread(r: _Rig, id: JobId) raises -> JobRecord:
    """The record of the job `id`."""
    return r.jobs.get_job(id).value().copy()


def _exited(code: Int32) -> JobEnd:
    """An exit with `code`."""
    return JobEnd.exited(code, Output())


def _reason_with(
    ended: JobRecord, state: JobState, reason: Optional[ResultReason]
) -> EndReason:
    """What `reason_of` says of `ended` set to `state` with a result whose
    reason is `reason` (no result for none)."""
    var record = ended.copy()
    record.state = state
    if reason:
        record.result.value().reason = reason.value()
    else:
        record.result = Optional[JobResult]()
    return reason_of(record)


def _failed(ended: JobRecord, failure: StartFailure) -> EndReason:
    """What `reason_of` says of a job that failed to start for `failure`."""
    return _reason_with(
        ended, JobState.failed_to_start(failure), Optional[ResultReason]()
    )


def _same(found: EndReason, expected: EndReason, what: String) raises:
    """`found` is `expected`."""
    assert_true(found == expected, what)


def test_a_confirmation_frees_with_the_reason_of_the_jobs_end() raises:
    """The reason a confirmation records is the job's end: its result's reason
    when it has one, otherwise its state (a cancel asked for and not yet ended
    counts as a cancel). Catches a free that records another reason than the
    job ended for."""
    var r = _new()
    var job = _on_h1(r, "job-a", Optional[RetryPolicy]())
    _ = _run(r, job.id)
    var ended = r.jobs.end_job(job.id, _exited(0))
    var none = Optional[ResultReason]()
    _same(
        _reason_with(ended, JobState.Cancelled, none),
        EndReason.Cancelled,
        "cancelled",
    )
    _same(
        _reason_with(ended, JobState.Lost, none), EndReason.HostAbsent, "lost"
    )
    _same(
        _failed(ended, StartFailure.StartTimeout),
        EndReason.StartTimeout,
        "start timeout",
    )
    _same(
        _failed(ended, StartFailure.ExclusiveNotReady),
        EndReason.FailedPrepare,
        "exclusive not ready",
    )
    _same(
        _failed(ended, StartFailure.AgentRefused), EndReason.Refused, "refused"
    )
    _same(
        _failed(ended, StartFailure.NoCapacity), EndReason.Refused, "capacity"
    )
    _same(
        _failed(ended, StartFailure.InputUnavailable),
        EndReason.Refused,
        "input unavailable",
    )
    _same(
        _reason_with(
            ended,
            JobState.Failed,
            Optional[ResultReason](ResultReason.InputFailed),
        ),
        EndReason.Exited,
        "input failed",
    )
    _same(
        _reason_with(
            ended,
            JobState.Succeeded,
            Optional[ResultReason](ResultReason.Exit),
        ),
        EndReason.Exited,
        "exit",
    )
    _same(
        _reason_with(ended, JobState.Failed, none),
        EndReason.Exited,
        "failed with no result",
    )
    _same(
        _reason_with(
            ended,
            JobState.Failed,
            Optional[ResultReason](ResultReason.WallLimit),
        ),
        EndReason.WallLimit,
        "wall limit",
    )
    _same(
        _reason_with(
            ended, JobState.Failed, Optional[ResultReason](ResultReason.Memory)
        ),
        EndReason.Memory,
        "memory",
    )
    _same(
        _reason_with(
            ended,
            JobState.Failed,
            Optional[ResultReason](ResultReason.HostMemory),
        ),
        EndReason.Memory,
        "host memory",
    )
    _same(
        _reason_with(
            ended,
            JobState.Failed,
            Optional[ResultReason](ResultReason.Cancelled),
        ),
        EndReason.Cancelled,
        "result cancelled",
    )
    _same(
        _reason_with(ended, JobState.Queued, none),
        EndReason.Cancelled,
        "queued, never retried",
    )
    _same(
        _reason_with(ended, JobState.Placed, none),
        EndReason.Cancelled,
        "placed",
    )
    _same(
        _reason_with(ended, JobState.Starting, none),
        EndReason.Cancelled,
        "starting",
    )
    _same(
        _reason_with(ended, JobState.Running, none),
        EndReason.Cancelled,
        "running",
    )


def test_a_host_memory_end_frees_its_allocation_for_memory() raises:
    """The allocation of an attempt the kernel ended for its host's memory is
    freed for memory, whether a retry followed it (the job is queued again, its
    last attempt marked retried) or the job ended failed with that reason.
    Catches a host-memory retry freed as a refused start, and a retried attempt
    freed for another reason than a job that ended so."""
    var r = _new()
    var killed = JobEnd.host_memory(Optional[Int32](137), Output())
    var retried = _running(r, "job-retried", Optional[RetryPolicy]())
    var now = r.jobs.now()
    var queued = r.jobs.retry_txn(retried.id, AttemptRecord.of_end(killed), now)
    assert_equal(queued.state, JobState.Queued)
    _same(reason_of(queued), EndReason.Memory, "retried")
    var ended = _running(r, "job-ended", Optional[RetryPolicy]())
    var failed = r.jobs.end_job(ended.id, killed^)
    assert_equal(failed.state, JobState.Failed)
    _same(reason_of(failed), EndReason.Memory, "ended")


def test_an_attempt_run_again_for_memory_frees_for_memory() raises:
    """The allocation of an attempt the kernel killed at its own memory limit,
    which the job service ran again with more memory, is freed for memory, as
    the allocation of a job that ended so is, not as a refused start."""
    var r = _new()
    var job = _running(r, "job-a", Optional[RetryPolicy]())
    var killed = AttemptRecord.of_end(
        JobEnd.memory(Optional[Int32](137), Output())
    )
    var queued = r.jobs.retry_for_memory(
        job.id, killed^, UInt64(1) << 30, UInt64(2) << 30
    )
    assert_equal(queued.state, JobState.Queued)
    _same(reason_of(queued), EndReason.Memory, "run again")
    assert_true(
        ended_reason(Optional[EndReason](reason_of(queued)))
        == EndedReason.Released
    )


def test_an_input_failure_frees_as_exited_and_an_unavailable_input_as_refused() raises:
    """A job whose input failed while it ran ends failed with reason
    input-failed, and its allocation is freed as exited: its process ran and
    stopped, the failure being the host's input's, not a stop by the server. One
    whose input was unavailable at the start is freed as refused, as any start
    the agent refused."""
    var r = _new()
    var job = _running(r, "job-a", Optional[RetryPolicy]())
    var ended = r.jobs.end_job(
        job.id,
        JobEnd.input_failed(
            Optional[Int32](1), String("input-unreadable"), Output()
        ),
    )
    assert_equal(ended.state, JobState.Failed)
    assert_true(ended.result.value().reason == ResultReason.InputFailed)
    _same(reason_of(ended), EndReason.Exited, "input failed")
    var other = _on_h1(r, "job-b", Optional[RetryPolicy]())
    var refused = r.jobs.end_job(
        other.id,
        JobEnd.refused(
            StartFailure.InputUnavailable, String("input-unavailable")
        ),
    )
    assert_equal(
        refused.state, JobState.failed_to_start(StartFailure.InputUnavailable)
    )
    _same(reason_of(refused), EndReason.Refused, "input unavailable")


def test_a_confirmation_frees_only_a_job_that_ended_or_was_cancelled() raises:
    """A confirmation does not free the allocation of a job still meant to run
    (it is not ended and no cancel was asked for), and writes nothing; a
    provider's absence frees whatever the job's state; a job whose row was
    swept frees as exited. Catches a free on the host merely not listing a job
    that should be running."""
    var r = _new()
    var running = _on_h1(r, "job-running", Optional[RetryPolicy]())
    var before = r.store[].commit_stats().txns
    var refused = False
    try:
        _ = free_allocation(r.jobs, running.id, Freed.HostConfirmed)
    except e:
        refused = e.is_not_releasable()
    assert_true(refused)
    assert_equal(r.store[].commit_stats().txns, before)
    var absent = free_allocation(r.jobs, running.id, Freed.ProviderAbsent)
    assert_equal(absent.step, AllocationStep.Freed)
    assert_true(absent.end_reason.value() == EndReason.HostAbsent)

    var swept = _on_h1(r, "job-swept", Optional[RetryPolicy]())
    _ = r.jobs.end_job(swept.id, JobEnd.lost())
    r.delete_raw(keys.job(swept.id))
    var freed = free_allocation(r.jobs, swept.id, Freed.HostConfirmed)
    assert_equal(freed.step, AllocationStep.Freed)
    assert_true(freed.end_reason.value() == EndReason.Exited)


def test_a_confirmation_frees_a_cancelled_job_and_the_first_reason_stands() raises:
    """A confirmation frees the allocation of a job whose cancel was asked for
    with the cancel's reason, an operator's retirement frees as the provider's
    absence does, and an allocation already freed is returned as it is: the
    first reason stands."""
    var r = _new()
    var asked = _on_h1(r, "job-asked", Optional[RetryPolicy]())
    _ = r.jobs.request_cancel(asked.id)
    var freed = free_allocation(r.jobs, asked.id, Freed.HostConfirmed)
    assert_equal(freed.step, AllocationStep.Freed)
    assert_true(freed.end_reason.value() == EndReason.Cancelled)
    var again = free_allocation(r.jobs, asked.id, Freed.ProviderAbsent)
    assert_true(again == freed)

    var retired = _on_h1(r, "job-retired", Optional[RetryPolicy]())
    var gone = free_allocation(r.jobs, retired.id, Freed.Retired)
    assert_true(gone.end_reason.value() == EndReason.HostAbsent)


def test_lose_on_absent_ends_only_a_job_that_has_not_ended() raises:
    """A job that has not ended becomes lost and its allocation is freed in one
    commit, whatever its cancel intent; a job that ended, one queued again whose
    previous attempt the allocation held, and one whose row is gone keep what
    they have and only the allocation is freed. Catches an ended job's end
    replaced and an allocation left booked."""
    var r = _new()
    var live = _running(r, "job-live", Optional[RetryPolicy]())
    var asked = _running(r, "job-asked", Optional[RetryPolicy]())
    _ = r.jobs.request_cancel(asked.id)
    var lost = lose_on_absent(r.jobs, live.id)
    assert_equal(lost.value().state, JobState.Lost)
    assert_true(lose_on_absent(r.jobs, asked.id).value().cancel_requested)
    assert_equal(_reread(r, asked.id).state, JobState.Lost)
    assert_equal(
        r.jobs.get_allocation(asked.id).value().step, AllocationStep.Freed
    )

    var done = _running(r, "job-done", Optional[RetryPolicy]())
    _ = r.jobs.end_job(done.id, _exited(0))
    assert_true(lose_on_absent(r.jobs, done.id) is None)
    assert_equal(_reread(r, done.id).state, JobState.Succeeded)
    assert_equal(
        r.jobs.get_allocation(done.id).value().step, AllocationStep.Freed
    )

    var retried = _running(r, "job-retried", Optional[RetryPolicy]())
    _ = r.jobs.retry_txn(
        retried.id,
        AttemptRecord.of_end(JobEnd.lost()),
        r.jobs.now(),
    )
    assert_true(lose_on_absent(r.jobs, retried.id) is None)
    assert_equal(_reread(r, retried.id).state, JobState.Queued)

    var swept = _running(r, "job-swept", Optional[RetryPolicy]())
    _ = r.jobs.end_job(swept.id, JobEnd.lost())
    r.delete_raw(keys.job(swept.id))
    assert_true(lose_on_absent(r.jobs, swept.id) is None)
    assert_equal(
        r.jobs.get_allocation(swept.id).value().step, AllocationStep.Freed
    )


def test_a_retried_attempt_frees_for_the_cause_that_ended_it() raises:
    """The allocation of a job queued again is freed for what ended its last
    attempt: a lost host as the host's absence, a start that timed out as a
    start timeout, any other refused start as refused. Catches a retried
    attempt freed for a cause it did not end with."""
    var r = _new()
    var ends = List[JobEnd]()
    ends.append(JobEnd.lost())
    ends.append(JobEnd.failed_to_start(StartFailure.StartTimeout))
    ends.append(JobEnd.refused(StartFailure.AgentRefused, String("host-held")))
    var wanted = List[EndReason]()
    wanted.append(EndReason.HostAbsent)
    wanted.append(EndReason.StartTimeout)
    wanted.append(EndReason.Refused)
    for i in range(len(ends)):
        var job = _running(r, "job-" + String(i), Optional[RetryPolicy]())
        var queued = r.jobs.retry_txn(
            job.id, AttemptRecord.of_end(ends[i]), r.jobs.now()
        )
        assert_equal(queued.state, JobState.Queued)
        _same(reason_of(queued), wanted[i], "retried " + String(i))


def test_lose_on_absent_leaves_the_end_another_writer_made_first() raises:
    """A job another writer ended between the read and the commit is not lost
    over its end: the commit finds the row changed and the call raises `stale`,
    and the job keeps the end the other writer gave it. Catches an end
    replaced by a loss."""
    var r = _new()
    var job = _running(r, "job-raced", Optional[RetryPolicy]())
    r.store[].before_next(Hook.end_job(job.id, _exited(0)))
    var stale = False
    try:
        _ = lose_on_absent(r.jobs, job.id)
    except e:
        stale = e.is_stale()
    assert_true(stale, "the commit over a changed row was not refused")
    assert_equal(_reread(r, job.id).state, JobState.Succeeded)


def test_a_cause_of_a_free_writes_its_name() raises:
    """Each cause of a free is written as its name, the text a failed
    assertion shows."""
    assert_equal(String(Freed.HostConfirmed), "HostConfirmed")
    assert_equal(String(Freed.ProviderAbsent), "ProviderAbsent")
    assert_equal(String(Freed.Retired), "Retired")


def main() raises:
    test_a_confirmation_frees_with_the_reason_of_the_jobs_end()
    test_a_host_memory_end_frees_its_allocation_for_memory()
    test_an_attempt_run_again_for_memory_frees_for_memory()
    test_an_input_failure_frees_as_exited_and_an_unavailable_input_as_refused()
    test_a_confirmation_frees_only_a_job_that_ended_or_was_cancelled()
    test_a_confirmation_frees_a_cancelled_job_and_the_first_reason_stands()
    test_lose_on_absent_ends_only_a_job_that_has_not_ended()
    test_a_retried_attempt_frees_for_the_cause_that_ended_it()
    test_lose_on_absent_leaves_the_end_another_writer_made_first()
    test_a_cause_of_a_free_writes_its_name()
    print("test_alloc: PASS")
