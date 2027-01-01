# =============================================================================
# testing_loss.mojo: the jobs, hosts and readings the tests of the ways a job
# becomes lost share (`loss`, `loss_more`).
#
# The port of the helpers of crates/js-lease-server/src/job_loss_tests.rs and
# job_loss_brake_tests.rs: `at`, `at_default`, `at_under`, `states`, `hello`,
# `hello_with`, `lost_of`, `farm` and `once`.
#
# Differences from the Rust code:
# - A `Duration` is a number of nanoseconds.
# - `states` is `expect_states`, which asserts the three things it reads.
# - A job's retry policy of one attempt is `policy(1)` of testing.mojo.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import (
    AllocationStep,
    EndReason,
    JobId,
    JobSpec,
    JobState,
    JobStore,
    NodeHello,
    RandomIds,
)
from js_jobs._ordered import OrderedMap
from js_state import Store
from js_types import HostId, RetryPolicy
from js_wire import Phase

from .testing import Tables, booked_share, placed, policy, run, spec


comptime LIMIT_NS: UInt64 = 600_000_000_000
"""The silence limit of the tests of the third way: ten minutes."""


def at_under(
    r: Tables,
    text: String,
    on: String,
    state: JobState,
    retry: Optional[RetryPolicy],
) raises -> JobId:
    """The job `text` with the retry policy `retry`, placed on `on`, then moved
    to `state` (placed, starting or running)."""
    var made = placed(r.jobs, text, on, spec(retry), booked_share())
    var id = made[0].id.copy()
    if state != JobState.Placed:
        _ = r.jobs.transition(id, JobState.Placed, JobState.Starting)
    if state == JobState.Running:
        _ = r.jobs.transition(id, JobState.Starting, JobState.Running)
    return id^


def at(r: Tables, text: String, on: String, state: JobState) raises -> JobId:
    """The job `text` placed on `on`, then moved to `state`, under a retry
    policy of one attempt: the opt-out of the farm's default requeue, so the
    loss of the job ends it, which is what the tests of the ways a job becomes
    lost are about."""
    return at_under(r, text, on, state, Optional[RetryPolicy](policy(1)))


def at_default(
    r: Tables, text: String, on: String, state: JobState
) raises -> JobId:
    """`at` for a job with no retry policy, which the farm requeues when it
    loses it."""
    return at_under(r, text, on, state, Optional[RetryPolicy]())


def once() raises -> JobSpec:
    """The spec of the brake tests' jobs: a retry policy of one attempt."""
    return spec(Optional[RetryPolicy](policy(1)))


def expect_states[
    S: Store
](
    jobs: JobStore[S, RandomIds],
    id: JobId,
    state: JobState,
    step: AllocationStep,
    reason: Optional[EndReason],
    what: String,
) raises:
    """The job `id` is in `state` (lost when its row is gone) with its
    allocation at `step`, freed for `reason`."""
    var allocation = jobs.get_allocation(id).value().copy()
    var job = jobs.get_job(id)
    var found = JobState.Lost
    if job:
        found = job.value().state
    assert_true(found == state, what + ": state of " + String(id.as_str()))
    assert_true(allocation.step == step, what + ": step of " + String(id.as_str()))
    assert_equal(
        Bool(allocation.end_reason), Bool(reason), what + ": reason presence"
    )
    if reason:
        assert_true(
            allocation.end_reason.value() == reason.value(),
            what + ": reason of " + String(id.as_str()),
        )


def node_hello(limit_ms: Optional[UInt64]) -> NodeHello:
    """What a hello of a host in the pool `pool-a` announces, carrying the
    silence limit `limit_ms`."""
    return NodeHello(
        session=None,
        pool=String("pool-a"),
        claim=None,
        shape=None,
        labels=OrderedMap[String, String](),
        phase=Phase.Serving,
        agent_process=None,
        agent_version=None,
        swap_bytes=None,
        agent_start_secs=None,
        silence_limit_ms=limit_ms.copy(),
    )


def hello_with[
    S: Store
](
    jobs: JobStore[S, RandomIds], name: String, limit_ms: Optional[UInt64]
) raises -> UInt64:
    """Writes the row of `name`'s hello, heard now, carrying the silence limit
    `limit_ms`, and answers its epoch."""
    return jobs.hello_node(HostId.new(name), node_hello(limit_ms)).record.epoch


def hello[
    S: Store
](jobs: JobStore[S, RandomIds], name: String) raises -> UInt64:
    """Writes the row of `name`'s hello, heard now, carrying the silence limit
    `LIMIT_NS` (the hello of an agent that reports `silence-bound`), and
    answers its epoch."""
    return hello_with(jobs, name, Optional[UInt64](LIMIT_NS // 1_000_000))
