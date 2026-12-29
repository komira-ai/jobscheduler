# =============================================================================
# test_sizes_cold.mojo: the cold size a server sets (`ColdSize`): what a class books
# when neither it, its fallback class nor its client has a run, and the history
# taking over from it with the first run. The hosts are the farm's: 88 cores and
# 251 GiB of bookable memory, where the default cold size is 22 cores (held at a
# quarter of the host's cores) and 4 GiB.
#
# Ported from crates/js-sched-placer/src/sizes_cold_tests.rs.
#
# Not ported, by name, because they need the room's refusals through an engine's
# pass (how many of 40 queued jobs a host takes), which has no Mojo counterpart
# until the Scheduler is ported:
#   - a_pass_books_the_cold_size_the_engine_is_built_with
#   - a_pass_on_a_mac_books_the_mac_s_cold_memory
#   - a_pass_on_a_mac_with_its_cold_cpu_and_memory_places_more_than_five
# `a_pass_records_which_history_sized_each_placed_job` is written over `sizes_pass`:
# the Rust test read `sized_from` of the allocation each placed job was given; this
# one asserts the history that sizes each job (`sized_from`) and the line `log_sized`
# says of it. A Rust `Duration` is a `UInt64` of nanoseconds (`SEC` is one second).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Booked, JobEnd, JobRecord, SizedFrom
from js_sched.ordered import OrderedMap
from js_sizing import Bounds, Day, GIB, MIB
from js_types.sched import Resources
from js_placer import (
    ColdCpuOn,
    ColdMemoryOn,
    ColdSize,
    DEFAULT_COLD_CPU_MILLIS,
    DEFAULT_COLD_MEMORY_BYTES,
    JobSizes,
    PlaceLog,
    bounds_of,
    log_sized,
    observe,
    sized,
    sized_from,
    set_bounds,
)
from js_placer.testing import Tables, at, host
from js_placer.testing_sizes import (
    booked,
    capacity,
    exited,
    needs,
    of_class,
    output,
    queued,
    queued_by,
    ran,
    runs,
    size,
    sizes_pass,
)

comptime SEC: UInt64 = 1_000_000_000

# The farm's host: 88 cores and 251 GiB.
comptime HOST_CPU: UInt64 = 88_000
comptime HOST_MEMORY: UInt64 = 251 * GIB


def _farm() -> ColdSize:
    """The cold size this farm sets: two cores and 8 GiB."""
    return ColdSize(2000, 8 * GIB)


def _shared() -> ColdSize:
    """The cold size of the farm the Macs share: 4 cores and 16 GiB server-wide."""
    return ColdSize(4000, 16 * GIB)


def _books(
    sizes: JobSizes, job: JobRecord, cpu: UInt64, memory: UInt64, msg: String = ""
) raises:
    """Asserts that `sizes` books `cpu` millicores and `memory` bytes for `job`."""
    var got = size(sizes, job)
    assert_equal(got[0], cpu, msg + " (cpu)")
    assert_equal(got[1], memory, msg + " (memory)")


def _one_host(cpu_millis: UInt64, memory_bytes: UInt64) -> Optional[Bounds]:
    """The bounds of the one host of `cpu_millis` and `memory_bytes`."""
    var hosts = List[Resources]()
    hosts.append(capacity(cpu_millis, memory_bytes))
    return bounds_of(hosts)


def _farm_bounds() -> Optional[Bounds]:
    """The bounds of one farm host."""
    return _one_host(HOST_CPU, HOST_MEMORY)


def _head(jobs: List[JobRecord], n: Int) -> List[JobRecord]:
    """The first `n` of `jobs`."""
    var out = List[JobRecord]()
    for i in range(n):
        out.append(jobs[i].copy())
    return out^


def _cold_taught(
    cold: ColdSize, jobs: List[JobRecord], each: Booked
) raises -> JobSizes:
    """Sizes with `cold`, over one farm host, taught `jobs` (each booked as `each`)."""
    var sizes = JobSizes.with_cold(cold)
    set_bounds(sizes, _farm_bounds())
    for job in jobs:
        assert_true(
            observe(sizes, job, each), String(job.id.as_str()) + " teaches a run"
        )
    return sizes^


def _from(found: Optional[SizedFrom], want: SizedFrom) -> Bool:
    """Whether `found` is `Some(want)`."""
    return Bool(found) and found.value() == want


def _cold_case(
    cold: ColdSize, job: JobRecord, cpu: UInt64, memory: UInt64, msg: String
) raises:
    """Asserts that a class of no run books `cpu` and `memory` under `cold` on a farm host."""
    var sizes = _cold_taught(cold, List[JobRecord](), booked(0, 0))
    _books(sizes, job, cpu, memory, msg)


# Asserts what a class with no runs books under each setting on a farm host: with none, the
# default of 22 cores and 4 GiB (22 cores is a quarter of the host's cores, but 4 GiB is not
# a quarter of its memory, 62.75 GiB); with both, the setting (two cores and 8 GiB); with
# one, that one and the default for the other; with a setting above the host, a quarter of
# the host's cores (22) and the host's memory. A job that names both
# dimensions is booked as it names them under the setting too. Catches a default taken from
# the host's size, a setting that is not read, one that replaces the other dimension's
# default, and one that books more than any host has (which no host could place).
def test_a_class_with_no_runs_books_the_cold_size_the_server_sets() raises:
    var job = queued("cold", of_class("build", needs(0, 0)))
    _cold_case(ColdSize.default(), job, 22_000, 4 * GIB, "the default")
    _cold_case(_farm(), job, 2000, 8 * GIB, "the farm's setting")
    _cold_case(
        ColdSize(2000, DEFAULT_COLD_MEMORY_BYTES), job, 2000, 4 * GIB, "cpu only"
    )
    _cold_case(
        ColdSize(DEFAULT_COLD_CPU_MILLIS, 8 * GIB), job, 22_000, 8 * GIB, "memory only"
    )
    _cold_case(
        ColdSize(200_000, 400 * GIB), job, 22_000, 251 * GIB, "above the host"
    )
    var named = queued("named", of_class("build", needs(500, GIB)))
    var sizes = _cold_taught(_farm(), List[JobRecord](), booked(0, 0))
    assert_true(sized(sizes, named, Day(0)) == named)


def _held_case(
    cold: ColdSize,
    host_cpu: UInt64,
    host_memory: UInt64,
    job: JobRecord,
    cpu: UInt64,
    memory: UInt64,
    msg: String,
) raises:
    """Asserts that `cold` on the one host of `host_cpu` and `host_memory` books `cpu` and
    `memory` for the class of `job`, which has no runs."""
    var sizes = JobSizes.with_cold(cold)
    set_bounds(sizes, _one_host(host_cpu, host_memory))
    _books(sizes, job, cpu, memory, msg)


# Asserts that a cold size is held at a host of less than it: its CPU at a quarter of the
# host's cores and its memory at the host's. On a host of one core and 4 GiB a setting of two
# cores and 8 GiB books a quarter core and 4 GiB, and the default of 22 cores and 4 GiB on a
# host of two cores and 2 GiB books half a core and 2 GiB; a host of four cores and 4 GiB
# books one core and 4 GiB; a host under the default in one dimension only holds that one
# (two cores and 251 GiB books half a core and 4 GiB, 88 cores and 2 GiB books 22 cores and
# 2 GiB); and a quarter core is the least CPU a cold class books on a host of a tenth of a
# core. Catches a cold booking no host of the farm can take, one dimension held at the
# other's bound, and one of no CPU.
def test_the_cold_size_is_held_at_the_largest_host() raises:
    var job = queued("cold", of_class("build", needs(0, 0)))
    _held_case(_farm(), 1000, 4 * GIB, job, 250, 4 * GIB, "small")
    _held_case(ColdSize.default(), 2000, 2 * GIB, job, 500, 2 * GIB, "under default")
    _held_case(ColdSize.default(), 4000, 4 * GIB, job, 1000, 4 * GIB, "at default")
    _held_case(ColdSize.default(), 2000, 251 * GIB, job, 500, 4 * GIB, "2000 cores")
    _held_case(ColdSize.default(), 88_000, 2 * GIB, job, 22_000, 2 * GIB, "88000 cores")
    var tiny = JobSizes.with_cold(ColdSize.default())
    set_bounds(tiny, _one_host(100, 4 * GIB))
    var got = size(tiny, job)
    assert_equal(got[0], UInt64(250))


# Asserts that the history takes over from the cold size with the first run: a class with no
# run books the 8 GiB setting; runs booked two cores and 8 GiB that used a core and a half and
# peaked at 2 GiB teach the class its CPU (1500) and its memory (`1.2 x 2 GiB + 128 MiB`,
# 2.75 GiB, below the setting) from even one run, whatever their number up to and past five.
# Catches a young class still held at the setting (or at a quarter of the host, 62.75 GiB),
# and a setting that outlives the history.
def test_the_first_run_takes_the_history_over_from_the_cold_size() raises:
    var tables = Tables()
    var end = exited(0, 2 * GIB, 15 * SEC)
    var jobs = runs(tables, "build", 5, "build", booked(2000, 8 * GIB), end)
    var next = queued("next", of_class("build", needs(0, 0)))
    var at_cold = booked(2000, 8 * GIB)
    var taught_counts = List[Int]()
    taught_counts.append(0)
    taught_counts.append(1)
    taught_counts.append(2)
    taught_counts.append(4)
    taught_counts.append(5)
    for count in taught_counts:
        var sizes = _cold_taught(_farm(), _head(jobs, count), at_cold)
        if count == 0:
            _books(sizes, next, 2000, 8 * GIB, "after 0 runs")
        else:
            _books(sizes, next, 1500, 11 * 256 * MIB, "after " + String(count) + " runs")


# Asserts that a run over the cold size raises the next booking of its class: a run stopped
# for memory at the 8 GiB cold booking (a contained job's limit is its booking) makes the next
# job book 16 GiB, twice the booking it died at; and two runs that peaked at 7 GiB (near the
# cold size, not at it) make the next book 8.75 GiB (`1.2 x 7 GiB + 128 MiB`, rounded up to
# 256 MiB). The CPU stays two cores. Catches a cold size that caps the class (it would be
# killed at 8 GiB on every run) and a kill that does not raise it.
def test_a_run_over_the_cold_size_raises_the_next_booking() raises:
    var tables = Tables()
    var killed = JobEnd.memory(Optional[Int32](), output(8 * GIB, 5 * SEC))
    var next = queued("next", of_class("big", needs(0, 0)))
    var kills = runs(tables, "killed", 1, "big", booked(2000, 8 * GIB), killed)
    var sizes = _cold_taught(_farm(), kills, booked(2000, 8 * GIB))
    _books(sizes, next, 2000, 16 * GIB)

    var near = exited(0, 7 * GIB, 5 * SEC)
    var heavy = runs(tables, "heavy", 2, "heavy", booked(2000, 8 * GIB), near)
    var after_heavy = _cold_taught(_farm(), heavy, booked(2000, 8 * GIB))
    var heavy_next = queued("next", of_class("heavy", needs(0, 0)))
    _books(after_heavy, heavy_next, 500, 35 * 256 * MIB)


# Asserts that a class's kill floor wins over a cold memory below it: with the setting at
# 4 GiB, a class killed at an 8 GiB booking books 16 GiB next, while another class of the same
# client books the cold 4 GiB (a kill raises its own class's floor, not every class of its
# client's), as does a class of another client. And that the cold size follows the largest host the engine knows: a setting of
# 8 GiB held at a 4 GiB host (of one core, so a quarter core) books 8 GiB and two cores once a
# 251 GiB host of 88 cores is known. And under the default
# (4 GiB), a class killed at a 16 GiB booking books 32 GiB next, with the cold 22 cores (a
# class with no CPU sample books the cold CPU). Catches a setting or the default overriding
# the floor a kill left, a kill that raises every class of its client, and a held value kept
# after a larger host appears.
def test_the_kill_floor_and_a_larger_host_win_over_the_cold_memory() raises:
    var tables = Tables()
    var killed = JobEnd.memory(Optional[Int32](), output(8 * GIB, 5 * SEC))
    var kills = runs(tables, "killed", 1, "big", booked(2000, 8 * GIB), killed)
    var low = ColdSize(2000, 4 * GIB)
    var sizes = _cold_taught(low, kills, booked(2000, 8 * GIB))
    var big = queued("big", of_class("big", needs(0, 0)))
    _books(sizes, big, 2000, 16 * GIB)
    var sibling = queued("sibling", of_class("fresh", needs(0, 0)))
    _books(sizes, sibling, 2000, 4 * GIB, "no floor from the client")
    var fresh = queued_by(
        Optional[String]("fresh"), "fresh", of_class("fresh", needs(0, 0))
    )
    _books(sizes, fresh, 2000, 4 * GIB)

    var growing = JobSizes.with_cold(_farm())
    set_bounds(growing, _one_host(1000, 4 * GIB))
    _books(growing, fresh, 250, 4 * GIB)
    set_bounds(growing, _farm_bounds())
    _books(growing, fresh, 2000, 8 * GIB)

    var killed_at_default = JobEnd.memory(Optional[Int32](), output(16 * GIB, 5 * SEC))
    var at_default = booked(22_000, 16 * GIB)
    var kills16 = runs(tables, "killed16", 1, "big16", at_default, killed_at_default)
    var after_default = _cold_taught(ColdSize.default(), kills16, at_default)
    var big16 = queued("big16", of_class("big16", needs(0, 0)))
    _books(after_default, big16, 22_000, 32 * GIB)


def _young_case(
    jobs: List[JobRecord],
    count: Int,
    next: JobRecord,
    cpu: UInt64,
    memory: UInt64,
) raises:
    """Asserts what the default books on a host of 8 cores and 4 GiB for `next` after the
    first `count` of `jobs`, each booked 2 cores and 4 GiB."""
    var sizes = JobSizes.new()
    set_bounds(sizes, _one_host(8000, 4 * GIB))
    for i in range(count):
        assert_true(
            observe(sizes, jobs[i], booked(2000, 4 * GIB)),
            String(jobs[i].id.as_str()) + " teaches a run",
        )
    _books(sizes, next, cpu, memory, "after " + String(count) + " runs")


# Asserts what the default books on a farm whose largest host has 4 GiB of bookable memory
# (8 cores), which the default reaches: a class with no runs books 2 cores (a quarter of the host) and the whole
# 4 GiB; a class with two runs that peaked at 1 GiB, or five, books what they used (their
# CPU, a core, and `1.2 x 1 GiB + 128 MiB`, 1.5 GiB), not the cold memory that is the host's.
# Catches a default that books more than the host, and a young class held at the cold memory.
def test_on_a_host_of_the_default_memory_a_cold_class_books_the_host_and_a_young_class_what_it_used() raises:
    var tables = Tables()
    var end = exited(0, GIB, 10 * SEC)
    var jobs = runs(tables, "small", 5, "small", booked(2000, 4 * GIB), end)
    var next = queued("next", of_class("small", needs(0, 0)))
    _young_case(jobs, 0, next, 2000, 4 * GIB)
    _young_case(jobs, 2, next, 1000, 6 * 256 * MIB)
    _young_case(jobs, 5, next, 1000, 6 * 256 * MIB)


# Asserts that a pass records in each allocation which history sized its job: `cold` for a
# job of a class with no runs that books nothing, and for one that names its CPU and leaves
# its memory to the history; none for a job that names both. Catches a placement that
# leaves `sized_from` unset (every start would then say `unknown`), and one that records a
# history for a job the history did not size.
#
# Over `sizes_pass`: the pass places the three jobs, `sized_from` names the history that
# sized each, and `log_sized` says one line for each job a history sized, none for the job
# that named both dimensions.
def test_a_pass_records_which_history_sized_each_placed_job() raises:
    var tables = Tables()
    var sizes = JobSizes.with_cold(_farm())
    set_bounds(sizes, _farm_bounds())
    var ids = List[String]()
    var classes = List[String]()
    var cpus = List[UInt64]()
    var memories = List[UInt64]()
    ids.append("sized")
    classes.append("t-sized")
    cpus.append(0)
    memories.append(0)
    ids.append("cpu-named")
    classes.append("t-cpu")
    cpus.append(1000)
    memories.append(0)
    ids.append("both-named")
    classes.append("t-both")
    cpus.append(1000)
    memories.append(GIB)
    for i in range(3):
        _ = tables.submit_with(ids[i].copy(), of_class(classes[i], needs(cpus[i], memories[i])))
    var placed = sizes_pass(tables, sizes, at(0))
    assert_equal(len(placed), 3)
    var sized_job = queued("sized", of_class("t-sized", needs(0, 0)))
    var cpu_job = queued("cpu-named", of_class("t-cpu", needs(1000, 0)))
    var both_job = queued("both-named", of_class("t-both", needs(1000, GIB)))
    assert_true(_from(sized_from(sizes, sized_job, Day(0)), SizedFrom.Cold))
    assert_true(_from(sized_from(sizes, cpu_job, Day(0)), SizedFrom.Cold))
    assert_false(Bool(sized_from(sizes, both_job, Day(0))))
    var log = PlaceLog.capturing()
    var logged = JobSizes.with_cold(_farm()).with_log(log.copy())
    set_bounds(logged, _farm_bounds())
    log_sized(logged, sized_job, host("a"), at(0))
    log_sized(logged, cpu_job, host("a"), at(0))
    log_sized(logged, both_job, host("a"), at(0))
    var lines = log.taken()
    assert_equal(len(lines), 2)
    assert_equal(
        lines[0],
        ' INFO a job the history sized was placed job=sized host=a class=t-sized sized_from="cold"',
    )
    assert_equal(
        lines[1],
        ' INFO a job the history sized was placed job=cpu-named host=a class=t-cpu sized_from="cold"',
    )


def _macs_at_4_gib() -> ColdMemoryOn:
    """A cold memory of 4 GiB for the jobs of `macos`."""
    var entries = OrderedMap[String, UInt64]()
    entries.insert("macos", 4 * GIB)
    return ColdMemoryOn.new(entries^)


def _macs_at_1_core() -> ColdCpuOn:
    """A cold CPU of one core for the jobs of `macos`."""
    var entries = OrderedMap[String, UInt64]()
    entries.insert("macos", 1000)
    return ColdCpuOn.new(entries^)


def _cold_on(id: String, class_: String, os: Optional[String]) raises -> JobRecord:
    """A job of class `class_`, with no runs, that books nothing and names `os` (none for
    `None`)."""
    var spec = of_class(class_, needs(0, 0))
    spec.constraints.os = os.copy()
    return queued(id, spec)


def _os_case(
    sizes: JobSizes, os: Optional[String], cpu: UInt64, memory: UInt64, msg: String
) raises:
    """Asserts what `sizes` books for a cold class whose job names `os`."""
    var job = _cold_on("cold", "build", os)
    _books(sizes, job, cpu, memory, msg)


# Asserts that a class with no runs of a job whose `os` the server names books that operating
# system's cold memory (4 GiB for `macos`), while a job of another `os` or of none books the
# server's (16 GiB), each with the server's cold CPU; that an operating system's memory above
# the largest host is held at that host's memory; and that a name is matched as the job gives
# it (`macOS` is not `macos`). Catches a per-system memory that reaches the Linux jobs (the
# farm's build hosts would then book a quarter of what they do), one that is not read, and one
# that books more than any host has.
def test_a_job_of_an_os_the_server_names_books_that_os_s_cold_memory() raises:
    var sizes = JobSizes.with_cold(_shared()).with_cold_memory_on(_macs_at_4_gib())
    set_bounds(sizes, _farm_bounds())
    _os_case(sizes, Optional[String]("macos"), 4000, 4 * GIB, "macos")
    _os_case(sizes, Optional[String]("linux"), 4000, 16 * GIB, "linux")
    _os_case(sizes, Optional[String](), 4000, 16 * GIB, "none")
    _os_case(sizes, Optional[String]("macOS"), 4000, 16 * GIB, "macOS")
    var huge_entries = OrderedMap[String, UInt64]()
    huge_entries.insert("macos", 512 * GIB)
    var held = JobSizes.with_cold(_shared()).with_cold_memory_on(ColdMemoryOn.new(huge_entries^))
    set_bounds(held, _farm_bounds())
    var job = _cold_on("cold", "build", Optional[String]("macos"))
    _books(held, job, 4000, HOST_MEMORY)
    assert_false(Bool(ColdMemoryOn().of("macos")))
    var of_macs = _macs_at_4_gib().of("macos")
    assert_true(Bool(of_macs) and of_macs.value() == 4 * GIB)


# Asserts that a class with no runs of a job whose `os` the server names in the cold CPU books
# that operating system's CPU (one core for `macos`), with the server's cold memory, or with
# the operating system's cold memory when that is set too; that a job of another `os`, of
# none, or of `macOS` books the server's four cores; that an operating system's CPU above a
# quarter of the largest host's cores books that quarter (22 cores on the farm's host), and
# one under a quarter core books a quarter core. Catches a per-system CPU that reaches the
# Linux jobs, one that is not read, one that takes the memory's place, and one that books
# more of a host than any class may.
def test_a_job_of_an_os_the_server_names_books_that_os_s_cold_cpu() raises:
    var sizes = JobSizes.with_cold(_shared()).with_cold_cpu_on(_macs_at_1_core())
    set_bounds(sizes, _farm_bounds())
    _os_case(sizes, Optional[String]("macos"), 1000, 16 * GIB, "macos")
    _os_case(sizes, Optional[String]("linux"), 4000, 16 * GIB, "linux")
    _os_case(sizes, Optional[String](), 4000, 16 * GIB, "none")
    _os_case(sizes, Optional[String]("macOS"), 4000, 16 * GIB, "macOS")
    var both = (
        JobSizes.with_cold(_shared())
        .with_cold_memory_on(_macs_at_4_gib())
        .with_cold_cpu_on(_macs_at_1_core())
    )
    set_bounds(both, _farm_bounds())
    var mac = _cold_on("cold", "build", Optional[String]("macos"))
    _books(both, mac, 1000, 4 * GIB)
    var linux = _cold_on("cold", "build", Optional[String]("linux"))
    _books(both, linux, 4000, 16 * GIB)
    var millis = List[UInt64]()
    var held_to = List[UInt64]()
    millis.append(200_000)
    held_to.append(22_000)
    millis.append(100)
    held_to.append(250)
    for i in range(len(millis)):
        var entries = OrderedMap[String, UInt64]()
        entries.insert("macos", millis[i])
        var held = JobSizes.with_cold(_shared()).with_cold_cpu_on(ColdCpuOn.new(entries^))
        set_bounds(held, _farm_bounds())
        _books(held, mac, held_to[i], 16 * GIB, String(millis[i]))
    assert_false(Bool(ColdCpuOn().of("macos")))
    var of_macs = _macs_at_1_core().of("macos")
    assert_true(Bool(of_macs) and of_macs.value() == 1000)


# Asserts that the first run of a `macos` class takes its CPU and memory over from the Mac's
# cold size: a class with no run books one core and 4 GiB, and after one run that used a core
# and a half and peaked at 2 GiB it books 1500 millicores and 2.75 GiB, not the Mac's cold
# CPU. Catches a per-system cold CPU that outlives the class's history.
def test_the_first_run_of_a_mac_class_takes_over_from_the_mac_s_cold_cpu() raises:
    var tables = Tables()
    var spec = of_class("build", needs(0, 0))
    spec.constraints.os = Optional[String]("macos")
    var end = exited(0, 2 * GIB, 15 * SEC)
    var run = ran(tables, "run-0", Optional[String](), spec^, booked(1000, 4 * GIB), end^)
    var sizes = (
        JobSizes.with_cold(_shared())
        .with_cold_memory_on(_macs_at_4_gib())
        .with_cold_cpu_on(_macs_at_1_core())
    )
    set_bounds(sizes, _farm_bounds())
    var next = _cold_on("next", "build", Optional[String]("macos"))
    _books(sizes, next, 1000, 4 * GIB)
    assert_true(observe(sizes, run, booked(1000, 4 * GIB)))
    _books(sizes, next, 1500, 11 * 256 * MIB)


def main() raises:
    test_a_class_with_no_runs_books_the_cold_size_the_server_sets()
    test_the_cold_size_is_held_at_the_largest_host()
    test_the_first_run_takes_the_history_over_from_the_cold_size()
    test_a_run_over_the_cold_size_raises_the_next_booking()
    test_the_kill_floor_and_a_larger_host_win_over_the_cold_memory()
    test_on_a_host_of_the_default_memory_a_cold_class_books_the_host_and_a_young_class_what_it_used()
    test_a_pass_records_which_history_sized_each_placed_job()
    test_a_job_of_an_os_the_server_names_books_that_os_s_cold_memory()
    test_a_job_of_an_os_the_server_names_books_that_os_s_cold_cpu()
    test_the_first_run_of_a_mac_class_takes_over_from_the_mac_s_cold_cpu()
    print("test_sizes_cold: PASS")
