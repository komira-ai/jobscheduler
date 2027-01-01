# =============================================================================
# test_sizes_cold_pass.mojo: what one pass of a `SchedPlacer` places of 40 queued jobs of 40 classes that have no runs and book nothing, under the cold size the engine is built with.
#
# Covers js_placer/placer.mojo (`with_cold_memory_on`, `with_cold_cpu_on`) and placer_passes.mojo; the port of the three tests of crates/js-sched-placer/src/sizes_cold_tests.rs that run on a `SchedPlacer`. The others of that file are in test_sizes_cold.mojo.
#
# Differences from Rust:
#
#   - The helpers are js_placer.testing_placer (`farm_placer`, `placer_of`, `host_on`, `pass_of`, `booked_of`).
#   - The cold memory and cold CPU of `macos` are built with `ColdMemoryOn.new` and `ColdCpuOn.new` over an `OrderedMap`.
# =============================================================================

from std.testing import assert_equal, assert_true

from clock import ManualClock
from js_placer.placer import SchedPlacer

from js_jobs import Booked, JobId, NewJob, ClientName
from js_placer import ColdCpuOn, ColdMemoryOn, ColdSize
from js_placer.testing import Tables, spec_of
from js_placer.testing_placer import GIB, booked_of, farm_placer, host_on, pass_of, placer_of
from js_placer.testing_sizes import booked, needs, of_class, submit
from js_sched.ordered import OrderedMap

def _farm() -> ColdSize:
    """The cold size this farm sets: two cores and 8 GiB."""
    return ColdSize(2000, 8 * GIB)


def _shared() -> ColdSize:
    """The cold size of the farm the Macs share: 4 cores and 16 GiB server-wide."""
    return ColdSize(4000, 16 * GIB)


def _macs_at_4_gib() -> ColdMemoryOn:
    var entries = OrderedMap[String, UInt64]()
    entries.insert("macos", 4 * GIB)
    return ColdMemoryOn.new(entries^)


def _macs_at_1_core() -> ColdCpuOn:
    var entries = OrderedMap[String, UInt64]()
    entries.insert("macos", 1000)
    return ColdCpuOn.new(entries^)


def _n2(n: Int) -> String:
    return ("0" if n < 10 else "") + String(n)


def _queue_forty(mut tables: Tables, os: Optional[String]) raises:
    """Queues 40 jobs of 40 classes with no runs that book nothing and name `os`."""
    for n in range(40):
        var spec = of_class("target-" + _n2(n), needs(0, 0))
        spec.constraints.os = os.copy()
        _ = tables.submit_with("job-" + _n2(n), spec^)


def _same(got: Booked, expected: Booked, label: String) raises:
    assert_true(got == expected, label)


# Behaviour: what one pass places on one farm host of 40 queued jobs of 40 classes that have
# no runs and book nothing: with the setting of two cores and 8 GiB, each is booked that and
# 31 are placed (31 x 8 GiB fits 251 GiB, 32 do not); without it, each is booked the default of
# 22 cores and 4 GiB and 4 are placed (4 x 22 cores fit the 88 cores at the CPU slack of 1.1,
# 5 do not). Catches an engine built without the setting, a default taken from the host's size,
# and a booking that is not held at a quarter of the host.
def test_a_pass_books_the_cold_size_the_engine_is_built_with() raises:
    var colds = List[ColdSize]()
    colds.append(_farm())
    colds.append(ColdSize.default())
    var placed = [31, 4]
    var each = List[Booked]()
    each.append(booked(2000, 8 * GIB))
    each.append(booked(22_000, 4 * GIB))
    for i in range(2):
        var tables = Tables()
        var placer = farm_placer(colds[i])
        for n in range(40):
            submit(tables, "job-" + _n2(n), "target-" + _n2(n))
        var ids = pass_of(placer, tables)
        assert_equal(len(ids), placed[i], "case " + String(i))
        _same(booked_of(tables, "job-00"), each[i], "case " + String(i))


# Behaviour: what one pass places on one Mac of 40 queued `macos` jobs of 40 classes that have
# no runs and book nothing, under a server-wide cold size of 4 cores and 16 GiB: without a cold
# memory for `macos`, each books 16 GiB and five fill the Mac's memory (5 x 16 GiB fits 88 GiB,
# 6 do not) whatever their CPU; with 4 GiB for `macos`, each books 4 GiB and seven are placed,
# held by the CPU (7 x 4 cores fit the 28 cores at the CPU slack of 1.1, 8 do not). Catches a
# placer whose engine is built without the operating system's memory.
def test_a_pass_on_a_mac_books_the_mac_s_cold_memory() raises:
    for i in range(2):
        var on = Optional[ColdMemoryOn]()
        var placed = 5
        var each = booked(4000, 16 * GIB)
        if i == 1:
            on = Optional[ColdMemoryOn](_macs_at_4_gib())
            placed = 7
            each = booked(4000, 4 * GIB)
        var tables = Tables()
        var placer = placer_of(_shared(), on^, Optional[ColdCpuOn]())
        host_on(placer, "macos", 28_000, 88 * GIB)
        _queue_forty(tables, Optional[String]("macos"))
        var ids = pass_of(placer, tables)
        assert_equal(len(ids), placed, "case " + String(i))
        _same(booked_of(tables, "job-00"), each, "case " + String(i))


def _queue_and_pass(placer: SchedPlacer[ManualClock], os: Optional[String]) raises -> Tuple[Int, Booked]:
    """Queues 40 jobs of 40 classes with no runs that book nothing and name `os`, runs one pass of `placer`, and gives how many it placed and what the first job booked."""
    var tables = Tables()
    _queue_forty(tables, os)
    var ids = pass_of(placer, tables)
    return (len(ids), booked_of(tables, "job-00"))


# Behaviour: what one pass places of 40 queued jobs of 40 classes that have no runs and book
# nothing, under a server-wide cold size of 4 cores and 16 GiB with one core and 4 GiB for
# `macos`. On one Mac (28 cores, 88 GiB): 22 `macos` jobs, each booked one core and 4 GiB,
# held by the memory (22 x 4 GiB fits 88 GiB, 23 do not; 22 cores are under the 30.8 the CPU
# slack of 1.1 allows), where the server-wide size alone places five and the cold memory alone
# seven. On one Linux host (88 cores, 251 GiB) the jobs that name no `os` book the server's 4
# cores and 16 GiB and 15 are placed (15 x 16 GiB fits 251 GiB, 16 do not), with the Mac's
# entries set or not. Catches a placer whose engine is built without the operating system's
# CPU, and Mac entries that change what a Linux host takes.
def test_a_pass_on_a_mac_with_its_cold_cpu_and_memory_places_more_than_five() raises:
    for i in range(3):
        var memory_on = Optional[ColdMemoryOn]()
        var cpu_on = Optional[ColdCpuOn]()
        var placed = 5
        var each = booked(4000, 16 * GIB)
        if i >= 1:
            memory_on = Optional[ColdMemoryOn](_macs_at_4_gib())
            placed = 7
            each = booked(4000, 4 * GIB)
        if i == 2:
            cpu_on = Optional[ColdCpuOn](_macs_at_1_core())
            placed = 22
            each = booked(1000, 4 * GIB)
        var placer = placer_of(_shared(), memory_on^, cpu_on^)
        host_on(placer, "macos", 28_000, 88 * GIB)
        var got = _queue_and_pass(placer, Optional[String]("macos"))
        assert_equal(got[0], placed, "mac case " + String(i))
        _same(got[1], each, "mac case " + String(i))
    for i in range(2):
        var memory_on = Optional[ColdMemoryOn]()
        var cpu_on = Optional[ColdCpuOn]()
        if i == 1:
            memory_on = Optional[ColdMemoryOn](_macs_at_4_gib())
            cpu_on = Optional[ColdCpuOn](_macs_at_1_core())
        var placer = placer_of(_shared(), memory_on^, cpu_on^)
        host_on(placer, "linux", 88_000, 251 * GIB)
        var got = _queue_and_pass(placer, Optional[String]())
        assert_equal(got[0], 15, "linux case " + String(i))
        _same(got[1], booked(4000, 16 * GIB), "linux case " + String(i))


def main() raises:
    test_a_pass_books_the_cold_size_the_engine_is_built_with()
    test_a_pass_on_a_mac_books_the_mac_s_cold_memory()
    test_a_pass_on_a_mac_with_its_cold_cpu_and_memory_places_more_than_five()
    print("test_sizes_cold_pass: PASS")
