# =============================================================================
# test_sizes_burst.mojo: a burst of a class over six equal build-farm hosts: the class's runs average a few cores and burst to many over five seconds, and the burst is placed in one pass with no load reading.
#
# Covers js_placer/placer_sizes.mojo (`learn_ended`) and placer_passes.mojo (`place_jobs_with`); the port of crates/js-sched-placer/src/sizes_burst_tests.rs.
#
# Differences from Rust:
#
#   - The CPU booked on each host is two lists (host names in order, millicores), since the hosts are `a` to `f` and a map of what was placed is compared in that order.
#   - A run's `Duration` is nanoseconds.
# =============================================================================

from std.testing import assert_equal, assert_true

from clock import ManualClock
from js_jobs import ClientName, CpuPeak, CpuThrottle, JobEnd, JobId, NewJob, Output, ResourceUsage
from js_placer.engine import Settings
from js_placer.pass_sinks import JobHosts
from js_placer.placer import SchedPlacer
from js_placer.placer_passes import place_jobs_with
from js_placer.placer_sizes import learn_ended
from js_placer.room import OpenHost
from js_placer.testing import Tables, host, spec_of
from js_placer.testing_placer import GIB
from js_placer.testing_seen import Sink
from js_placer.testing_sizes import booked, needs, of_class, ran
from js_sched.ordered import OrderedMap
from js_types import HostId, Resources, Shape, TextMap
from js_types.sched.usage import NodeLoad
from js_whole import WholeNodeConfig

comptime SEC: UInt64 = 1_000_000_000
comptime BURST = 24


def _hosts() -> List[String]:
    """The six hosts."""
    var out = List[String]()
    for name in ["a", "b", "c", "d", "e", "f"]:
        out.append(String(name))
    return out^


def _peaks() -> List[UInt64]:
    """The five-second peaks of the class's ten runs, in millicores: 16 to 70 cores, each run averaging 2.75 cores over its ten seconds."""
    return [UInt64(16_000), 16_000, 16_000, 17_000, 18_000, 20_000, 30_000, 40_000, 52_000, 70_000]


def _compile_peaks() -> List[UInt64]:
    """The five-second peaks of ten runs of a compile shaped like the farm's Mojo compiles, in millicores: 16 to 66 cores, each run averaging 3.6 cores over its ten seconds."""
    return [UInt64(16_000), 18_000, 20_000, 21_000, 24_000, 28_000, 31_000, 34_000, 38_000, 66_000]


def _six_hosts() raises -> SchedPlacer[ManualClock]:
    """A placer over the six hosts with the default cold size, on a clock at zero."""
    var placer = SchedPlacer[ManualClock](Settings(), ManualClock())
    for name in _hosts():
        var caps = TextMap()
        _ = caps.insert("arch", "x86_64")
        placer.host_up(host(name), Shape.new(Resources.new(88_000, 251 * GIB, 0, Optional[String]()), caps^))
    return placer^


def _compiled(cpu_time_ns: UInt64, peak: Optional[UInt64]) -> JobEnd:
    """An exit with code 0 that used `cpu_time_ns` and 2 GiB (over the ten seconds `ran` gives a run), whose host reported a five-second peak of `peak` millicores (none: an agent from before the peak)."""
    var cpu_peak = Optional[CpuPeak]()
    if peak:
        cpu_peak = Optional[CpuPeak](CpuPeak(peak.value(), 5_000_000))
    var out = Output()
    out.usage = Optional[ResourceUsage](
        ResourceUsage(
            cpu_time_ns=cpu_time_ns,
            peak_memory_bytes=2 * GIB,
            cpu_throttle=Optional[CpuThrottle](),
            cpu_pressure_some_ns=Optional[UInt64](0),
            cpu_peak=cpu_peak^,
            peak_swap_bytes=Optional[UInt64](),
            peak_open_files=Optional[UInt64](),
        )
    )
    return JobEnd.exited(0, out^)


def _n2(n: Int) -> String:
    return ("0" if n < 10 else "") + String(n)


def _burst(cpu_time_ns: UInt64, peaks: List[UInt64], reported: Bool, jobs: Int) raises -> List[UInt64]:
    """Places a burst of `jobs` jobs of the class `node.tools`, whose history is one run for each of `peaks` that used `cpu_time_ns` (`reported` false: the same runs with no peak reported), over the six hosts in one pass; answers the CPU booked on each of the six hosts, in order."""
    var tables = Tables()
    var placer = _six_hosts()
    for run in range(len(peaks)):
        var peak = Optional[UInt64]()
        if reported:
            peak = Optional[UInt64](peaks[run])
        _ = ran(
            tables,
            "seen-" + String(run),
            Optional[String](),
            of_class("node.tools", needs(0, 0)),
            booked(4000, 4 * GIB),
            _compiled(cpu_time_ns, peak),
        )
    _ = learn_ended(placer, tables.jobs)
    for at in range(jobs):
        var new = NewJob(
            id=Optional[JobId](JobId.parse("q-" + _n2(at))),
            spec=of_class("node.tools", needs(0, 0)),
            priority=0,
            client=Optional[ClientName](),
        )
        _ = tables.jobs.insert_queued(new)
    var open = OrderedMap[HostId, OpenHost]()
    for name in _hosts():
        placer.heard(host(name), Optional[NodeLoad]())
        open.insert(host(name), OpenHost())
    var sink = Sink()
    var hosts = JobHosts(open^, List[HostId](), List[HostId](), Optional[WholeNodeConfig]())
    var placed = place_jobs_with(placer, tables.jobs, hosts, sink.copy(), sink.copy())
    var by_host = List[UInt64]()
    for _ in range(6):
        by_host.append(0)
    var names = _hosts()
    for id in placed:
        var found = tables.jobs.get_allocation(id)
        ref allocation = found.value()
        assert_true(allocation.booked.is_shape(), "a share")
        for i in range(6):
            if String(allocation.host.as_str()) == names[i]:
                by_host[i] += allocation.booked.cpu_millis
    return by_host^


def _equal(got: List[UInt64], expected: List[UInt64], label: String) raises:
    assert_equal(len(got), len(expected), label)
    for i in range(len(got)):
        assert_equal(got[i], expected[i], label + " host " + String(i))


# Behaviour: a burst of a class whose runs burst far over their mean books the class's mean
# and is spread by the pack limit, not by its peaks: the class's ten runs averaged 2.75 cores
# and peaked at 16 to 70, and each of the 24 jobs books the median of the means (2.75 cores)
# whether the runs reported their peaks or not. The pack limit fills the first host to half
# its cores (16 jobs, 44 cores booked) and the other 8 go to the second (22 cores), each host
# well under its cores by booking; a burst that uses its peaks at once shares the host's CPU
# by weight and the measured load holds the next pass. Catches the peaks booked again (the 90th
# percentile, 52 cores, held to a quarter of the host: four jobs of 22 cores on each host).
def test_a_burst_of_a_class_with_high_peaks_books_its_mean_and_is_spread_by_the_pack_limit() raises:
    var half: UInt64 = 88_000 // 2
    var expected = List[UInt64]()
    expected.append(half)
    expected.append(2750 * UInt64(BURST) - half)
    for _ in range(4):
        expected.append(0)
    for reported in [True, False]:
        _equal(
            _burst(27_500_000_000, _peaks(), reported, BURST),
            expected,
            "peaks reported: " + String(reported),
        )


# Behaviour: a compile shaped like the farm's Mojo compiles, whose ten runs averaged 3.6
# cores and peaked at 16 to 66 cores over five seconds, books 3.75 cores (its mean rounded up
# to a quarter core) on the farm's 88-core hosts, the same as when its runs reported no peak.
# The boundaries: the median of the means (3.6 cores) is what is booked, not the 90th
# percentile of the peaks (38 cores, over twice the mean) held to the quarter of the host
# (22 cores), and a peak that is reported changes nothing. Catches the compile booked at
# 22 cores, which held each host to four of them while they used about 15 of its 88.
def test_a_compile_averaging_3_6_cores_with_high_five_second_peaks_books_3_75_cores_not_22() raises:
    for reported in [True, False]:
        var got = _burst(36 * SEC, _compile_peaks(), reported, 1)
        var expected = List[UInt64]()
        expected.append(3750)
        for _ in range(5):
            expected.append(0)
        _equal(got, expected, "peaks reported: " + String(reported))


def main() raises:
    test_a_burst_of_a_class_with_high_peaks_books_its_mean_and_is_spread_by_the_pack_limit()
    test_a_compile_averaging_3_6_cores_with_high_five_second_peaks_books_3_75_cores_not_22()
    print("test_sizes_burst: PASS")
