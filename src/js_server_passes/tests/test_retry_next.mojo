# =============================================================================
# test_retry_next.mojo: how an attempt that ended is classed for the retry
# decision (`attempt_end`), what follows it under the job's policy (`next`),
# and which starts the host refused for its own cause (`host_refused`).
#
# The port of the `attempt_end_*`, `next_*` tests of crates/js-lease-server/
# src/job_retry_tests.rs and of `only_a_start_the_host_refused_for_its_own_
# cause_counts` of host_starts_tests.rs.
#
# Differences from the Rust tests: the job tables are a `js_jobs_suite` rig
# (its fake store on a manual clock), jobs are placed on `h1` booking 1 GiB,
# and a `Duration` is nanoseconds.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import (
    Booked,
    JobEnd,
    JobId,
    JobRecord,
    JobSpec,
    JobState,
    Needs,
    Output,
    StartFailure,
)
from js_jobs_suite.fixtures import full_spec, host
from js_jobs_suite.harness import Rig, rig
from js_state import Flaw
from js_state_conformance import FakeBackend
from js_types import AttemptEnd, Resources, RetryPolicy, decide

from js_server_passes.retry import Next, attempt_end, host_refused, next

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


def _refused(failure: StartFailure, detail: String) -> JobEnd:
    """A refusal of the start for `failure` with the agent's `detail`."""
    return JobEnd.refused(failure, detail)


def _refused_with(code: String) -> AttemptEnd:
    """An agent's refusal with `code`."""
    return AttemptEnd.AgentRefused(code)


def _out() -> Output:
    return Output()


def test_attempt_end_classes_every_end() raises:
    """Every end of a job is classed as the retry decision's table has it: an
    exit by its code, each stop by its cause, a lost host, and each start
    failure by its kind. Catches an end read as another, which retries what
    must not or the reverse."""
    assert_equal(attempt_end(_exited(0)), AttemptEnd.Succeeded())
    assert_equal(attempt_end(_exited(1)), AttemptEnd.Exited())
    assert_equal(attempt_end(_exited(-9)), AttemptEnd.Exited())
    assert_equal(
        attempt_end(JobEnd.wall_limit(Optional[Int32](0), _out())),
        AttemptEnd.WallLimit(),
    )
    assert_equal(
        attempt_end(JobEnd.memory(Optional[Int32](), _out())),
        AttemptEnd.Memory(),
    )
    assert_equal(
        attempt_end(JobEnd.host_memory(Optional[Int32](137), _out())),
        AttemptEnd.HostMemory(),
    )
    assert_equal(
        attempt_end(
            JobEnd.input_failed(Optional[Int32](3), String("io"), _out())
        ),
        AttemptEnd.InputFailed(),
    )
    assert_equal(
        attempt_end(JobEnd.cancelled(Optional[Int32](), _out())),
        AttemptEnd.Cancelled(),
    )
    assert_equal(attempt_end(JobEnd.lost()), AttemptEnd.HostLost())
    assert_equal(attempt_end(JobEnd.host_silent()), AttemptEnd.HostLost())
    assert_equal(
        attempt_end(JobEnd.failed_to_start(StartFailure.NoCapacity)),
        AttemptEnd.NoCapacity(),
    )
    assert_equal(
        attempt_end(JobEnd.failed_to_start(StartFailure.StartTimeout)),
        AttemptEnd.StartTimeout(),
    )
    assert_equal(
        attempt_end(JobEnd.failed_to_start(StartFailure.ExclusiveNotReady)),
        AttemptEnd.ExclusiveNotReady(),
    )
    assert_equal(
        attempt_end(JobEnd.failed_to_start(StartFailure.InputUnavailable)),
        AttemptEnd.InputUnavailable(),
    )
    assert_equal(
        attempt_end(JobEnd.failed_to_start(StartFailure.AgentRefused)),
        _refused_with(""),
    )


def _classes(detail: String, expected: AttemptEnd) raises:
    """A refusal of an agent with `detail` is classed as `expected`."""
    assert_equal(
        attempt_end(_refused(StartFailure.AgentRefused, detail)), expected
    )


def test_attempt_end_reads_a_refusal_by_its_code() raises:
    """A refusal is classed by the agent's code, the part of its detail before
    the first colon: a plain code as it is, a requeue-bound detail naming hosts
    by its code, a provider's refusal by its code whatever reason follows it (a
    reason with colons of its own included), a detail with no code as the
    empty code, and the other failures of a refusal by their kind whatever the
    detail. Catches a code read with its host list or its reason, which no
    table names."""
    _classes("invalid-job", _refused_with("invalid-job"))
    _classes("host-held: h1, h2", _refused_with("host-held"))
    _classes("no-capacity: h1", _refused_with("no-capacity"))
    _classes(
        "provider-refused: tree list not supported: missing_sidecar",
        _refused_with("provider-refused"),
    )
    _classes(": h1", _refused_with(""))
    _classes("", _refused_with(""))
    assert_equal(
        attempt_end(
            _refused(StartFailure.InputUnavailable, "input-unavailable")
        ),
        AttemptEnd.InputUnavailable(),
    )
    assert_equal(
        attempt_end(_refused(StartFailure.NoCapacity, "no-capacity: h1")),
        AttemptEnd.NoCapacity(),
    )
    assert_equal(
        attempt_end(_refused(StartFailure.StartTimeout, "x")),
        AttemptEnd.StartTimeout(),
    )
    assert_equal(
        attempt_end(_refused(StartFailure.ExclusiveNotReady, "x")),
        AttemptEnd.ExclusiveNotReady(),
    )


def test_next_retries_with_the_wait_decide_gives() raises:
    """A placed job with a policy of three attempts and a lost host has the wait
    `decide` gives for its first attempt. Catches a wait computed from the
    wrong attempt, id or end."""
    var r = _new()
    var job = _on_h1(r, "job-a", Optional[RetryPolicy](_policy(3)))
    var decision = decide(_policy(3), AttemptEnd.HostLost(), 1, job.id)
    assert_true(decision.is_retry())
    assert_equal(next(job, JobEnd.lost()), Next.retry(decision.wait_ns))
    assert_true(decision.wait_ns >= 10_000_000_000)


def test_next_retries_a_placed_starting_and_running_job() raises:
    """The three live states retry alike. Catches a state left out of the live
    set."""
    var r = _new()
    var job = _on_h1(r, "job-live", Optional[RetryPolicy](_policy(2)))
    var end = JobEnd.failed_to_start(StartFailure.StartTimeout)
    var decision = decide(_policy(2), AttemptEnd.StartTimeout(), 1, job.id)
    assert_true(decision.is_retry())
    var want = Next.retry(decision.wait_ns)
    assert_equal(job.state, JobState.Placed)
    assert_equal(next(job, end), want)
    var starting = r.jobs.transition(
        job.id, JobState.Placed, JobState.Starting
    )
    assert_equal(next(starting, end), want)
    var running = r.jobs.transition(
        job.id, JobState.Starting, JobState.Running
    )
    assert_equal(next(running, end), want)


def test_next_requeues_a_job_with_no_policy_at_once() raises:
    """A job with no policy is requeued at once (no wait) on a lost host and on
    each start failure of the host's cause, and ends, with no attempts counted
    as run out, on an end that never retries. Catches a job with no policy
    ended on a farm fault, a requeue that waits, and a job's own failure
    requeued."""
    var r = _new()
    var job = _on_h1(r, "job-none", Optional[RetryPolicy]())
    var at_once = Next.retry(0)
    assert_equal(next(job, JobEnd.lost()), at_once)
    assert_equal(
        next(job, JobEnd.failed_to_start(StartFailure.StartTimeout)), at_once
    )
    assert_equal(
        next(job, JobEnd.failed_to_start(StartFailure.InputUnavailable)),
        at_once,
    )
    assert_equal(
        next(job, _refused(StartFailure.AgentRefused, "host-held: h1, h2")),
        at_once,
    )
    var ended = Next.end(False)
    assert_equal(next(job, _exited(1)), ended)
    assert_equal(
        next(job, JobEnd.failed_to_start(StartFailure.NoCapacity)), ended
    )
    assert_equal(
        next(job, JobEnd.failed_to_start(StartFailure.ExclusiveNotReady)),
        ended,
    )
    assert_equal(
        next(job, _refused(StartFailure.AgentRefused, "invalid-job")), ended
    )


def test_next_ends_a_job_whose_cancel_was_asked_for() raises:
    """A cancel asked for beats a retry, and the end is no exhaustion. Catches
    a cancelled job queued again."""
    var r = _new()
    var job = _running(r, "job-cancel", Optional[RetryPolicy](_policy(3)))
    var asked = r.jobs.request_cancel(job.id)
    assert_true(asked.cancel_requested)
    assert_equal(asked.state, JobState.Running)
    assert_equal(next(asked, JobEnd.lost()), Next.end(False))


def test_next_ends_a_job_that_is_not_live() raises:
    """A job that is queued, or already ended (a late report of an attempt that
    was retried or ended), ends with no exhaustion. Catches a late report
    queuing a second attempt."""
    var r = _new()
    var id = r.queue_spec("job-queued", _spec(Optional[RetryPolicy](_policy(3))))
    var queued = _reread(r, id)
    assert_equal(queued.state, JobState.Queued)
    assert_equal(next(queued, JobEnd.lost()), Next.end(False))

    var job = _running(r, "job-over", Optional[RetryPolicy](_policy(3)))
    var over = r.jobs.end_job(job.id, _exited(1))
    assert_true(over.state.is_ended())
    assert_equal(next(over, JobEnd.lost()), Next.end(False))


def test_next_ends_the_last_attempt_as_exhausted() raises:
    """The last attempt of a retrying end ends the job and says its attempts ran
    out: a policy of one attempt and of none. Catches the end of a retrying end
    left uncounted, or an attempt over the limit retried."""
    var r = _new()
    var one = _on_h1(r, "job-one", Optional[RetryPolicy](_policy(1)))
    assert_equal(next(one, JobEnd.lost()), Next.end(True))
    var zero = _on_h1(r, "job-zero", Optional[RetryPolicy](_policy(0)))
    assert_equal(next(zero, JobEnd.lost()), Next.end(True))


def test_next_ends_an_end_that_never_retries() raises:
    """An end that never retries ends the job with attempts left and is not
    exhaustion, and a refusal naming the job's own fault does not retry
    either, with or without text after its code (a provider's reason). Catches
    an exit or a job's fault counted as attempts run out, and a provider's
    refusal retried for the reason after it."""
    var r = _new()
    var job = _on_h1(r, "job-never", Optional[RetryPolicy](_policy(5)))
    var ended = Next.end(False)
    assert_equal(next(job, _exited(1)), ended)
    assert_equal(next(job, _exited(0)), ended)
    assert_equal(
        next(job, JobEnd.failed_to_start(StartFailure.NoCapacity)), ended
    )
    assert_equal(
        next(job, JobEnd.failed_to_start(StartFailure.ExclusiveNotReady)),
        ended,
    )
    assert_equal(
        next(job, _refused(StartFailure.AgentRefused, "invalid-job")), ended
    )
    assert_equal(
        next(job, _refused(StartFailure.AgentRefused, "invalid-job: why")),
        ended,
    )
    assert_equal(
        next(job, _refused(StartFailure.AgentRefused, "provider-refused")),
        ended,
    )
    assert_equal(
        next(
            job,
            _refused(
                StartFailure.AgentRefused,
                "provider-refused: tree list not supported: missing_sidecar",
            ),
        ),
        ended,
    )


def _retries(job: JobRecord, end: JobEnd) raises:
    """`next` retries `job` when it ends as `end`."""
    assert_true(next(job, end).is_retry)


def test_next_retries_a_refusal_of_the_hosts_cause() raises:
    """Refusals of the host's cause retry, with a code this server does not
    know, with none, with hosts named after the code and with a provider's
    reason after `provider-failed`, and an input that could not be read does
    too. Catches a code read whole so a requeue-bound refusal, or a provider's
    state with its reason, never retries."""
    var r = _new()
    var job = _on_h1(r, "job-host", Optional[RetryPolicy](_policy(5)))
    _retries(
        job,
        _refused(
            StartFailure.AgentRefused,
            "provider-failed: tree list not supported: missing_sidecar",
        ),
    )
    _retries(job, _refused(StartFailure.AgentRefused, "image-pull-failed"))
    _retries(job, _refused(StartFailure.AgentRefused, "host-held: h1, h2"))
    _retries(job, _refused(StartFailure.AgentRefused, ""))
    _retries(
        job, _refused(StartFailure.InputUnavailable, "input-unavailable")
    )
    _retries(job, JobEnd.failed_to_start(StartFailure.AgentRefused))
    _retries(job, JobEnd.failed_to_start(StartFailure.InputUnavailable))


def _host_memory_end() -> JobEnd:
    """The kernel's end of an attempt for its host's memory, exit status 137."""
    return JobEnd.host_memory(Optional[Int32](137), Output())


def test_next_retries_a_host_memory_end_at_once_whatever_the_policy() raises:
    """A host-memory end of a placed, starting or running job is retried at
    once whatever its policy: none, one of a single attempt, one with attempts
    left, and one whose attempts this end would have run out; and it ends, not
    counted as exhaustion, for a job whose cancel was asked for and for one
    that is queued or ended (a late report). Catches a host-memory end that
    needs a policy or waits a backoff, and one that skips the gates every retry
    keeps."""
    var r = _new()
    var at_once = Next.retry(0)
    var policies = List[Optional[RetryPolicy]]()
    policies.append(Optional[RetryPolicy]())
    policies.append(Optional[RetryPolicy](_policy(1)))
    policies.append(Optional[RetryPolicy](_policy(0)))
    policies.append(Optional[RetryPolicy](_policy(5)))
    for i in range(len(policies)):
        var job = _on_h1(r, "hm-" + String(i), policies[i].copy())
        assert_equal(next(job, _host_memory_end()), at_once)
        var starting = r.jobs.transition(
            job.id, JobState.Placed, JobState.Starting
        )
        assert_equal(next(starting, _host_memory_end()), at_once)
        var running = r.jobs.transition(
            job.id, JobState.Starting, JobState.Running
        )
        assert_equal(next(running, _host_memory_end()), at_once)
    var job = _running(r, "hm-cancel", Optional[RetryPolicy]())
    var asked = r.jobs.request_cancel(job.id)
    var ended = Next.end(False)
    assert_equal(next(asked, _host_memory_end()), ended)
    var over = _running(r, "hm-over", Optional[RetryPolicy]())
    var done = r.jobs.end_job(over.id, _exited(1))
    assert_equal(next(done, _host_memory_end()), ended)
    var id = r.queue_spec("hm-queued", _spec(Optional[RetryPolicy]()))
    assert_equal(next(_reread(r, id), _host_memory_end()), ended)


def test_only_a_start_the_host_refused_for_its_own_cause_counts() raises:
    """A refusal counts against its host when it is the host's cause: a
    refusal with no code or with a code the server does not know is the host's;
    a refusal for the job's own fault, a start refused for capacity, the
    refusals that send a job back to the queue by design (as the agent lists
    them, and as the end of a job they sent back too often names them) and an
    end of a job that ran are not. Catches a refusal counted against its host
    that is not the host's, and one of the host's not counted."""
    var job = JobId.parse("job-1")
    assert_true(
        host_refused(JobEnd.failed_to_start(StartFailure.AgentRefused), job)
    )
    var host_causes = List[String]()
    host_causes.append("vm-unavailable")
    host_causes.append(
        String("start-failed: the host path /srv/a (root put): ")
        + "No such file or directory"
    )
    host_causes.append(
        String("input-unavailable: the host path /srv/a (root put): ")
        + "No such file or directory"
    )
    for i in range(len(host_causes)):
        assert_true(
            host_refused(
                _refused(StartFailure.AgentRefused, host_causes[i]), job
            ),
            host_causes[i],
        )
    assert_false(
        host_refused(JobEnd.failed_to_start(StartFailure.NoCapacity), job)
    )
    var not_host = List[String]()
    not_host.append("invalid-job: the job names no program")
    not_host.append("host-held")
    not_host.append("no-capacity")
    not_host.append("no-capacity: host-a, host-b")
    not_host.append("bundle-pending")
    not_host.append("input-unavailable: provider-wait")
    not_host.append("input-unavailable: provider-wait: host-a")
    for i in range(len(not_host)):
        assert_false(
            host_refused(_refused(StartFailure.AgentRefused, not_host[i]), job),
            not_host[i],
        )
    assert_false(host_refused(JobEnd.lost(), job))
    # The bare provider code, and `input-unavailable` with other text after
    # it, is an input that is not there, which is the host's.
    assert_true(
        host_refused(
            _refused(StartFailure.AgentRefused, "input-unavailable"), job
        )
    )
    assert_true(
        host_refused(
            _refused(StartFailure.AgentRefused, "input-unavailable: gone"), job
        )
    )


def test_a_decision_writes_as_its_two_shapes() raises:
    """A retry writes `Retry { wait_ns: <n> }` and an end `End { exhausted:
    <bool> }`, the texts a failed assertion shows."""
    assert_equal(String(Next.retry(250)), "Retry { wait_ns: 250 }")
    assert_equal(String(Next.end(True)), "End { exhausted: True }")
    assert_equal(String(Next.end(False)), "End { exhausted: False }")


def main() raises:
    test_attempt_end_classes_every_end()
    test_attempt_end_reads_a_refusal_by_its_code()
    test_next_retries_with_the_wait_decide_gives()
    test_next_retries_a_placed_starting_and_running_job()
    test_next_requeues_a_job_with_no_policy_at_once()
    test_next_ends_a_job_whose_cancel_was_asked_for()
    test_next_ends_a_job_that_is_not_live()
    test_next_ends_the_last_attempt_as_exhausted()
    test_next_ends_an_end_that_never_retries()
    test_next_retries_a_refusal_of_the_hosts_cause()
    test_next_retries_a_host_memory_end_at_once_whatever_the_policy()
    test_only_a_start_the_host_refused_for_its_own_cause_counts()
    test_a_decision_writes_as_its_two_shapes()
    print("test_retry_next: PASS")
