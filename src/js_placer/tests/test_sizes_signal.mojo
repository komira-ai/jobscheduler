# =============================================================================
# test_sizes_signal.mojo: the CPU time a freed job's result reports, handed by the pass (`learn_freed`) to the scheduler's plausibility check of its host's load readings.
#
# Covers js_placer/placer_sizes.mojo (`learn_freed`) and placer_passes.mojo; the port of crates/js-sched-placer/src/sizes_signal_tests.rs.
#
# Differences from Rust:
#
#   - The clock is a `ManualClock` the placer holds a copy of; where Rust sets it to a time, the test advances it by the difference (`_set_ms`).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_jobs import ClientName, EndReason, JobId, JobState, NewJob
from js_placer.engine import Settings
from js_placer.placer import SchedPlacer
from js_placer.testing import Tables, host
from js_placer.testing_placer import GIB, pass_of
from js_placer.testing_sizes import MODULE_COLD, exited, needs, of_class
from js_types import Resources, Shape, TextMap
from js_types.sched.usage import NodeLoad

comptime SEC: UInt64 = 1_000_000_000


def _set_ms(clock: ManualClock, mut now_ms: UInt64, to_ms: UInt64):
    """Moves `clock` from `now_ms` to `to_ms`."""
    clock.advance_ns((to_ms - now_ms) * 1_000_000)
    now_ms = to_ms


def _stuck(seq: UInt64) -> NodeLoad:
    """Reading `seq` of a host whose CPU counter is stuck at 0."""
    var load = NodeLoad.default()
    load.seq = seq
    load.mono_usec = seq * 5_000_000
    return load^


# Behaviour: a pass hands the CPU time of a job freed since the last pass to the scheduler: a
# job placed after the host's first reading ends with 60 core-seconds, the next pass frees it,
# and a reading whose counter did not move then marks the host's signal implausible, so the
# host is charged by its jobs' bookings. Catches the freed job's CPU time not handed over,
# which leaves a stuck counter believed.
def test_a_pass_hands_a_freed_jobs_cpu_time_to_the_plausibility_check() raises:
    var tables = Tables()
    var clock = ManualClock()
    var settings = Settings()
    settings.cold = MODULE_COLD
    var placer = SchedPlacer[ManualClock](settings^, clock.copy())
    var caps = TextMap()
    _ = caps.insert("arch", "x86_64")
    var shape = Shape.new(Resources.new(32_000, 16 * GIB, 0, Optional[String]()), caps^)
    placer.host_up(host("a"), shape^)
    var now_ms: UInt64 = 0
    _set_ms(clock, now_ms, 1_000)
    placer.heard(host("a"), Optional[NodeLoad](_stuck(1)))

    _set_ms(clock, now_ms, 2_000)
    var id = JobId.parse("busy")
    var new = NewJob(
        id=Optional[JobId](id.copy()),
        spec=of_class("busy", needs(4_000, GIB)),
        priority=0,
        client=Optional[ClientName](),
    )
    _ = tables.jobs.insert_queued(new)
    var placed = pass_of(placer, tables)
    assert_equal(len(placed), 1)
    assert_true(placed[0] == id)
    _ = tables.jobs.transition(id, JobState.Placed, JobState.Starting)
    _ = tables.jobs.transition(id, JobState.Starting, JobState.Running)
    var end = exited(0, GIB, 60 * SEC)
    _ = tables.jobs.end_and_free(id, end^, EndReason.Exited)

    _set_ms(clock, now_ms, 3_000)
    assert_equal(len(pass_of(placer, tables)), 0)
    assert_false(placer.load_of("a").value().implausible_lease_cpu)
    _set_ms(clock, now_ms, 6_000)
    placer.heard(host("a"), Optional[NodeLoad](_stuck(2)))
    var found = placer.load_of("a")
    ref view = found.value()
    assert_true(view.implausible_lease_cpu)
    assert_true(view.fallback)


def main() raises:
    test_a_pass_hands_a_freed_jobs_cpu_time_to_the_plausibility_check()
    print("test_sizes_signal: PASS")
