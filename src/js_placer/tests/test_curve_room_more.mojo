# =============================================================================
# test_curve_room_more.mojo: the tables of the curve room, as the walks leave
# them: what a running job whose curve is above its host's cores is charged,
# what a job that named its CPU counts for, a job read with no class figure yet,
# the view `/metrics` reads and the pack limit of a curve host.
#
# The port of crates/js-sched-placer/src/curve_room_tests.rs: the tests
# a_running_jobs_charge_is_held_to_its_hosts_cores,
# a_job_that_named_its_cpu_counts_in_the_sum_for_its_life,
# a_read_job_with_no_class_figure_yet_is_charged_its_flat_number_for_62_s,
# the_view_counts_the_classes_and_names_the_peak_of_each_curve_host,
# the_view_under_shadow_counts_the_classes_and_names_no_host_peak,
# the_pack_limit_reads_the_fullest_point_of_a_curve_host and
# a_curve_host_is_held_to_the_stores_capacity_but_for_its_cpu. The other tests of
# the file are in test_curve_room.mojo and test_curve_room_book.mojo.
#
# Differences from the Rust tests: a placement is the text `job@host`; a loop
# over the hosts and the jobs is a helper that takes them as arguments.
# =============================================================================

from js_jobs import AllocationRecord, Capacity
from js_placer.curves import ClassChecks, CurveHosts, CurveSettings
from js_placer.engine import Engine
from js_placer.engine_curve import table_of
from js_placer.engine_hosts import curve_view, heard, host_up
from js_placer.engine_predict import take_refused
from js_placer.engine_walk import walk_jobs
from js_placer.room import OpenHost, Room
from js_placer.sizes_class import Curves
from js_placer.testing import Tables, at, host
from js_placer.testing_curve_room import (
    GIB,
    MIB,
    NOW_MS,
    aged,
    assert_texts,
    bursts,
    capped_shape,
    engine_in,
    job_of,
    jobs_of,
    live,
    mode,
    names_of,
    no_class,
    no_jobs,
    of,
    reading,
    table_total,
    teach_bursts,
    unstarted,
    walk,
)
from js_placer.testing_curves import burst_at, queued_of, teach
from js_sched.ordered import OrderedMap
from js_sched.refusal import RefusalKind
from js_types import HostId
from js_types.sched.usage import NodeLoad
from std.testing import assert_equal, assert_true


def _with_small(mut tables: Tables) raises -> Engine:
    # The packed host `a` (three jobs of 23 000 m, not started, `early` taught) and the host `s` of 16 cores and 64 GiB.
    var engine = engine_in(mode(Curves.On), CurveSettings(), names_of("a"))
    teach_bursts(engine, tables)
    for n in range(3):
        live(engine, "a", "fill-" + String(n), 23_000, no_class(), unstarted())
    host_up(engine, host("s"), capped_shape(16_000, 64 * GIB), at(0))
    return engine^


# Behaviour: a running job whose curve is above its host's cores is charged the host's cores at those points: a job of `early`
# allocated on `s` (16 cores) and not started is 16 000 m at its burst (20 to 24 s) and its quarter core elsewhere, and the sum
# peaks at 16 000 m at 20 000 ms. Catches a charge above the host's cores, which would keep every other job off the host past what
# the job can use.
def test_a_running_jobs_charge_is_held_to_its_hosts_cores() raises:
    var tables = Tables()
    var engine = _with_small(tables)
    var early = queued_of(tables, "model", "early")
    live(engine, "s", "s-early", 1_000, of(early), unstarted())
    # A walk learns the hosts' bounds, which a curve is held to, and builds the tables.
    _ = walk(engine, no_jobs(), names_of("a", "s"), NOW_MS)
    assert_equal(table_total(engine, "s", 19_999), UInt64(250))
    assert_equal(table_total(engine, "s", 20_000), UInt64(16_000))
    assert_equal(table_total(engine, "s", 24_000), UInt64(250))
    var peak = engine.book.tables.get(host("s")).value().peak()
    assert_equal(peak.total, UInt64(16_000))
    assert_equal(peak.at_ms, UInt64(20_000))


# Behaviour: a running job that named its CPU, or whose record is unread, is charged its flat number for its life, as a job that
# named its memory is, and not for 62 s only: on host `a` of 88 000 m, jobs of 20 000 m (unread, 10 min old), 30 000 m (unread, not
# started) and 100 000 m (unread, 10 min old, held to the host's cores) each count at 0, at 61 999 ms, at 62 000 ms and an hour
# ahead, the last two summing to the cores; a queued job that names 15 000 m and is placed counts its 15 000 m an hour ahead too.
# Catches a named CPU that drops out of the sum after 62 s.
def test_a_job_that_named_its_cpu_counts_in_the_sum_for_its_life() raises:
    var tables = Tables()
    var engine = engine_in(mode(Curves.On), CurveSettings(), names_of("a"))
    live(engine, "a", "named", 20_000, no_class(), aged(600_000))
    _ = walk(engine, no_jobs(), names_of("a"), NOW_MS)
    var aheads = List[UInt64]()
    aheads.append(0)
    aheads.append(61_999)
    aheads.append(62_000)
    aheads.append(3_600_000)
    for ahead in aheads:
        assert_equal(table_total(engine, "a", ahead), UInt64(20_000), String(ahead) + " ms ahead")
    live(engine, "a", "unstarted", 30_000, no_class(), unstarted())
    _ = walk(engine, no_jobs(), names_of("a"), NOW_MS)
    assert_equal(table_total(engine, "a", 3_600_000), UInt64(50_000))
    live(engine, "a", "huge", 100_000, no_class(), aged(600_000))
    _ = walk(engine, no_jobs(), names_of("a"), NOW_MS)
    assert_equal(table_total(engine, "a", 3_600_000), UInt64(138_000))
    var queued = job_of(tables, "queued-named", 15_000, 0)
    var fresh = engine_in(mode(Curves.On), CurveSettings(), names_of("a"))
    var done = walk(fresh, jobs_of(queued), names_of("a"), NOW_MS)
    assert_texts(done.placed_text(), names_of("queued-named@a"))
    assert_equal(table_total(fresh, "a", 3_600_000), UInt64(15_000))


# Behaviour: a table built before any walk has set the sizes' bounds (so no class can be read ahead) charges a running job whose
# record is read its booked flat number for the first 62 s and nothing after: on host `a`, jobs of 5000 m (10 s old) and 7000 m
# (10 min old) of the taught class `early` count 12 000 m at 0 and at 61 999 ms and 0 from 62 000 ms. Catches such a job charged for
# its life as an unread one is, or dropped from the sum at once.
def test_a_read_job_with_no_class_figure_yet_is_charged_its_flat_number_for_62_s() raises:
    var tables = Tables()
    var engine = engine_in(mode(Curves.On), CurveSettings(), names_of("a"))
    teach_bursts(engine, tables)
    var early = queued_of(tables, "of-early", "early")
    live(engine, "a", "young", 5_000, of(early), aged(10_000))
    live(engine, "a", "old", 7_000, of(early), aged(600_000))
    var table = table_of(engine, host("a"), at(NOW_MS))
    assert_equal(table.total_at(0), UInt64(12_000))
    assert_equal(table.total_at(61_999), UInt64(12_000))
    assert_equal(table.total_at(62_000), UInt64(0))
    assert_equal(table.total_at(3_600_000), UInt64(0))


# Behaviour: the view: the classes that book their curve (`early`, `late` and a class of 3 runs, every one with a kept run) and
# none flat, how many pass each check (the class of 3 runs is only calibrated), and the largest total of each curve host's sum as
# the last walk ended; and that it is none under `off`. Host `a` is read at 70 000 m over its newest window: its sum is its 60 000 m
# of jobs and the burst of 22 000 m of the one of `early` (82 000 m at 19 000 ms) with the reading's 9950 m above its jobs faded to
# 175 thousandths there (1742 m, rounded up), 83 742 m; `b`, unread, is 82 000 m. Catches a count that reads the checks for the
# curve, a check counted as another, and a peak that leaves the reading out.
def test_the_view_counts_the_classes_and_names_the_peak_of_each_curve_host() raises:
    var tables = Tables()
    var engine = bursts(tables, mode(Curves.On), CurveSettings(), names_of("a", "b"))
    teach(engine.sizes, tables, "young", 3, burst_at(20, 352, 140))
    heard(engine, host("a"), Optional[NodeLoad](reading(1, 0)), at(NOW_MS - 5_000))
    heard(engine, host("a"), Optional[NodeLoad](reading(2, 70_000)), at(NOW_MS))
    _ = walk(engine, no_jobs(), names_of("a", "b"), NOW_MS)
    var view = curve_view(engine).value().copy()
    assert_equal(view.curve_classes, UInt64(3))
    assert_equal(view.flat_classes, UInt64(0))
    var checks = ClassChecks(scored=2, shaped=2, calibrated=3, usable=2, all=2)
    assert_true(view.checks == checks, "the checks")
    assert_equal(len(view.host_peaks), 2)
    assert_equal(view.host_peaks.value_ref(0), UInt64(83_742))
    assert_equal(view.host_peaks.value_ref(1), UInt64(82_000))
    var off = engine_in(mode(Curves.Off), CurveSettings(), names_of("a"))
    assert_true(not Bool(curve_view(off)), "no view under off")


# Behaviour: the view under `shadow`: the same class counts as under `on` for the same history (`early`, `late` and a class of 3
# runs all have a curve), and no host peak, as nothing is booked by curve. Catches a view that is withheld under shadow, and a peak
# invented for a host that books flat.
def test_the_view_under_shadow_counts_the_classes_and_names_no_host_peak() raises:
    var tables = Tables()
    var engine = bursts(tables, mode(Curves.Shadow), CurveSettings(), names_of("a", "b"))
    teach(engine.sizes, tables, "young", 3, burst_at(20, 352, 140))
    _ = walk(engine, no_jobs(), names_of("a", "b"), NOW_MS)
    var view = curve_view(engine).value().copy()
    assert_equal(view.curve_classes, UInt64(3))
    assert_equal(view.flat_classes, UInt64(0))
    assert_equal(len(view.host_peaks), 0)


# Behaviour: the pack limit reads the fullest point of a curve host's sum, against a plain host: with the settings naming the
# fuller host alone as a curve host, the other booking flat, and the limit at 44 000 m (half of 88 cores), a curve host holding
# 21 000 m and a job of `early` (a burst of 22 000 m from 19 s) books 44 000 m at its fullest with a new job of 1000 m, within the
# limit, and the job (which names its CPU, so books no curve and is offered both hosts) goes to it, the fuller by its flat numbers
# (23 000 m against the 11 000 m of the plain host); with a new job of 1001 m the host's fullest point is 44 001 m, past the limit,
# and the job goes to the plain host. The same hosts in shadow place both jobs on the fuller one. Catches a pack limit that reads
# the sum of the flat numbers, and one off by a millicore.
def test_the_pack_limit_reads_the_fullest_point_of_a_curve_host() raises:
    _pack_limit("a", "b", 1_000, True)
    _pack_limit("a", "b", 1_001, False)
    _pack_limit("b", "a", 1_000, True)
    _pack_limit("b", "a", 1_001, False)


def _pack_limit(full: String, light: String, cpu: UInt64, goes_to_full: Bool) raises:
    var label = full + " full, " + String(cpu) + " m"
    var tables = Tables()
    var hosts = List[HostId]()
    hosts.append(host(full))
    var curve = CurveSettings()
    curve.hosts = CurveHosts(hosts^)
    var engine = engine_in(mode(Curves.On), curve^, names_of("a", "b"))
    teach_bursts(engine, tables)
    var early = queued_of(tables, "model", "early")
    live(engine, full, "full-fill", 21_000, no_class(), unstarted())
    live(engine, full, "full-run", 1_000, of(early), aged(1_000))
    live(engine, light, "light-fill", 10_000, no_class(), unstarted())
    var job = job_of(tables, "new", cpu, MIB)
    var placed = walk(engine, jobs_of(job), names_of("a", "b"), NOW_MS)
    var chosen = full if goes_to_full else light
    assert_texts(placed.placed_text(), names_of("new@" + chosen), label)

    var shadow = engine_in(mode(Curves.Shadow), CurveSettings(), names_of("a", "b"))
    live(shadow, full, "full-fill", 21_000, no_class(), unstarted())
    live(shadow, full, "full-run", 1_000, no_class(), unstarted())
    live(shadow, light, "light-fill", 10_000, no_class(), unstarted())
    var in_shadow = walk(shadow, jobs_of(job), names_of("a", "b"), NOW_MS)
    assert_texts(in_shadow.placed_text(), names_of("new@" + full), "shadow, " + String(cpu) + " m")


# Behaviour: what a curve host keeps of the store's capacity check: its CPU is no longer held to the store's figure (a host offering
# 1000 m of CPU takes a job of 2000 m that the curve fits) while its memory still is (a job of 8 GiB is refused by a host offering
# 4 GiB: as `memory-curve` under `on`, where the host's memory is judged by its sum from before its first reading, and as
# `booked-memory` in shadow), and in shadow the same host refuses the job of 2000 m by CPU (no `cpu-curve` and no placement).
# Catches a curve host that skips the whole ledger, one that still holds its CPU to the store's, and a host not read yet whose memory
# is judged by its flat bookings under `on`.
def test_a_curve_host_is_held_to_the_stores_capacity_but_for_its_cpu() raises:
    _capacity(Curves.On, True, "small")
    _capacity(Curves.On, False, "large")
    _capacity(Curves.Shadow, False, "small")
    _capacity(Curves.Shadow, False, "large")


def _capacity(curves: Curves, placed: Bool, which: String) raises:
    var label = String(curves) + " " + which
    var tables = Tables()
    var offer = OpenHost()
    offer.capacity = Optional[Capacity](
        Capacity(cpu_millis=1_000, memory_bytes=4 * GIB, disk_bytes=0, accelerators=0, open_files=None)
    )
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("a"), offer^)
    var queued = job_of(tables, "small", 2_000, GIB)
    if which == "large":
        queued = job_of(tables, "large", 500, 8 * GIB)
    var engine = engine_in(mode(curves), CurveSettings(), names_of("a"))
    engine.set_room(Room.of(open, List[AllocationRecord]()))
    heard(engine, host("a"), Optional[NodeLoad](), at(NOW_MS))
    var walked = walk_jobs(engine, jobs_of(queued), open, at(NOW_MS))
    assert_equal(len(walked[0]), 1 if placed else 0, label)
    var refused = take_refused(engine)
    var kind = RefusalKind.MemoryCurve if curves == Curves.On else RefusalKind.BookedMemory
    assert_equal(refused.count(host("a"), kind), UInt64(1 if which == "large" else 0), label)


def main() raises:
    test_a_running_jobs_charge_is_held_to_its_hosts_cores()
    test_a_job_that_named_its_cpu_counts_in_the_sum_for_its_life()
    test_a_read_job_with_no_class_figure_yet_is_charged_its_flat_number_for_62_s()
    test_the_view_counts_the_classes_and_names_the_peak_of_each_curve_host()
    test_the_view_under_shadow_counts_the_classes_and_names_no_host_peak()
    test_the_pack_limit_reads_the_fullest_point_of_a_curve_host()
    test_a_curve_host_is_held_to_the_stores_capacity_but_for_its_cpu()
    print("test_curve_room_more: PASS")
