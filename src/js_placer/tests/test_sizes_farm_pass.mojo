# =============================================================================
# test_sizes_farm_pass.mojo: one pass of a `SchedPlacer` over a farm host of 88 cores and 251 GiB after the history has seen the farm's build mix (`docs/design/sizing.md`, 7.9): what it books, what it charges the host, and what a host with measured room takes.
#
# Covers js_placer/placer.mojo, placer_sizes.mojo (`learn_ended`) and placer_passes.mojo; the port of the two tests of crates/js-sched-placer/src/sizes_farm_tests.rs that run on a `SchedPlacer`. The others of that file are in test_sizes_farm.mojo, whose header describes the farm's mix.
#
# Differences from Rust:
#
#   - The kinds and the run's end are copies of the helpers of test_sizes_farm.mojo (a test file's helpers are private to it).
#   - The clock is a `ManualClock` the placer holds a copy of; where Rust sets it to a time, the test advances it by the difference.
#   - A `Duration` is nanoseconds.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_jobs import (
    Booked,
    Capacity,
    ClientName,
    CpuPeak,
    CpuThrottle,
    JobEnd,
    JobId,
    JobSpec,
    JobState,
    NewJob,
    Output,
    ResourceUsage,
)
from js_placer.engine import Settings
from js_placer.pass_sinks import JobHosts
from js_placer.placer import SchedPlacer
from js_placer.placer_passes import place_jobs_with
from js_placer.placer_sizes import learn_ended
from js_placer.room import OpenHost
from js_placer.testing import Tables, host, spec_of
from js_placer.testing_placer import GIB, farm_placer, pass_of
from js_placer.testing_seen import Sink
from js_placer.testing_sizes import booked, needs, ran, ran_for
from js_sched.ordered import OrderedMap
from js_placer import ColdSize
from js_types import HostId, Labels, Resources, Shape, SIZE_CLASS_LABEL, SIZE_FALLBACK_LABEL, TextMap
from js_types.sched.usage import NodeLoad
from js_whole import WholeNodeConfig

comptime HOST_CPU: UInt64 = 88_000
comptime HOST_MEMORY: UInt64 = 251 * GIB


@fieldwise_init
struct _Kind(Copyable, Movable):
    """One kind of build step: its name, its least and largest memory peak, the most millicores a run of it uses over five seconds, and the mean millicores it uses over its whole run."""

    var name: String
    var low: UInt64
    var high: UInt64
    var cpu_peak: UInt64
    var cores: UInt64


def _kinds() -> List[_Kind]:
    """The farm's mix: compiles that burst to 20 cores, tests, and small genrules."""
    var out = List[_Kind]()
    out.append(_Kind("zig-cc", 600_000_000, 2_000_000_000, 20_000, 6000))
    out.append(_Kind("cargo-test", 1_000_000_000, 3_200_000_000, 4000, 2000))
    out.append(_Kind("genrule", 600_000_000, 1_200_000_000, 1000, 500))
    return out^


def _peak(kind: _Kind, target: Int, run: Int) -> UInt64:
    """The peak of run `run` of target `target` of `kind`: spread over the kind's range by a fixed stride."""
    var step = UInt64((target * 37 + run * 11) % 100)
    return kind.low + (kind.high - kind.low) * step // 99


def _step_spec(target: String, kind: String) raises -> JobSpec:
    """The spec of a step of `kind` for `target` that books nothing."""
    var spec = spec_of(needs(0, 0), 600)
    var labels = TextMap()
    _ = labels.insert(String(SIZE_CLASS_LABEL), target)
    _ = labels.insert(String(SIZE_FALLBACK_LABEL), kind)
    spec.labels = Labels.from_caller(labels)
    return spec^


def _uncapped() -> Optional[CpuThrottle]:
    """An uncapped group: no `cpu.max`, so no periods."""
    return Optional[CpuThrottle](CpuThrottle(0, 0))


def _ended(peak: UInt64, cores: UInt64, cpu_peak: UInt64, contention: UInt64) -> JobEnd:
    """A run's end: exit 0 after ten seconds that peaked at `peak` bytes of memory and used `cores` millicores on average, with a CPU peak, no throttled period and `contention` thousandths of CPU pressure."""
    var out = Output()
    out.usage = Optional[ResourceUsage](
        ResourceUsage(
            cpu_time_ns=cores * 10 * 1_000_000,
            peak_memory_bytes=peak,
            cpu_throttle=_uncapped(),
            cpu_pressure_some_ns=Optional[UInt64](contention * 10_000_000),
            cpu_peak=Optional[CpuPeak](CpuPeak(cpu_peak, 5_000_000)),
            peak_swap_bytes=Optional[UInt64](),
            peak_open_files=Optional[UInt64](),
        )
    )
    return JobEnd.exited(0, out^)


def _n3(n: Int) -> String:
    return ("00" if n < 10 else ("0" if n < 100 else "")) + String(n)


# Behaviour: what one pass of the placer puts on one farm host, with no load reading yet, once
# the history has seen each kind run with a new agent: from 240 queued steps of the mix (a
# link step that uses 30 cores, booked a quarter of the host, first among every ten), each
# class books its runs' mean CPU, a compile too, whose runs average 6 cores and burst to 20
# (its peaks book nothing), and the host is charged to within one compile's mean (6 cores) of
# its CPU slack limit (96.8 cores), within its memory, and holds every kind. Worked by hand
# from the bookings: 19 jobs are placed (a link step of 22 cores, three each of a test of 2,
# a genrule of 0.5 and a compile of 6, the next link step, then three genrules, three
# compiles and two tests), booked 93.0 cores and charged 96.0 (a host with no reading charges
# a lease at least a core, so each of the six genrules counts 1; the next job of the queue, a
# test, needs 2 and waits for the room, holding the host), and 36 GiB of memory: each is a new
# target, booked from its kind's median run with the margin (a link step 2.75 GiB, a test
# 2.5, a compile 1.75, a genrule 1.25), not its kind's largest peak (45.5 GiB). Catches CPU
# bookings that leave the host short of full, a compile booked at its five-second peak (which
# places 10 jobs and leaves the host to four compiles), one class's jobs taking the host
# alone, and a kind that never gets a place.
def test_a_farm_host_is_booked_full_by_the_mix_and_holds_every_kind() raises:
    var tables = Tables()
    var placer = farm_placer(ColdSize.default())
    var kinds = _kinds()
    var n = 0
    for k in range(len(kinds)):
        for target in range(8):
            var class_ = kinds[k].name + ".seen" + String(target)
            var end = _ended(_peak(kinds[k], target, 0), kinds[k].cores, kinds[k].cpu_peak, 0)
            _ = ran(
                tables,
                "seen-" + String(n),
                Optional[String](),
                _step_spec(class_, kinds[k].name),
                booked(1000, 4 * GIB),
                end^,
            )
            n += 1
    var link_end = _ended(2 * GIB, 30_000, 88_000, 0)
    _ = ran(
        tables,
        "seen-link",
        Optional[String](),
        _step_spec("link.all", "link"),
        booked(1000, 4 * GIB),
        link_end^,
    )
    _ = learn_ended(placer, tables.jobs)

    var queued_kinds = OrderedMap[String, String]()
    for at in range(240):
        var class_: String
        var kind: String
        if at % 10 == 0:
            class_ = "link.t" + String(at)
            kind = "link"
        else:
            kind = kinds[at % 3].name
            class_ = kind + ".q" + String(at)
        var id = "q-" + _n3(at)
        var new = NewJob(
            id=Optional[JobId](JobId.parse(id)),
            spec=_step_spec(class_, kind),
            priority=0,
            client=Optional[ClientName](),
        )
        _ = tables.jobs.insert_queued(new)
        queued_kinds.insert(id, kind)
    var placed = pass_of(placer, tables)
    var cpu: UInt64 = 0
    var memory: UInt64 = 0
    var seen_kinds = List[String]()
    for id in placed:
        var books = tables.jobs.get_allocation(id).value().booked
        assert_true(books.is_shape(), "a share")
        cpu += books.cpu_millis
        memory += books.memory_bytes
        var kind = queued_kinds.get(String(id.as_str())).value()
        var known = False
        for existing in seen_kinds:
            if existing == kind:
                known = True
        if not known:
            seen_kinds.append(kind)
    var left = placer.load_of("a").value().left_cpu_millis
    var limit = HOST_CPU * 11 // 10
    assert_true(left <= limit, "charged over the slack limit: " + String(left))
    assert_true(cpu <= left, String(cpu) + " booked, " + String(left) + " charged")
    assert_true(left > limit - kinds[0].cores, String(left) + ": within one compile of the slack limit")
    assert_true(memory <= HOST_MEMORY, String(memory))
    assert_equal(len(seen_kinds), 4, "kinds placed")
    assert_equal(len(placed), 19, "jobs placed")
    assert_equal(cpu, UInt64(93_000), "CPU booked")
    assert_equal(memory, 36 * GIB, "memory booked")


def _measure(
    placer: SchedPlacer[ManualClock], clock: ManualClock, mut now_ms: UInt64, seq: UInt64, from_ms: UInt64, used: UInt64, busy: UInt64
) raises -> UInt64:
    """Two load readings of the farm host `a` as its agent sends them, `busy` millicores in use between them, the first at `from_ms` on the placer's `clock` and the second five seconds later; `seq` numbers the first, and `used` is the CPU time its agent had counted by then, in microseconds. Answers the CPU time counted at the second."""
    var first = NodeLoad.default()
    first.seq = seq
    first.mono_usec = seq * 5_000_000
    first.cpu_usage_usec = used
    clock.advance_ns((from_ms - now_ms) * 1_000_000)
    placer.heard(host("a"), Optional[NodeLoad](first^))
    var after = used + busy * 5000
    var second = NodeLoad.default()
    second.seq = seq + 1
    second.mono_usec = (seq + 1) * 5_000_000
    second.cpu_usage_usec = after
    clock.advance_ns(UInt64(5000) * 1_000_000)
    now_ms = from_ms + 5000
    placer.heard(host("a"), Optional[NodeLoad](second^))
    return after


def _pass_by_load(placer: SchedPlacer[ManualClock], mut tables: Tables) raises -> List[JobId]:
    """One pass of `placer` over `tables` with the farm host `a` open as a host whose agent reports load admission, held to its slacked capacity (96.8 cores and its memory) as the server holds such a host: the jobs it placed."""
    var offer = OpenHost()
    offer.load_admission = True
    offer.capacity = Optional[Capacity](
        Capacity(
            cpu_millis=HOST_CPU * 11 // 10,
            memory_bytes=HOST_MEMORY,
            disk_bytes=0,
            accelerators=0,
            open_files=Optional[UInt64](),
        )
    )
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("a"), offer^)
    var sink = Sink()
    var hosts = JobHosts(open^, List[HostId](), List[HostId](), Optional[WholeNodeConfig]())
    return place_jobs_with(placer, tables.jobs, hosts, sink.copy(), sink.copy())


def _queue(mut tables: Tables, name: String, spec: JobSpec) raises:
    var new = NewJob(
        id=Optional[JobId](JobId.parse(name)),
        spec=spec.copy(),
        priority=0,
        client=Optional[ClientName](),
    )
    _ = tables.jobs.insert_queued(new)


# Behaviour: the farm's case: a compile whose one run, booked the cold 22 cores, used 2 cores on
# average over 30 seconds and peaked at 20 over five (a new agent's report: no throttled
# period, 1% CPU pressure) keeps its peak in its usage, and its class books its mean, 2
# cores. A farm host (88 cores) whose agent reports load admission, measured at 10 cores
# busy, then takes in one pass all twelve such jobs queued (10 + 12 x 2 cores of the 96.8-core
# slack limit; no bound on work not yet read holds it back), where a booking of the peak took
# four (4 x 20); and once it is measured at 95 cores busy, another compile waits
# although the bookings on it sum to 22 cores: the slack bounds the measured load. Catches a
# class booked its peak, which held each farm host to four Mojo compiles while it used a tenth
# of its cores.
def test_a_compile_that_peaks_at_20_cores_books_its_mean_and_a_host_with_measured_room_takes_all_twelve() raises:
    var tables = Tables()
    var spec = _step_spec("zig-cc.compile", "zig-cc")
    var out = Output()
    out.usage = Optional[ResourceUsage](
        ResourceUsage(
            cpu_time_ns=60 * 1_000_000_000,
            peak_memory_bytes=2 * GIB,
            cpu_throttle=_uncapped(),
            cpu_pressure_some_ns=Optional[UInt64](300_000_000),
            cpu_peak=Optional[CpuPeak](CpuPeak(20_000, 5_000_000)),
            peak_swap_bytes=Optional[UInt64](),
            peak_open_files=Optional[UInt64](),
        )
    )
    var end = JobEnd.exited(0, out^)
    var cold = booked(22_000, 4 * GIB)
    var run = ran_for(tables, "compile-0", Optional[String](), spec, cold, end^, 30 * 1_000_000_000)
    var result = run.result.value().copy()
    assert_equal(result.usage.value().cpu_peak.value().millicores, UInt64(20_000), "the peak is kept")

    var clock = ManualClock()
    var placer = SchedPlacer[ManualClock](Settings(), clock.copy())
    var caps = TextMap()
    _ = caps.insert("arch", "x86_64")
    placer.host_up(host("a"), Shape.new(Resources.new(HOST_CPU, HOST_MEMORY, 0, Optional[String]()), caps^))
    _ = learn_ended(placer, tables.jobs)
    for n in range(12):
        _queue(tables, "queued-" + ("0" if n < 10 else "") + String(n), spec)
    var now_ms: UInt64 = 0
    var used = _measure(placer, clock, now_ms, 1, 5000, 0, 10_000)
    var placed = _pass_by_load(placer, tables)
    assert_equal(len(placed), 12, "10 + 12 x 2 cores fit the slack limit: a peak booking placed four")
    for id in placed:
        var books = tables.jobs.get_allocation(id).value().booked
        assert_true(books.is_shape(), "a share")
        assert_equal(books.cpu_millis, UInt64(2000))

    _ = _measure(placer, clock, now_ms, 3, 15_000, used, 95_000)
    _queue(tables, "late", spec)
    assert_equal(len(_pass_by_load(placer, tables)), 0, "95 + 2 > 96.8")
    var late = tables.jobs.get_job(JobId.parse("late"))
    assert_true(late.value().state == JobState.Queued)


def main() raises:
    test_a_farm_host_is_booked_full_by_the_mix_and_holds_every_kind()
    test_a_compile_that_peaks_at_20_cores_books_its_mean_and_a_host_with_measured_room_takes_all_twelve()
    print("test_sizes_farm_pass: PASS")
