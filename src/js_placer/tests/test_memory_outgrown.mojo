# =============================================================================
# test_memory_outgrown.mojo: a class whose live jobs outgrow everything its ended
# runs taught it, under `--placement-curves on`, on hosts judged by the memory
# sum: a job on a host is its class's curve from its own age (at each point the
# mean by run of the runs still running there, the runs that had ended left out),
# and a job that reports holding more or less than that is its report now, the
# difference fading over 62 s; a queued job is tested by its class's curve from
# age 0. No class-mate raises another job, and no margin or flat booking caps or
# lifts anything.
#
# The port of crates/js-sched-placer/src/memory_outgrown_tests.rs: the tests
# the_class_is_charged_and_booked_as_on_the_farm,
# a_burst_beside_jobs_that_outgrew_their_class_is_tested_by_the_class_s_curve,
# a_burst_is_charged_alike_whether_or_not_class_mates_elsewhere_report,
# the_jobs_of_the_burst_are_placed_each_charged_its_curve_from_age_0,
# a_young_job_that_outgrew_its_class_is_its_report_now_fading_to_its_curve,
# a_job_in_its_tail_is_its_report_now_fading_to_the_curve_of_the_runs_that_reached_its_age,
# a_job_that_outlived_every_run_is_its_report_or_its_flat_figure_for_life and
# a_class_mate_that_reports_more_raises_no_other_job.
#
# The rig is a farm's: one class of Mojo compiles, `sdk_exec`, whose 538 ended
# runs held at most 10.8 GiB, and which then began a group of compiles that grow
# to 19 to 22 GiB and had not ended 20 minutes in. Here the class is taught 64
# runs of that shape: 16 short runs of 50 s (a point a second: 512 MiB for 10 s,
# then 2,048 MiB) and 48 long runs of 704 s (8 s a point: 512 MiB for 8 s, 4,864
# MiB to their 128th second, then 9,504 MiB to their end, or 10,560 MiB for four
# of them). So a new job of the class is tested by 512 MiB for its first 8 s,
# 4,160 MiB to its 56th second, 4,864 MiB to its 128th and 9,592 MiB to its
# 704th, and it books 12,800 MiB flat. Three jobs of the large group run on host
# `b`, 364 to 390 s old, and report holding 16 GiB each. Host `a` books 219,119
# MiB and its reading shows 145,781 MiB in use.
#
# Differences from Rust:
#
#   - The rig is `testing_memory.mojo`'s; a tuple argument is separate arguments.
#   - `Engine::jobs_memory_heard` is `jobs_memory_heard(engine, host, reports, now)`
#     and `Engine::queued_memory` is `queued_memory(engine, job, booked, now)`.
#   - A walk's answer is a `_Walked` struct, and two of them are compared by `_same`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Booked, JobId, JobRecord
from js_placer.engine import Engine
from js_placer.engine_memory import jobs_memory_heard, queued_memory
from js_placer.memory_charge import HostCharge
from js_placer.sizes_class import Curves
from js_placer.sizes_observe_on import observe
from js_placer.testing import Tables, at, host
from js_placer.testing_curves import memory_run_at, queued_of, run_booking
from js_placer.testing_memory import (
    BIG,
    MemoryRefusal,
    assert_list,
    assert_refusal,
    bytes_list,
    charge,
    hear,
    memory_of,
    memory_refusal_at,
    ms_list,
    naming,
    names_of,
    offer_a,
    open_of,
    placed_on,
    running,
    same_refusal,
    walk,
    without_readings,
    world,
)
from js_sched.ordered import OrderedMap
from js_sizing import GIB, MIB, faded

# The farm time of the walks, in milliseconds.
comptime NOW_MS: UInt64 = 5_000_000
# What host `a` books: its schedulable memory, as the farm's host booked it.
comptime ROOM: UInt64 = 219_119 * MIB
# What `a`'s reading shows in use before the burst.
comptime USED: UInt64 = 145_781 * MIB
# What each large job of the class on `b`, and the job that outgrew its class on `a`, reports.
comptime LARGE: UInt64 = 16 * GIB
# How many jobs of the class the burst queues: ten more than `a` takes.
comptime BURST: Int = 40
# How many of them `a` takes: 22 at 9,592 MiB hold 211,024 MiB, within the 219,119 MiB it books.
comptime TAKEN: Int = 22
# What a new job of the class is tested by from its 128th second to its 704th: the long runs' mean there.
comptime TAIL_MIB: UInt64 = 9_592
# What a job 200 s old is charged to its 704th second, the long runs' mean there.
comptime PEAK_MIB: UInt64 = 9_592
# What a queued job of the class is tested by over its 8th to 56th second.
comptime GROWN_MIB: UInt64 = 4_160
# What a queued job of the class is tested by over its 56th to 128th second: the long runs alone.
comptime LONG_MIB: UInt64 = 4_864


def _large_ages() -> List[UInt64]:
    # The ages of the large jobs on `b` at `NOW_MS`, in milliseconds.
    var out = List[UInt64]()
    out.append(390_000)
    out.append(372_000)
    out.append(364_000)
    return out^


def _long_run(peak: UInt32) -> List[UInt32]:
    # The series of a long run, 8 s a point over 704 s: 512 MiB, then 4,864 MiB to 128 s, then `peak` MiB.
    var out = List[UInt32]()
    out.append(512)
    for _ in range(15):
        out.append(4_864)
    for _ in range(72):
        out.append(peak)
    return out^


def _teach(mut engine: Engine, mut tables: Tables) raises:
    # Teaches the engine's history `sdk_exec`: 44 long runs, the four large long runs, then the 16 short ones.
    var short = List[UInt32]()
    for _ in range(10):
        short.append(512)
    for _ in range(40):
        short.append(2_048)
    for n in range(64):
        var every = UInt32(8)
        var points = List[UInt32]()
        if n < 44:
            points = _long_run(9_504)
        elif n < 48:
            points = _long_run(10_560)
        else:
            every = 1
            points = short.copy()
        var id = "sdk-" + (String("0") if n < 10 else String("")) + String(n)
        var job = memory_run_at(tables, id, "sdk_exec", every, points)
        assert_true(observe(engine.sizes, job, run_booking()), id)


def _job_id(group: String, n: Int) -> String:
    # The id of the job numbered `n` of `group`.
    return group + "-" + String(n)


def _flat() raises -> UInt64:
    # What a job of the class books flat: the memory a walk in mode `off` gives it.
    var off = world(Curves.Off, naming(names_of("a")), names_of("a"), BIG)
    _teach(off.engine, off.tables)
    var probe = queued_of(off.tables, "probe", "sdk_exec")
    var open = open_of(offer_a(Optional[UInt64]()))
    var queued = List[JobRecord]()
    queued.append(probe^)
    var decided = walk(off.engine, queued, open, List[Tuple[String, Booked]](), NOW_MS)
    return memory_of(decided[0].booked)


def _faded_to(correction: Int64, ms: UInt64) -> UInt64:
    # `correction` faded to `ms` ahead, as the sum fades it, in bytes.
    return UInt64(faded(correction, ms))


def _no_booked() -> List[Tuple[String, Booked]]:
    return List[Tuple[String, Booked]]()


struct _Walked(Copyable, Movable):
    # What a walk did: the placements, and the refusal of the host with its offset and correction.
    var placed: List[String]
    var refused: Optional[MemoryRefusal]

    def __init__(out self, var placed: List[String], var refused: Optional[MemoryRefusal]):
        self.placed = placed^
        self.refused = refused^


def _same(a: _Walked, b: _Walked) -> Bool:
    if len(a.placed) != len(b.placed):
        return False
    for n in range(len(a.placed)):
        if a.placed[n] != b.placed[n]:
            return False
    return same_refusal(a.refused, b.refused)


struct _Farm(Movable):
    # Hosts `a` (whose memory the walk judges by its mean charge) and `b`, the class taught, and the large jobs of the class running on `b`, reporting `LARGE` each 1 s before `NOW_MS` when `reported`.
    var engine: Engine
    var tables: Tables
    var model: JobRecord
    # What a job of the class books flat.
    var flat: UInt64

    def __init__(out self, reported: Bool) raises:
        var w = world(Curves.On, naming(names_of("a")), names_of("a", "b"), BIG)
        _teach(w.engine, w.tables)
        var model = queued_of(w.tables, "model", "sdk_exec")
        var flat = _flat()
        var ages = _large_ages()
        var large = List[String]()
        for n in range(len(ages)):
            var name = _job_id("large", n)
            _ = running(w.engine, "b", name, Optional[JobRecord](model.copy()), flat, Optional[UInt64](ages[n]))
            large.append(name^)
        self.model = model^
        self.flat = flat
        self.tables = Tables()
        self.engine = w^.split(self.tables)
        if reported:
            self.report("b", large, LARGE, NOW_MS - 1_000)

    def report(mut self, on: String, names: List[String], bytes: UInt64, at_ms: UInt64) raises:
        # The jobs `names` report holding `bytes` each, in a beat of `on` heard at `at_ms`.
        var memory = OrderedMap[String, UInt64]()
        for name in names:
            memory.insert(name.copy(), bytes)
        jobs_memory_heard(self.engine, host(on), memory, at(at_ms))

    def keep_a_job_of_nothing(mut self) raises:
        # Host `a` runs a job of nothing (no class, no memory booked) that started 10 s before the walk, so its reading saw a job and counts in full: with no job in it, the reading would be the host's own memory and never raise the sum.
        _ = running(self.engine, "a", "keeper", Optional[JobRecord](), 0, Optional[UInt64](10_000))

    def queue(mut self, from_: Int, to: Int) raises -> List[JobRecord]:
        # The queued jobs `new-<from_>` to `new-<to - 1>` of the class.
        var out = List[JobRecord]()
        for n in range(from_, to):
            out.append(queued_of(self.tables, _job_id("new", n), "sdk_exec"))
        return out^

    def walk(mut self, queued: List[JobRecord], booked: List[Tuple[String, Booked]]) raises -> _Walked:
        # Walks `queued` over `a`, its room holding `booked`, at `NOW_MS`: the placements and the `memory-curve` refusal of `a`, with its offset in milliseconds and the correction there.
        var open = open_of(offer_a(Optional[UInt64](ROOM)))
        var decided = walk(self.engine, queued, open, booked, NOW_MS)
        return _Walked(placed_on(decided), memory_refusal_at(self.engine, "a"))

    def charge_now(mut self, booked: List[Tuple[String, Booked]]) raises -> HostCharge:
        # `a`'s charge as a walk at `NOW_MS` that places nothing finds it, its room holding `booked`.
        var walked = self.walk(List[JobRecord](), booked)
        assert_equal(len(walked.placed), 0)
        return charge(self.engine, "a").value().copy()


def _mib_list(*values: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    for v in values:
        out.append(v * MIB)
    return out^


def _grid() -> List[UInt64]:
    return ms_list(0, 7_999, 8_000, 55_999, 56_000, 127_999, 128_000, 703_999, 704_000)


def _curve_mib() -> List[UInt64]:
    return _mib_list(512, 512, GROWN_MIB, GROWN_MIB, LONG_MIB, LONG_MIB, TAIL_MIB, TAIL_MIB, 0)


# Asserts the rig: the class books 12,800 MiB flat, as the farm's did, and a new job is tested by
# its curve from age 0, with no margin and the flat booking capping none of it: 512 MiB for its
# first 8 s, 4,160 MiB to its 56th second, 4,864 MiB to its 128th, 9,592 MiB to its 704th and
# nothing after. Catches a rig whose numbers are not the ones the tests here reason from, and a
# curve that takes a margin, the flat booking, or the runs that ended as holding 0.
def test_the_class_is_charged_and_booked_as_on_the_farm() raises:
    var farm = _Farm(False)
    var flat = farm.flat
    assert_equal(flat, 12_800 * MIB)
    assert_equal(len(farm.walk(List[JobRecord](), _no_booked()).placed), 0)
    var fresh = queued_memory(farm.engine, farm.model, flat, at(NOW_MS))
    var grid = _grid()
    var expected = _curve_mib()
    for n in range(len(grid)):
        assert_equal(fresh.value_at(grid[n]), expected[n])
    assert_true(TAIL_MIB * MIB < flat and flat < LARGE)


def _burst(reported: Bool) raises -> Tuple[_Walked, _Walked]:
    # What a burst of `BURST` queued jobs of the class does to `a` in two walks, the first at `NOW_MS` beside the reading of `USED`, the second, with the jobs the first placed started 9 s before it and reporting 512 MiB each (what a compile of the class holds in its first seconds) and `a`'s reading risen by as much, queuing the jobs the first did not place: the jobs each walk placed, and the refusal of each. In the first, `a` runs a job of nothing that the reading saw, so the reading counts in full beside the burst. The large jobs on `b` report holding `LARGE` when `reported`.
    var farm = _Farm(reported)
    farm.keep_a_job_of_nothing()
    hear(farm.engine, "a", 1, USED, NOW_MS - 1_000)
    var first_queue = farm.queue(0, BURST)
    var first = farm.walk(first_queue, _no_booked())

    var again = _Farm(reported)
    var started = len(first.placed)
    var names = List[String]()
    var booked = List[Tuple[String, Booked]]()
    for n in range(started):
        var name = _job_id("new", n)
        var on = running(
            again.engine, "a", name, Optional[JobRecord](again.model.copy()), again.flat, Optional[UInt64](9_000)
        )
        booked.append(Tuple[String, Booked](String("a"), on^))
        names.append(name^)
    again.report("a", names, 512 * MIB, NOW_MS - 500)
    var risen = USED + UInt64(started) * 512 * MIB
    hear(again.engine, "a", 2, risen, NOW_MS - 500)
    var second_queue = again.queue(started, BURST)
    var second = again.walk(second_queue, booked)
    return Tuple[_Walked, _Walked](first^, second^)


def _burst_refusal() -> MemoryRefusal:
    # The refusal of `new-22` at offset 128 000 ms: the 22 jobs counted at 9,592 MiB each, 9,592 MiB new.
    return MemoryRefusal(_job_id("new", TAKEN), UInt64(TAKEN) * TAIL_MIB * MIB, TAIL_MIB * MIB, ROOM, 128_000, 0)


# Asserts the burst is tested by its class's curve against jobs charged their curves: the first
# walk places 22 jobs and refuses the 23rd, `new-22`, at offset 128 000 ms (its 128th second,
# where the class grows to 9,592 MiB: counted 211,024 MiB, which is 22 times 9,592 MiB with the
# reading faded out of the sum there, and new 9,592 MiB, so 220,616 MiB is above the 219,119 MiB
# `a` books; it then holds `a`, so the jobs behind it are not tried there); the second walk, with
# the 22 started 9 s before and reporting 512 MiB each (their report replacing their figure now,
# the reading netted of it, so nothing is counted twice), places none: the job tried fits its 56th
# to 128th second beside the 22 (4,864 MiB beside 211,024 MiB) and is refused at its 128th, at
# offset 128 000 ms, with the same figures as in the first walk: the 22 are counted at the same
# 9,592 MiB whatever their age. The large jobs of the class on `b`, reporting 16 GiB, change none
# of it: no class-mate raises another job. Catches a class floor or a margin kept in the sum, the
# short runs that had ended counted as 0 beside the long runs still running (30 placed, which
# count 287,760 MiB once past the short runs' end), a job charged what a class-mate on another
# host reports, and a reading netted of figures its jobs do not hold.
def test_a_burst_beside_jobs_that_outgrew_their_class_is_tested_by_the_class_s_curve() raises:
    var both = _burst(True)
    var first = both[0].copy()
    var second = both[1].copy()
    assert_equal(len(first.placed), TAKEN)
    for n in range(TAKEN):
        assert_equal(first.placed[n], _job_id("new", n) + "@a")
    var counted = UInt64(TAKEN) * TAIL_MIB * MIB
    assert_refusal(first.refused, Optional[MemoryRefusal](_burst_refusal()))
    assert_equal(counted, 211_024 * MIB)
    assert_true(counted + TAIL_MIB * MIB > ROOM)
    assert_true(counted + LONG_MIB * MIB <= ROOM)
    assert_equal(len(second.placed), 0)
    assert_refusal(second.refused, Optional[MemoryRefusal](_burst_refusal()))


# Asserts the burst with no report from `b` is charged the same figures as the burst with the
# large jobs reporting: the class's curve decides it, whatever a class-mate on another host
# holds. Catches a sum that reads reports from jobs of other hosts.
def test_a_burst_is_charged_alike_whether_or_not_class_mates_elsewhere_report() raises:
    var quiet = _burst(False)
    var loud = _burst(True)
    assert_true(_same(quiet[0], loud[0]))
    assert_true(_same(quiet[1], loud[1]))


# Asserts the sum the burst leaves on `a`: the 22 jobs, each counted by its curve from age 0
# whatever the reading, so at each offset the jobs alone hold 22 times what every run held (512
# MiB for 8 s), what the runs still running held (4,160 MiB to 56 s, 4,864 MiB to 128 s) and their
# 9,592 MiB to the 704th second, and nothing after; and the reading's 145,781 MiB (`a` runs a job
# of nothing that the reading saw, so it counts in full) is the host term beside them, 145,781 MiB
# at offset 0 and none from 62 s. Catches a placement counted by any curve but the class's, the
# runs' later peak charged from the first second (9,592 MiB at offset 0), a long run's growth
# averaged with the short runs that had ended counted 0, and a sum that drops a placement's curve.
def test_the_jobs_of_the_burst_are_placed_each_charged_its_curve_from_age_0() raises:
    var farm = _Farm(True)
    farm.keep_a_job_of_nothing()
    hear(farm.engine, "a", 1, USED, NOW_MS - 1_000)
    var queued = farm.queue(0, BURST)
    var walked = farm.walk(queued, _no_booked())
    assert_equal(len(walked.placed), TAKEN)
    assert_true(Bool(walked.refused))
    var held = charge(farm.engine, "a").value().copy()
    var grid = _grid()
    var expected = _curve_mib()
    var many = UInt64(TAKEN)
    for n in range(len(grid)):
        assert_equal(without_readings(held, grid[n]), many * expected[n])
    assert_equal(held.total_at(0), many * 512 * MIB + USED)
    assert_equal(held.correction_at(62_000), Int64(0))
    assert_true(held.peak().total <= ROOM)


def _charged_at(age_ms: Optional[UInt64], report: Optional[UInt64], offsets_ms: List[UInt64]) raises -> List[UInt64]:
    # The term of the job `one`, `age_ms` old (none: placed and not started), on `a` at each of `offsets_ms` ahead, when it reports `report` bytes (a beat of `a` 1 s before the walk), beside the large jobs on `b`.
    var farm = _Farm(True)
    var booked = running(
        farm.engine, "a", "one", Optional[JobRecord](farm.model.copy()), farm.flat, age_ms
    )
    hear(farm.engine, "a", 1, USED, NOW_MS - 1_000)
    if report:
        var names = List[String]()
        names.append("one")
        farm.report("a", names, report.value(), NOW_MS - 1_000)
    var on = List[Tuple[String, Booked]]()
    on.append(Tuple[String, Booked](String("a"), booked^))
    var held = farm.charge_now(on)
    var job = JobId.parse("one")
    var out = List[UInt64]()
    for ms in offsets_ms:
        out.append(held.job_at(job, ms).value())
    return out^


# Asserts a young job that reports more than its class's curve is its report now, fading to the
# curve over 62 s: a job 8 s old reporting 16 GiB is 16 GiB now and, from its curve (4,160 MiB for
# 48 s, 4,864 MiB for 72 s, 9,592 MiB for 576 s, nothing after) plus the excess faded. Catches a
# report carried at every offset, as if the job outlived its class's runs, or by the share of the
# runs still running, and one dropped for the class's curve.
def test_a_young_job_that_outgrew_its_class_is_its_report_now_fading_to_its_curve() raises:
    var ms = ms_list(0, 20_000, 62_000, 119_999, 120_000, 695_999, 696_000)
    var young = _charged_at(Optional[UInt64](8_000), Optional[UInt64](LARGE), ms)
    var excess = Int64(LARGE - GROWN_MIB * MIB)
    var at_20 = GROWN_MIB * MIB + _faded_to(excess, 20_000)
    var curve = bytes_list(
        LARGE, at_20, LONG_MIB * MIB, LONG_MIB * MIB, TAIL_MIB * MIB, TAIL_MIB * MIB, 0
    )
    assert_list(young, curve)


# Asserts a job in its tail that reports more than its class's curve is its report now, fading to
# the curve: a job 200 s old reporting 16 GiB is 16 GiB now and the long runs' 9,592 MiB plus the
# excess faded to the 504th second, where they end, and nothing after; the 1 GiB it reports beside
# 9,592 MiB lowers it the same way (1 GiB now, 9,592 MiB less the shortfall faded after). Catches a
# report that lifts a job only at age 0, a curve held to the flat booking, and a correction that
# ends too early or too late.
def test_a_job_in_its_tail_is_its_report_now_fading_to_the_curve_of_the_runs_that_reached_its_age() raises:
    var ms = ms_list(0, 20_000, 62_000, 503_999, 504_000)
    var peak = PEAK_MIB * MIB
    var over = Int64(LARGE - peak)
    var old = _charged_at(Optional[UInt64](200_000), Optional[UInt64](LARGE), ms)
    assert_list(old, bytes_list(LARGE, peak + _faded_to(over, 20_000), peak, peak, 0))
    var under = Int64(peak - GIB)
    var small = _charged_at(Optional[UInt64](200_000), Optional[UInt64](GIB), ms)
    var lowered = UInt64(Int64(peak) + faded(-under, 20_000))
    assert_list(small, bytes_list(GIB, lowered, peak, peak, 0))


# Asserts a job that has outlived every kept run of its class is its report now when it has one,
# fading to its class's flat figure (the mean of its last 32 peaks, 5,908 MiB: 12 runs of 9,504,
# four of 10,560 and 16 of 2,048 MiB, not the 12,800 MiB it books), and the flat figure for as
# long as it runs when it reports nothing: at 62 s and after, the report faded away, it is still
# 5,908 MiB. Catches an outlived job charged nothing once 62 s have passed, its booking, or a
# report that stops where its class's runs stopped.
def test_a_job_that_outlived_every_run_is_its_report_or_its_flat_figure_for_life() raises:
    var ms = ms_list(0, 20_000, 61_999, 62_000, 1 << 40)
    var flat = 5_908 * MIB
    var over = Int64(LARGE - flat)
    var reported = _charged_at(Optional[UInt64](710_000), Optional[UInt64](LARGE), ms)
    var expected = bytes_list(
        LARGE, flat + _faded_to(over, 20_000), flat + _faded_to(over, 61_999), flat, flat
    )
    assert_list(reported, expected)
    assert_list(_charged_at(Optional[UInt64](710_000), Optional[UInt64](), ms), bytes_list(flat, flat, flat, flat, flat))


# Asserts a class-mate's report raises no other job: two jobs 200 s old on `a`, one reporting
# 16 GiB and one reporting nothing, are 16,384 MiB now and 9,592 MiB (its class's curve) from the
# same age; the second is 9,592 MiB to its 504th second and nothing after. Catches a class floor
# that raises every job of a class to its largest live report.
def test_a_class_mate_that_reports_more_raises_no_other_job() raises:
    var farm = _Farm(True)
    var booked = List[Tuple[String, Booked]]()
    for name in names_of("one", "two"):
        var on = running(
            farm.engine, "a", name, Optional[JobRecord](farm.model.copy()), farm.flat, Optional[UInt64](200_000)
        )
        booked.append(Tuple[String, Booked](String("a"), on^))
    hear(farm.engine, "a", 1, USED, NOW_MS - 1_000)
    farm.report("a", names_of("two"), LARGE, NOW_MS - 1_000)
    var held = farm.charge_now(booked)
    assert_equal(held.job_at(JobId.parse("two"), 0).value(), LARGE)
    assert_equal(held.job_at(JobId.parse("one"), 0).value(), PEAK_MIB * MIB)
    assert_equal(held.job_at(JobId.parse("one"), 503_999).value(), PEAK_MIB * MIB)
    assert_equal(held.job_at(JobId.parse("one"), 504_000).value(), UInt64(0))


def main() raises:
    test_the_class_is_charged_and_booked_as_on_the_farm()
    test_a_burst_beside_jobs_that_outgrew_their_class_is_tested_by_the_class_s_curve()
    test_a_burst_is_charged_alike_whether_or_not_class_mates_elsewhere_report()
    test_the_jobs_of_the_burst_are_placed_each_charged_its_curve_from_age_0()
    test_a_young_job_that_outgrew_its_class_is_its_report_now_fading_to_its_curve()
    test_a_job_in_its_tail_is_its_report_now_fading_to_the_curve_of_the_runs_that_reached_its_age()
    test_a_job_that_outlived_every_run_is_its_report_or_its_flat_figure_for_life()
    test_a_class_mate_that_reports_more_raises_no_other_job()
    print("test_memory_outgrown: PASS")
