# =============================================================================
# test_sizes_client.mojo: the history of a client (`client_key_of`) and of a run's
# CPU: what a class books from the runs of its client's other classes, what keeps
# a run's CPU from lowering its class's, and the most CPU a class books.
#
# Ported from crates/js-sched-placer/src/sizes_client_tests.rs.
#
# `a_repeat_run_of_a_build_target_is_booked_from_its_runs_and_a_new_target_from_its_client`
# went through a placer's pass in Rust; it is written over `sizes_pass` here. A Rust
# `Duration` is a `UInt64` of nanoseconds (`SEC` is one second, `MS` one millisecond).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import CpuPeak, CpuThrottle, JobEnd, JobRecord, Output, ResourceUsage, SizedFrom
from js_sizing import Bounds, Day, GIB, MIB
from js_types import SizeClass
from js_types.sched import Resources
from js_placer import JobSizes, bounds_of, observe, sized_from, set_bounds
from js_placer.testing import Tables, at
from js_placer.testing_sizes import (
    MODULE_COLD,
    allocation,
    booked,
    bounds,
    capacity,
    exited,
    finish,
    needs,
    of_class,
    queued,
    ran,
    runs,
    size,
    sizes_pass,
    submit,
    submit_by,
)

comptime SEC: UInt64 = 1_000_000_000
comptime MS: UInt64 = 1_000_000


def _books(
    sizes: JobSizes, job: JobRecord, cpu: UInt64, memory: UInt64, msg: String = ""
) raises:
    """Asserts that `sizes` books `cpu` millicores and `memory` bytes for `job`."""
    var got = size(sizes, job)
    assert_equal(got[0], cpu, msg + " (cpu)")
    assert_equal(got[1], memory, msg + " (memory)")


def _module_sizes() raises -> JobSizes:
    """Sizes with the cold size of these tests, over the one host of 32 cores and 16 GiB."""
    var sizes = JobSizes.with_cold(MODULE_COLD)
    set_bounds(sizes, Optional[Bounds](bounds()))
    return sizes^


def _one_host(cpu_millis: UInt64, memory_bytes: UInt64) -> Optional[Bounds]:
    """The bounds of the one host of `cpu_millis` and `memory_bytes`."""
    var hosts = List[Resources]()
    hosts.append(capacity(cpu_millis, memory_bytes))
    return bounds_of(hosts)


def _reported(
    cpu_ns: UInt64, throttle: Optional[CpuThrottle], pressure_ns: Optional[UInt64]
) -> JobEnd:
    """An exit with code 0 after `cpu_ns` of CPU time and a 1 GiB peak, with the CPU `throttle`
    and `pressure` its host reported, from a new agent: its CPU peak is the run's mean over the
    ten seconds `ran` gives each run (the peak is reported and kept, and the class books the
    mean)."""
    var usage = ResourceUsage(
        cpu_time_ns=cpu_ns,
        peak_memory_bytes=GIB,
        cpu_throttle=throttle.copy(),
        cpu_pressure_some_ns=pressure_ns,
        cpu_peak=Optional[CpuPeak](CpuPeak(cpu_ns // MS // 10, 5_000_000)),
        peak_swap_bytes=Optional[UInt64](),
        peak_open_files=Optional[UInt64](),
    )
    var out = Output()
    out.usage = Optional[ResourceUsage](usage^)
    return JobEnd.exited(0, out^)


def _no_throttle() -> Optional[CpuThrottle]:
    """A throttle counter with no period and no throttled period."""
    return Optional[CpuThrottle](CpuThrottle(0, 0))


def _cpu_after(then: JobEnd, then_booked: UInt64) raises -> UInt64:
    """The CPU the class `c` books after a run that used one core in its ten seconds (measured:
    no pressure, no throttled period) and then ten runs ending as `then` gives, each booked
    `then_booked` millicores: ten, so that a measurement lower than the core is the class's
    median (the 6th smallest of eleven) and a lower bound is not."""
    var tables = Tables()
    var measured = _reported(10 * SEC, _no_throttle(), Optional[UInt64](UInt64(0)))
    var first = ran(
        tables,
        "first",
        Optional[String](),
        of_class("c", needs(0, 0)),
        booked(4000, 4 * GIB),
        measured^,
    )
    var sizes = _module_sizes()
    assert_true(observe(sizes, first, booked(4000, 4 * GIB)))
    for n in range(10):
        var id = "then-" + String(n)
        var run = ran(
            tables,
            id,
            Optional[String](),
            of_class("c", needs(0, 0)),
            booked(then_booked, 4 * GIB),
            then.copy(),
        )
        assert_true(observe(sizes, run, booked(then_booked, 4 * GIB)))
    var got = size(sizes, queued("next", of_class("c", needs(0, 0))))
    return got[0]


def _contention_case(
    why: String,
    throttle: Optional[CpuThrottle],
    pressure_ns: Optional[UInt64],
    booked_cpu: UInt64,
    expected: UInt64,
) raises:
    """Asserts what a class books after runs of half a core (`expected`) and after runs of two
    cores (two cores), whose runs reported `throttle` and `pressure_ns` and were booked
    `booked_cpu` (at least two cores for the second)."""
    var low = _reported(5 * SEC, throttle, pressure_ns)
    assert_equal(_cpu_after(low, booked_cpu), expected, why + ": half a core")
    var high = _reported(20 * SEC, throttle, pressure_ns)
    var high_booked = booked_cpu
    if high_booked < 2000:
        high_booked = 2000
    assert_equal(_cpu_after(high, high_booked), UInt64(2000), why + ": two cores")


# Asserts that a run's CPU is a measurement only when it waited for a CPU less than a tenth
# of its wall time and was not held at a ceiling, and may otherwise only raise its class's
# CPU (a core, from the first run): after ten runs that used half a core, a class whose runs
# were measured (pressure reported low, or not reported at all, as every run before the field,
# with no throttled period) books half a core; one whose runs waited 20% of their wall time,
# were throttled in one period in 20, or (with no throttle counters) came within 5% of their
# booked CPU stays at a core; and ten such runs that used two cores raise it to two. Catches a
# starved or held run lowering its class's CPU, one that raises it being dropped, and a run of
# an agent from before the pressure field taken as starved (its class could never come down).
def test_a_run_under_contention_or_held_at_a_ceiling_only_raises_the_class_cpu() raises:
    var none = _no_throttle()
    var one_in_twenty = Optional[CpuThrottle](CpuThrottle(20, 1))
    var under = Optional[CpuThrottle](CpuThrottle(21, 1))
    var no_counters = Optional[CpuThrottle]()
    var quiet = Optional[UInt64](UInt64(0))
    var no_pressure = Optional[UInt64]()
    var waited = Optional[UInt64](2 * SEC)
    var just_under = Optional[UInt64](999 * MS)
    _contention_case("measured", none, quiet, 4000, 500)
    _contention_case("no pressure reported", none, no_pressure, 4000, 500)
    _contention_case("waited just under a tenth", none, just_under, 4000, 500)
    _contention_case("throttled in under 1 period in 20", under, quiet, 4000, 500)
    _contention_case("no counters, under the ceiling", no_counters, quiet, 600, 500)
    _contention_case("waited a fifth", none, waited, 4000, 1000)
    _contention_case("throttled in 1 period in 20", one_in_twenty, quiet, 4000, 1000)
    _contention_case("no counters, at the ceiling", no_counters, quiet, 500, 1000)


def _peaked(peak: Optional[UInt64]) -> JobEnd:
    """An exit after ten seconds of CPU and a 1 GiB peak, with the CPU peak `peak` (in
    millicores) over a five-second window, or none."""
    var cpu_peak = Optional[CpuPeak]()
    if peak:
        cpu_peak = Optional[CpuPeak](CpuPeak(peak.value(), 5_000_000))
    var usage = ResourceUsage(
        cpu_time_ns=10 * SEC,
        peak_memory_bytes=GIB,
        cpu_throttle=_no_throttle(),
        cpu_pressure_some_ns=Optional[UInt64](UInt64(0)),
        cpu_peak=cpu_peak^,
        peak_swap_bytes=Optional[UInt64](),
        peak_open_files=Optional[UInt64](),
    )
    var out = Output()
    out.usage = Optional[ResourceUsage](usage^)
    return JobEnd.exited(0, out^)


def _peak_case(
    mut tables: Tables, class_: String, peak: Optional[UInt64], books: UInt64
) raises:
    """Asserts that five runs of `class_` that used a core and reported the CPU peak `peak`
    book `books`."""
    var jobs = runs(tables, class_, 5, class_, booked(4000, 4 * GIB), _peaked(peak))
    var sizes = _module_sizes()
    for job in jobs:
        assert_true(observe(sizes, job, booked(4000, 4 * GIB)), String(job.id.as_str()))
    var next = queued("next", of_class(class_, needs(0, 0)))
    var got = size(sizes, next)
    assert_equal(got[0], books, class_)


# Asserts that a class books the mean CPU of its runs (CPU time over wall time), the median of
# them, whatever their five-second peaks: five runs that used a core over their ten seconds
# book a core when their host reported a peak of six cores, of two, or no peak at all (an
# agent from before it). A run with no peak is not taken as held. Catches a class booked at
# its runs' peaks, and a run with no peak reported that teaches its class nothing.
def test_a_class_books_the_mean_cpu_of_its_runs_whatever_their_peaks() raises:
    var tables = Tables()
    _peak_case(tables, "peaked", Optional[UInt64](UInt64(6000)), 1000)
    _peak_case(tables, "steady", Optional[UInt64](UInt64(2000)), 1000)
    _peak_case(tables, "no-peak", Optional[UInt64](), 1000)


def _quarter_case(job: JobRecord, cores: UInt64, heavy_cpu: UInt64) raises:
    """Asserts that a run that used six cores on average books `heavy_cpu` on a host of
    `cores` millicores."""
    var sizes = JobSizes.with_cold(MODULE_COLD)
    set_bounds(sizes, _one_host(cores, 16 * GIB))
    assert_true(observe(sizes, job, booked(2000, 4 * GIB)))
    var next = queued("next", of_class("heavy", needs(0, 0)))
    var got = size(sizes, next)
    assert_equal(got[0], heavy_cpu, String(cores) + " millicores")


# Asserts that a class books at most a quarter of the cores of the largest host (rounded down
# to a quarter core) and at least a quarter core: a run that used six cores on average books
# two on a host of eight cores, four on one of sixteen, six on one of 32 and half a core on
# one of two, and a run that used a tenth of a core books a quarter core. Catches a class whose
# history books a host's CPU alone, and one booked no CPU.
def test_the_learned_cpu_is_at_most_a_quarter_of_the_largest_hosts_cores_and_at_least_a_quarter_core() raises:
    var tables = Tables()
    var heavy = runs(
        tables, "heavy", 1, "heavy", booked(2000, 4 * GIB), exited(0, GIB, 60 * SEC)
    )
    var light = runs(
        tables, "light", 1, "light", booked(2000, 4 * GIB), exited(0, GIB, 1 * SEC)
    )
    _quarter_case(heavy[0], 8000, 2000)
    _quarter_case(heavy[0], 16_000, 4000)
    _quarter_case(heavy[0], 32_000, 6000)
    _quarter_case(heavy[0], 2000, 500)
    var sizes = _module_sizes()
    assert_true(observe(sizes, light[0], booked(2000, 4 * GIB)))
    var next = queued("next", of_class("light", needs(0, 0)))
    var got = size(sizes, next)
    assert_equal(got[0], UInt64(250))


def _target_class(target: String) raises -> String:
    """The size class of the build target `target`, as its label."""
    var found = SizeClass.of_target(target)
    assert_true(Bool(found), "the target names a class")
    return found.value().as_str()


# Asserts that jobs labelled with the class of one build target
# (`SizeClass.of_target`) share that target's history across passes, that a job
# of another target of the same client in the same pass is booked from that client's history
# (the runs every target of the client taught), and that one of another client, which has no
# history, is booked cold. Catches a repeat run of a target that is not booked from its own
# runs, and a target's runs that teach another client.
def test_a_repeat_run_of_a_build_target_is_booked_from_its_runs_and_a_new_target_from_its_client() raises:
    var tables = Tables()
    var sizes = _module_sizes()
    var built = _target_class("root//crates/js-sched:js-sched")
    for run in range(5):
        var id = "js-sched-" + String(run)
        submit(tables, id, built)
        _ = sizes_pass(tables, sizes, at(0))
        finish(tables, id)
    submit(tables, "js-sched-again", built)
    submit(tables, "js-state-first", _target_class("root//crates/js-state:js-state"))
    submit_by(
        tables,
        "js-state-other-client",
        _target_class("root//crates/js-state:js-state"),
        Optional[String]("other"),
    )
    _ = sizes_pass(tables, sizes, at(0))
    assert_true(
        allocation(tables, "js-sched-again") == booked(3000, 11 * 256 * MIB),
        "the target's own runs",
    )
    assert_true(
        allocation(tables, "js-state-first") == booked(3000, 11 * 256 * MIB),
        "another target: its client's history",
    )
    assert_true(
        allocation(tables, "js-state-other-client") == booked(2000, 4 * GIB),
        "another client: cold",
    )


# Asserts that only a run that carries its usage teaches a class: five successful runs with a
# peak size the class from its own history (booked below the cold size, `sized_from` class)
# and each answers `true`; five successful runs of another class whose ended jobs carry no
# usage are seen, answer `false` and, taught on their own, leave that class cold at the cold
# size (beside the measured runs it books from their client's history instead, `sized_from`
# fallback). Catches a run with no measurement counted as taught (the count that said a whole
# history was learned when none of it was) and a class that stays cold for lack of a usage
# nobody sent.
def test_only_runs_with_usage_teach_a_class_and_the_rest_leave_it_cold() raises:
    var tables = Tables()
    var measured = exited(0, 2 * GIB, 30 * SEC)
    var unmeasured = JobEnd.exited(0, Output())
    var with_usage = runs(
        tables, "with", 5, "measured", booked(2000, 4 * GIB), measured
    )
    var without = runs(
        tables, "without", 5, "bare", booked(2000, 4 * GIB), unmeasured
    )
    var sizes = _module_sizes()
    for job in with_usage:
        assert_true(observe(sizes, job, booked(2000, 4 * GIB)), String(job.id.as_str()))
    for job in without:
        assert_false(observe(sizes, job, booked(2000, 4 * GIB)), String(job.id.as_str()))
    var heard = queued("next-measured", of_class("measured", needs(0, 0)))
    var silent = queued("next-bare", of_class("bare", needs(0, 0)))
    var heard_from = sized_from(sizes, heard, Day(0))
    assert_true(Bool(heard_from) and heard_from.value() == SizedFrom.Class)
    var got = size(sizes, heard)
    assert_equal(got[1], 11 * 256 * MIB)
    # The measured runs taught their client's history as well, so the other class of that
    # client books from it; kept apart, the unmeasured runs leave their class cold.
    var silent_from = sized_from(sizes, silent, Day(0))
    assert_true(Bool(silent_from) and silent_from.value() == SizedFrom.Fallback)
    var bare = _module_sizes()
    for job in without:
        assert_false(observe(bare, job, booked(2000, 4 * GIB)), String(job.id.as_str()))
    var bare_from = sized_from(bare, silent, Day(0))
    assert_true(Bool(bare_from) and bare_from.value() == SizedFrom.Cold)
    _books(bare, silent, 2000, 4 * GIB)


def main() raises:
    test_a_run_under_contention_or_held_at_a_ceiling_only_raises_the_class_cpu()
    test_a_class_books_the_mean_cpu_of_its_runs_whatever_their_peaks()
    test_the_learned_cpu_is_at_most_a_quarter_of_the_largest_hosts_cores_and_at_least_a_quarter_core()
    test_a_repeat_run_of_a_build_target_is_booked_from_its_runs_and_a_new_target_from_its_client()
    test_only_runs_with_usage_teach_a_class_and_the_rest_leave_it_cold()
    print("test_sizes_client: PASS")
