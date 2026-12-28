# =============================================================================
# test_store_ending.mojo: a tick that deletes freed allocations says how many.
#
# The port of the test module of crates/js-jobs/src/store/ending.rs
# (`a_tick_that_collects_allocations_says_how_many`).
#
# Differences from the Rust code: the log is a capturing `LogSink` read with
# `lines()` (the line is `INFO <message> collected=<n>`), not a tracing
# subscriber over a shared buffer.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from clock import ManualClock

from js_state import Fake, Flaw
from js_types import HostId, JobId

from js_jobs.store.job_store import JobStore
from js_jobs.store.jobs import NewJob
from js_jobs._log import LogSink
from js_jobs.codec.fixtures import full_spec
from js_jobs.ids import RandomIds
from js_jobs.record import Booked
from js_jobs.result import Retention
from js_jobs.states import EndReason

comptime _SEC: UInt64 = 1_000_000_000


def test_a_tick_that_collects_allocations_says_how_many() raises:
    """The tick that deletes a freed allocation logs how many it deleted.
    Catches a collection that deletes rows without a word."""
    var sink = LogSink.capturing()
    var clock = ManualClock()
    var window = Retention.new(60 * _SEC)
    var jobs = (
        JobStore[Fake, RandomIds]
        .new(ArcPointer[Fake](Fake.with_flaw(clock, Flaw.NONE)), RandomIds())
        .with_allocation_retention(window)
        .with_log(sink)
    )
    var id = JobId.parse("logged")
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
    _ = jobs.free(id, EndReason.Exited)
    clock.advance_ns(window.window_ns())
    var ticked = jobs.tick()
    assert_equal(len(ticked), 0)
    assert_true(not jobs.get_allocation(id))
    var said = String()
    var lines = sink.lines()
    for i in range(len(lines)):
        said += lines[i] + "\n"
    assert_true("freed allocations past their retention deleted" in said, said)
    assert_true("collected=1" in said, said)


def main() raises:
    test_a_tick_that_collects_allocations_says_how_many()
    print("test_store_ending: PASS")
