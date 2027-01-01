# =============================================================================
# test_testing.mojo: the job tables, jobs and ends the tests of the passes
# share (`js_server_passes.testing`).
#
# New tests: Rust's `agent_api_job_rig.rs` helpers are held to what the rig's
# own users read (the image, the spec of a job, a placed job); here each helper
# the Mojo module gives is held to what the tests of the passes rely on.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import AllocationStep, JobEnd, JobId, JobState
from js_types import HostId, RetryPolicy

from js_server_passes.testing import (
    START_MS,
    booked,
    booked_share,
    exited,
    image,
    placed,
    policy,
    reread,
    run,
    secs,
    sized,
    spec,
    tables,
)


def test_tables_start_empty_on_a_clock_at_zero() raises:
    """A fresh rig holds no job and its clock is at zero; moving the clock
    moves the store's now."""
    var r = tables()
    assert_equal(len(r.jobs.live_allocations()), 0)
    var before = r.jobs.now()
    r.clock.advance_ns(secs(5))
    assert_true(r.jobs.now() > before)
    assert_equal(START_MS, UInt64(5_000_000))


def test_secs_image_and_bookings_are_what_the_rust_rig_gives() raises:
    """`secs` counts nanoseconds, the image is `team/app` by a digest of 64
    `a`, and a booking is 1500 millicores, the memory asked for and 2 GiB of
    disk."""
    assert_equal(secs(3), UInt64(3_000_000_000))
    assert_equal(image(), "team/app@sha256:" + "a" * 64)
    var share = booked_share()
    assert_equal(share.cpu_millis, UInt64(1500))
    assert_equal(share.memory_bytes, UInt64(1) << 30)
    assert_equal(share.disk_bytes, UInt64(2) << 30)
    var more = booked(UInt64(3) << 30)
    assert_equal(more.cpu_millis, UInt64(1500))
    assert_equal(more.memory_bytes, UInt64(3) << 30)
    assert_equal(more.disk_bytes, UInt64(2) << 30)
    assert_true(more.is_shape())


def test_a_policy_has_the_attempts_it_is_given_and_the_default_waits() raises:
    """A policy of `n` attempts has no backoff of its own."""
    var made = policy(4)
    assert_equal(made.max_attempts, UInt32(4))
    assert_true(made.initial_backoff_ns is None)
    assert_true(made.max_backoff_ns is None)


def test_a_spec_runs_one_command_for_ten_minutes_under_its_policy() raises:
    """A spec runs `run --fast` from the image for ten minutes, asks for 1500
    millicores and 1 GiB, declares no port and holds the policy it is given;
    `sized` asks for nothing."""
    var plain = spec(None)
    assert_equal(len(plain.command), 1)
    assert_equal(plain.command[0], "run")
    assert_equal(len(plain.args), 1)
    assert_equal(plain.args[0], "--fast")
    assert_equal(plain.wall_limit_secs, UInt64(600))
    assert_equal(len(plain.ports), 0)
    assert_true(plain.retry is None)
    assert_true(plain.needs.is_shape())
    assert_equal(plain.needs.resources().cpu_millis(), UInt64(1500))
    assert_equal(plain.needs.resources().memory_bytes(), UInt64(1) << 30)
    var retrying = spec(Optional[RetryPolicy](policy(3)))
    assert_equal(retrying.retry.value().max_attempts, UInt32(3))
    var history = sized(Optional[RetryPolicy](policy(2)))
    assert_true(history.needs.is_shape())
    assert_equal(history.needs.resources().cpu_millis(), UInt64(0))
    assert_equal(history.needs.resources().memory_bytes(), UInt64(0))
    assert_equal(history.retry.value().max_attempts, UInt32(2))


def test_a_placed_job_holds_its_allocation_and_runs_through_its_states() raises:
    """`placed` records the job and books it on its host; `run` moves it to
    running; `reread` reads what the store holds; `exited` is an exit with its
    code."""
    var r = tables()
    var made = placed(r.jobs, "job-a", "host-a", spec(None), booked_share())
    ref job = made[0]
    ref allocation = made[1]
    assert_equal(job.state, JobState.Placed)
    assert_true(allocation.host == HostId.new("host-a"))
    assert_equal(allocation.step, AllocationStep.Booked)
    assert_equal(allocation.booked.memory_bytes, UInt64(1) << 30)
    var id = JobId.parse("job-a")
    assert_true(job.id == id)
    var running = run(r.jobs, id)
    assert_equal(running.state, JobState.Running)
    assert_true(reread(r.jobs, id) == running)
    var end = exited(3)
    assert_equal(end.tag(), JobEnd.EXITED)
    assert_equal(end.exit_code().value(), 3)
    assert_false(end.tag() == JobEnd.LOST)


def main() raises:
    test_tables_start_empty_on_a_clock_at_zero()
    test_secs_image_and_bookings_are_what_the_rust_rig_gives()
    test_a_policy_has_the_attempts_it_is_given_and_the_default_waits()
    test_a_spec_runs_one_command_for_ten_minutes_under_its_policy()
    test_a_placed_job_holds_its_allocation_and_runs_through_its_states()
    print("test_testing: PASS")
