# Ported from crates/js-sched-placer/src/sizes_farm_tests.rs (five of its seven tests are here).
# Not ported, because each builds a SchedPlacer and reads a pass of it choosing hosts by the
# room (the scheduler, which the Mojo js_sched does not have):
# a_farm_host_is_booked_full_by_the_mix_and_holds_every_kind and
# a_compile_that_peaks_at_20_cores_books_its_mean_and_a_host_with_measured_room_takes_all_twelve.
#
# Replays of runs shaped like a build farm's history through the sizer: what the history books
# once a job's CPU booking is a share and not a ceiling (`docs/design/sizing.md`, 7.9).
#
# The farm: hosts of 88 cores and 251 GiB. Its build jobs name no CPU or memory; each names
# its target as `size-class` and its kind as `size-fallback`. Their memory peaks are 0.6 to
# 3.2 GB, and before the change every one of them ran under a `cpu.max` of its booking (0.25
# to 1.25 cores) and used all of it, booked at the cold memory (16 GiB), reported by an agent
# that measured no CPU peak. The kinds below are that mix: per kind, a spread of memory peaks,
# the most cores a run of it uses over five seconds (what a new agent reports, kept in the
# job's usage) and the mean cores it uses over its whole run, when nothing holds it (what a
# class books).

from std.testing import assert_equal, assert_true

from js_jobs import (
    Booked,
    CpuPeak,
    CpuThrottle,
    JobEnd,
    JobRecord,
    JobSpec,
    Output,
    ResourceUsage,
    SizedFrom,
)
from js_sizing import Day
from js_types import Labels, SIZE_CLASS_LABEL, SIZE_FALLBACK_LABEL, TextMap
from js_types.sched import Resources as Capacity

from js_placer import JobSizes, bounds_of, observe, set_bounds, sized_from
from js_placer.testing import Tables, spec_of
from js_placer.testing_sizes import (
    GIB,
    booked,
    capacity,
    needs,
    queued,
    queued_by,
    ran,
    size,
)

# The farm's host: 88 cores and 251 GiB.
comptime HOST_CPU: UInt64 = 88_000
comptime HOST_MEMORY: UInt64 = 251 * GIB

# Targets of each kind in the replay.
comptime TARGETS: Int = 40


# One kind of build step: its name, its least and largest memory peak, the most millicores a
# run of it uses over five seconds, and the mean millicores it uses over its whole run, when
# nothing holds it.
@fieldwise_init
struct _Kind(Copyable, Movable):
    var name: String
    var low: UInt64
    var high: UInt64
    var cpu_peak: UInt64
    var cores: UInt64


# The farm's mix: compiles that burst to 20 cores, tests, and small genrules.
def _kinds() -> List[_Kind]:
    var out = List[_Kind]()
    out.append(_Kind("zig-cc", 600_000_000, 2_000_000_000, 20_000, 6000))
    out.append(_Kind("cargo-test", 1_000_000_000, 3_200_000_000, 4000, 2000))
    out.append(_Kind("genrule", 600_000_000, 1_200_000_000, 1000, 500))
    return out^


# The peak of run `run` of target `target` of `kind`: spread over the kind's range by a
# fixed stride, so each replay is the same.
def _peak(kind: _Kind, target: Int, run: Int) -> UInt64:
    var step = UInt64((target * 37 + run * 11) % 100)
    return kind.low + (kind.high - kind.low) * step // 99


# The spec of a step of `kind` for `target` that books nothing.
def _step_spec(target: String, kind: String) raises -> JobSpec:
    var spec = spec_of(needs(0, 0), 600)
    var labels = TextMap()
    _ = labels.insert(String(SIZE_CLASS_LABEL), target)
    _ = labels.insert(String(SIZE_FALLBACK_LABEL), kind)
    spec.labels = Labels.from_caller(labels)
    return spec^


# A run's end: exit 0 after ten seconds that peaked at `peak` bytes of memory and used
# `cores` millicores on average, as an agent reported it: `cpu_peak` (the most millicores over
# five seconds, or nothing for an agent from before the peak), the throttle counters (nothing
# for an agent from before them) and its CPU contention in thousandths (nothing: not reported).
def _ended(
    peak: UInt64,
    cores: UInt64,
    cpu_peak: Optional[UInt64],
    throttle: Optional[CpuThrottle],
    contention: Optional[UInt64],
) -> JobEnd:
    var pressure = Optional[UInt64]()
    if contention:
        pressure = Optional[UInt64](contention.value() * 10_000_000)
    var window = Optional[CpuPeak]()
    if cpu_peak:
        window = Optional[CpuPeak](CpuPeak(cpu_peak.value(), 5_000_000))
    return _exit_with(
        ResourceUsage(
            cpu_time_ns=cores * 10 * 1_000_000,
            peak_memory_bytes=peak,
            cpu_throttle=throttle.copy(),
            cpu_pressure_some_ns=pressure^,
            cpu_peak=window^,
            peak_swap_bytes=Optional[UInt64](),
            peak_open_files=Optional[UInt64](),
        )
    )


# An exit with code 0 that reported `usage`.
def _exit_with(var usage: ResourceUsage) -> JobEnd:
    var out = Output()
    out.usage = Optional(usage^)
    return JobEnd.exited(0, out^)


# An uncapped group: no `cpu.max`, so no periods.
def _uncapped() -> Optional[CpuThrottle]:
    return Optional[CpuThrottle](CpuThrottle(0, 0))


@fieldwise_init
struct _Run(Copyable, Movable):
    """One run of the history: the ended job and the booking it ran under."""

    var job: JobRecord
    var at: Booked


# Sizes over one farm host with the default cold size, taught `jobs` with what each booked.
def _farm_taught(jobs: List[_Run]) raises -> JobSizes:
    var sizes = JobSizes.new()
    var caps = List[Capacity]()
    caps.append(capacity(HOST_CPU, HOST_MEMORY))
    set_bounds(sizes, bounds_of(caps))
    for i in range(len(jobs)):
        _ = observe(sizes, jobs[i].job, jobs[i].at)
    return sizes^


@fieldwise_init
struct _Sized(Copyable, Movable):
    """What `_sized` answers: the CPU, the memory and the source of a booking."""

    var cpu: UInt64
    var memory: UInt64
    var from_: SizedFrom


# The CPU, memory and source `sizes` books for `job` on day 0.
def _sized(sizes: JobSizes, job: JobRecord) raises -> _Sized:
    var booking = size(sizes, job)
    return _Sized(booking[0], booking[1], sized_from(sizes, job, Day(0)).value())


# The farm's history before the change: every target of every kind ran one to three times,
# booked the old cold memory (16 GiB) and a CPU ceiling it used all of (a quarter core to one
# and a quarter), reported by an agent with no CPU peak, no throttle counters and no pressure:
# each used 99% of its ceiling, so each is held.
def _capped_history(mut tables: Tables) raises -> List[_Run]:
    var history = List[_Run]()
    var kinds = _kinds()
    for k in range(len(kinds)):
        for target in range(TARGETS):
            var class_ = String(kinds[k].name, ".t", target)
            for run in range(target % 3 + 1):
                var cap = 250 * UInt64(1 + (target + run) % 5)
                var at = booked(cap, 16 * GIB)
                var end = _ended(
                    _peak(kinds[k], target, run),
                    cap * 99 // 100,
                    Optional[UInt64](),
                    Optional[CpuThrottle](),
                    Optional[UInt64](),
                )
                var id = String(class_, ".r", run)
                var spec = _step_spec(class_, kinds[k].name)
                history.append(
                    _Run(ran(tables, id, Optional[String](), spec^, at, end^), at)
                )
    return history^


# Asserts, over the farm-shaped history above, what every target is booked next: at least
# the largest peak it ever had (no target is booked below a peak of its own), from its own
# peaks and not its kind's largest or the cold size, so the bookings sum to 1.37 times the
# real peaks (1.78 when each young target booked its kind's largest) and 126 of its jobs fit a
# farm host by memory (97 then, and 15 at 16 GiB). Catches a young target booked the cold
# memory (the 16 GiB that filled the farm's hosts at 15 jobs) or held at its kind's largest
# peak, and a target booked below a peak of its own.
def test_the_farms_targets_book_their_own_peaks_not_their_kinds_or_the_cold_size() raises:
    var tables = Tables()
    var history = _capped_history(tables)
    var sizes = _farm_taught(history)
    var booked_sum: UInt64 = 0
    var peak_sum: UInt64 = 0
    var jobs: UInt64 = 0
    var kinds = _kinds()
    for k in range(len(kinds)):
        for target in range(TARGETS):
            var class_ = String(kinds[k].name, ".t", target)
            var own: UInt64 = 0
            for run in range(target % 3 + 1):
                var one = _peak(kinds[k], target, run)
                if one > own:
                    own = one
            var next = queued(class_ + ".next", _step_spec(class_, kinds[k].name))
            var got = _sized(sizes, next)
            assert_true(got.memory >= own, class_ + ": below its own peak")
            assert_true(got.from_ != SizedFrom.Cold, class_)
            assert_true(got.memory <= 4 * GIB, class_)
            booked_sum += got.memory
            peak_sum += own
            jobs += 1
    var factor_hundredths = booked_sum * 100 // peak_sum
    assert_equal(factor_hundredths, 137, "booked over peaks, in hundredths")
    assert_equal(HOST_MEMORY // (booked_sum // jobs), 126, "jobs a host fits by memory")
    assert_equal(HOST_MEMORY // (16 * GIB), 15, "jobs a host fit at the old cold memory")


# Asserts the CPU of a class whose whole history ran held at a quarter core (a server's
# first start after the change): the 32 old runs used 248 m of their 250 m booking (within
# 5%, with no throttle counters), so each counts as held and, at no more than the cold
# estimate, teaches no CPU, and the class's first job books the cold CPU (22 cores on a farm host),
# not the 250 m the old history would have held it at; its first run of a new agent, which
# used 6 cores on average (peaking at 20) on a busy host (contention 40%), books its mean,
# 6 cores, at once, since a run that waited may still raise; and quiet runs of 0.3 cores
# bring it down to 500 m with the first of them (the median of two samples, 6 cores and 0.3,
# is the smaller, the 1st smallest; 0.3 rounds up to 500 m). Catches capped history kept as
# measurements (the class would stay at 250 m: the absorbing floor), a contended run that
# cannot raise, and a booking that never comes down.
def test_a_class_held_at_a_quarter_core_rises_to_its_real_use_in_one_run_and_falls_on_quiet_runs() raises:
    var tables = Tables()
    var class_ = String("zig-cc.held")
    var kind = String("zig-cc.held-kind")
    var history = List[_Run]()
    for run in range(32):
        var end = _ended(
            GIB, 248, Optional[UInt64](), Optional[CpuThrottle](), Optional[UInt64]()
        )
        var id = String("old-", run)
        var spec = _step_spec(class_, kind)
        var at = booked(250, 16 * GIB)
        history.append(_Run(ran(tables, id, Optional[String](), spec^, at, end^), at))
    var next = queued("next", _step_spec(class_, kind))
    var sizes = _farm_taught(history)
    assert_equal(_sized(sizes, next).cpu, 22_000, "the cold CPU, not 250 m")

    var busy = _ended(
        GIB,
        6000,
        Optional[UInt64](20_000),
        _uncapped(),
        Optional[UInt64](400),
    )
    var first = booked(22_000, 4 * GIB)
    history.append(
        _Run(
            ran(tables, "new-0", Optional[String](), _step_spec(class_, kind), first, busy^),
            first,
        )
    )
    sizes = _farm_taught(history)
    assert_equal(_sized(sizes, next).cpu, 6000, "after one new run: its mean")

    var falls_after = Optional[Int]()
    for run in range(1, 13):
        var quiet = _ended(
            GIB,
            300,
            Optional[UInt64](300),
            _uncapped(),
            Optional[UInt64](20),
        )
        var id = String("new-", run)
        var at = booked(20_000, 4 * GIB)
        history.append(
            _Run(
                ran(tables, id, Optional[String](), _step_spec(class_, kind), at, quiet^),
                at,
            )
        )
        var cpu = _sized(_farm_taught(history), next).cpu
        if cpu == 500 and not falls_after:
            falls_after = Optional[Int](run)
    assert_true(
        Bool(falls_after) and falls_after.value() == 1,
        "quiet runs before the booking falls",
    )


# Asserts the CPU of a class while its jobs are still held at their booking (a new server
# beside old agents): runs held at the cold CPU (22 cores), whose mean CPU is a lower bound,
# keep the class at it, however many, and never lower it, with the throttle counters or
# without them. Catches a held run taken as a measurement, which brought the farm's classes
# down to a quarter core and never let them up.
def test_runs_still_held_at_their_booking_never_lower_a_class() raises:
    var tables = Tables()
    var labels: List[String] = ["no-counters", "counters"]
    var throttles = List[Optional[CpuThrottle]]()
    throttles.append(Optional[CpuThrottle]())
    throttles.append(Optional[CpuThrottle](CpuThrottle(1000, 990)))
    for which in range(2):
        var label = labels[which]
        var class_ = String("held.", label)
        var kind = class_ + "-kind"
        var history = List[_Run]()
        for run in range(40):
            var end = _ended(
                GIB, 21_780, Optional[UInt64](), throttles[which].copy(), Optional[UInt64]()
            )
            var spec = _step_spec(class_, kind)
            var id = String(class_, ".r", run)
            var at = booked(22_000, 4 * GIB)
            history.append(_Run(ran(tables, id, Optional[String](), spec^, at, end^), at))
        var next = queued(class_ + ".next", _step_spec(class_, kind))
        assert_equal(_sized(_farm_taught(history), next).cpu, 22_000, label)


# Asserts the most a class's history books of a host's CPU: a class whose runs use all 88
# cores of an idle host on average books a quarter of them (22 cores), so four of its jobs leave a farm
# host 8.8 cores of its 96.8 (88 at the default slack of 1.1) for other jobs, and its runs
# do not book a host alone. Catches a learned CPU clamped only at the host's cores.
def test_a_greedy_class_books_at_most_a_quarter_of_a_host() raises:
    var tables = Tables()
    var history = List[_Run]()
    for run in range(5):
        var end = _ended(
            GIB, 88_000, Optional[UInt64](88_000), _uncapped(), Optional[UInt64](0)
        )
        var spec = _step_spec("link.all", "link")
        var at = booked(22_000, 4 * GIB)
        history.append(
            _Run(ran(tables, String("link-", run), Optional[String](), spec^, at, end^), at)
        )
    var next = queued("next", _step_spec("link.all", "link"))
    var got = _sized(_farm_taught(history), next)
    assert_equal(got.cpu, 22_000)
    assert_true(got.from_ == SizedFrom.Class)
    assert_equal(HOST_CPU * 11 // 10 - 4 * got.cpu, 8800)


# Adds to `history` the run `id` of the class `class_` of the kind `kind.mix`, submitted by
# `client`, that peaked at `peak` bytes. Booked twice its peak, so that no run reads as
# having hit its limit.
def _add_run(
    mut tables: Tables,
    mut history: List[_Run],
    id: String,
    client: Optional[String],
    class_: String,
    peak: UInt64,
) raises:
    var spec = _step_spec(class_, "kind.mix")
    var at = booked(1000, 2 * peak)
    var end = _ended(
        peak, 1000, Optional[UInt64](1000), _uncapped(), Optional[UInt64](0)
    )
    history.append(_Run(ran(tables, id, client, spec^, at, end^), at))


# Asserts the source and size of a young target when its kind gives no figure: a kind (and so
# the client's whole history) whose runs reach the host is no fallback, so a target of it
# whose own runs peaked at 6 GiB books its own peak with the margin (`class`, 7.5 GiB), one
# whose runs peaked at 1 GiB books its own too (`class`, 1.5 GiB), and the target with five
# runs of 220 GiB on a 251 GiB host, whose estimate with the margin reaches the host, books
# the whole host (`over-cap`). Under another client, a target of a kind that gives a figure
# books the kind's (`fallback`). Catches a target booked below a peak of its own, and a settled
# target past the host given a share.
def test_a_young_target_books_its_own_peak_whatever_its_kind_and_a_large_one_the_host() raises:
    var tables = Tables()
    var history = List[_Run]()
    _add_run(tables, history, "k1", Optional[String](), "kind.mix.big", 6 * GIB)
    _add_run(tables, history, "k2", Optional[String](), "kind.mix.small", GIB)
    for n in range(5):
        _add_run(
            tables, history, String("h", n), Optional[String](), "kind.mix.huge", 220 * GIB
        )
    _add_run(tables, history, "o1", Optional[String]("other"), "kind.mix.small", GIB)
    var sizes = _farm_taught(history)
    var big = _sized(sizes, queued("kind.mix.big.next", _step_spec("kind.mix.big", "kind.mix")))
    assert_equal(big.memory, 30 * 256 * (1 << 20))
    assert_true(big.from_ == SizedFrom.Class)
    var small = _sized(
        sizes, queued("kind.mix.small.next", _step_spec("kind.mix.small", "kind.mix"))
    )
    assert_equal(small.memory, 6 * 256 * (1 << 20))
    assert_true(small.from_ == SizedFrom.Class)
    var huge = _sized(
        sizes, queued("kind.mix.huge.next", _step_spec("kind.mix.huge", "kind.mix"))
    )
    assert_equal(huge.memory, HOST_MEMORY)
    assert_true(huge.from_ == SizedFrom.OverCap)
    var other = queued_by(
        Optional[String]("other"),
        "kind.mix.fresh.next",
        _step_spec("kind.mix.fresh", "kind.mix"),
    )
    assert_true(_sized(sizes, other).from_ == SizedFrom.Fallback)


def main() raises:
    test_the_farms_targets_book_their_own_peaks_not_their_kinds_or_the_cold_size()
    test_a_class_held_at_a_quarter_core_rises_to_its_real_use_in_one_run_and_falls_on_quiet_runs()
    test_runs_still_held_at_their_booking_never_lower_a_class()
    test_a_greedy_class_books_at_most_a_quarter_of_a_host()
    test_a_young_target_books_its_own_peak_whatever_its_kind_and_a_large_one_the_host()
    print("test_sizes_farm: PASS")
