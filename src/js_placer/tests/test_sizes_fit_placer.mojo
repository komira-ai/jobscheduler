# =============================================================================
# test_sizes_fit_placer.mojo: the telemetry of a `SchedPlacer` carries the fit and the checks of the runs its history took freed while serving.
#
# Covers js_placer/placer.mojo (`telemetry`) and sizes_observe_on.mojo (`freed_run`); the port of the one test of crates/js-sched-placer/src/sizes_fit_tests.rs that builds a `SchedPlacer`. The others of that file are in test_sizes_fit.mojo.
#
# Differences from Rust:
#
#   - The helpers (`_series_run`, `_wall_us`, `_k_of`, `_held`) are copies of those of test_sizes_fit.mojo, whose header explains the `tweak` argument; here none is needed.
#   - `placer.engine().sizes().freed_run(job, bk)` is `freed_run` over the engine's sizes under the engine guard, which the test releases.
# =============================================================================

from std.testing import assert_equal

from clock import ManualClock
from js_jobs import Booked, JobEnd, JobRecord
from js_placer import Curves, RatioHistogram
from js_placer.engine import Settings
from js_placer.placer import SchedPlacer
from js_placer.sizes_observe_on import freed_run
from js_placer.testing import Tables
from js_placer.testing_sizes import GIB, booked, needs, of_class, output, ran
from js_types import CpuSeries, MemorySeries

comptime CPU_US: UInt64 = 10_000_000


def _bk() -> Booked:
    """What every run of this module booked: two cores and 4 GiB."""
    return booked(2000, 4 * GIB)


def _held(buckets: List[Int], sum_permille: UInt64) -> RatioHistogram:
    """A histogram holding one observation in each bucket of `buckets`, with `sum_permille`."""
    var histogram = RatioHistogram()
    for i in range(len(buckets)):
        histogram.counts[buckets[i]] += 1
    histogram.sum_permille = sum_permille
    return histogram^


def _wall_us(job: JobRecord) -> UInt64:
    """The wall time of `job`'s run as its record holds it, in microseconds."""
    var result = job.result.value().copy()
    var started = result.timing.started_at.value()
    return result.timing.ended_at.since(started) // 1000


def _k_of(job: JobRecord) -> UInt64:
    """The mean CPU over the booked two cores of a success of `job`, in thousandths."""
    return CPU_US * 1_000_000 // (_wall_us(job) * 2000)


def _points16(value: UInt16, count: Int) -> List[UInt16]:
    var points = List[UInt16]()
    for _ in range(count):
        points.append(value)
    return points^


def _points_mib(value: UInt32, count: Int) -> List[UInt32]:
    var points = List[UInt32]()
    for _ in range(count):
        points.append(value)
    return points^


# Behaviour: the placer's telemetry carries the fit and the checks of the runs its history took
# freed while serving: a run with a whole CPU series and a whole memory series freed into a
# placer under the shadow curves setting is one sample of the mean CPU over its booking, and
# one learned check each of the CPU and the memory. Catches a telemetry that leaves them out.
def test_the_placer_telemetry_carries_the_fit_and_the_checks_of_the_runs_freed() raises:
    var tables = Tables()
    var cpu_made = CpuSeries.new(1, _points16(16, 10), 10_000_000, False)
    var memory_made = MemorySeries.new(1, _points_mib(1024, 10), 10_000_000, False)
    var cpu = cpu_made.take()
    var memory = memory_made.take()
    var out = output(GIB, 10 * 16 * 62_500 * 1000)
    out.cpu_series = Optional[CpuSeries](cpu^)
    out.memory_series = Optional[MemorySeries](memory^)
    var job = ran(tables, "j", Optional[String](), of_class("j", needs(0, 0)), _bk(), JobEnd.exited(0, out^))
    var settings = Settings()
    settings.curves = Curves.Shadow
    var placer = SchedPlacer[ManualClock](settings^, ManualClock())
    assert_equal(placer.telemetry().fit.memory_kills, UInt64(0))
    var k = _k_of(job)
    var `guard` = placer.engine()
    freed_run(`guard`.cell[].engine.sizes, job.copy(), _bk())
    `guard`.release()
    var telemetry = placer.telemetry()
    var expected = _held([1], k)
    assert_equal(telemetry.fit.cpu_mean_over_booked.sum_permille, expected.sum_permille)
    for bucket in range(len(expected.counts)):
        assert_equal(telemetry.fit.cpu_mean_over_booked.counts[bucket], expected.counts[bucket], "bucket " + String(bucket))
    assert_equal(telemetry.checks.cpu.learned, UInt64(1))
    assert_equal(telemetry.checks.memory.learned, UInt64(1))


def main() raises:
    test_the_placer_telemetry_carries_the_fit_and_the_checks_of_the_runs_freed()
    print("test_sizes_fit_placer: PASS")
