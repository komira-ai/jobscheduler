# =============================================================================
# test_memory_per_second.mojo: a host's jobs summed second by second over the rest
# of their lives, under `--placement-curves on`: each job on a host is its class's
# curve at the age it will be there, and the host's sum adds them offset by
# offset, so compiles whose peaks come at different times are counted each at its
# own time.
#
# The port of crates/js-sched-placer/src/memory_per_second_tests.rs. The rig is
# the farm's, as the job service's ended runs recorded it: a host that books
# 219,119 MiB, whose reading shows 13,486 MiB beyond what its jobs hold, and two
# classes of compiles each taught the series of its own runs, a point every 16 s:
# `so`, the compile of one readme test (three runs of 1,152 to 1,248 s that hold
# about 5.8 GiB for most of their lives and rise to 9.5 to 10.1 GiB in their last
# three minutes), and `bench`, the compile of a benchmark's runner (two runs of
# 1,040 and 1,088 s of the same shape). Compiles of `so` run on the host, placed
# 50 s apart, each holding what the run it follows held at its age, the runs
# taken in turn. A compile of `bench` waits. No two of the compiles reach their
# late peaks together, so the host's sum at each offset is the sum of what each
# holds at its own age there, and the waiting compile is placed while that sum and
# its own curve fit, and refused only where they do not.
#
# Differences from Rust:
#
#   - The recorded runs are functions returning lists (`_so_a`, ...); `SO` and
#     `BENCH` are `_so()` and `_bench()`, lists of those lists.
#   - The host of the tests is a `_Host` struct.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Booked, JobRecord
from js_placer.engine import Engine
from js_placer.engine_memory import jobs_memory_heard
from js_placer.sizes_class import Curves
from js_placer.sizes_observe_on import observe
from js_placer.testing import at, host
from js_placer.testing_curves import memory_run_at, queued_of, run_booking
from js_placer.testing_memory import (
    BIG,
    MemoryRefusal,
    charged,
    hear,
    memory_refusal_at,
    naming,
    names_of,
    offer_a,
    open_of,
    placed_on,
    running,
    walk,
    world,
)
from js_sizing import GIB, MIB
from js_placer.testing import Tables
from js_sched.ordered import OrderedMap

comptime NOW_MS: UInt64 = 5_000_000
comptime ROOM: UInt64 = 219_119 * MIB
"""What host `a` books: its schedulable memory, as the farm's hosts booked it."""
comptime RESIDUAL_MIB: UInt64 = 13_486
"""What `a`'s reading shows beyond what its jobs hold, as the job service recorded it on the host the waiting compile was refused on."""
comptime EVERY: UInt32 = 16
"""The seconds of a point of the farm's memory series."""
comptime FLAT: UInt64 = 16 * GIB
"""What each job of `so` on `a` books flat."""


def _of(*values: Int) -> List[UInt32]:
    var out = List[UInt32]()
    for v in values:
        out.append(UInt32(v))
    return out^


def _so_a() -> List[UInt32]:
    return _of(
        753, 1377, 1440, 3649, 3655, 3706, 3719, 3908, 4919, 5160, 4965, 4970,
        4970, 4969, 4970, 4970, 4970, 4969, 4970, 4969, 4970, 4970, 4970, 5484,
        5497, 5059, 5063, 5021, 5020, 5068, 5339, 5552, 5572, 5574, 5630, 5664,
        5682, 5683, 5695, 5703, 5706, 5728, 5731, 5743, 5730, 5731, 5743, 5750,
        5778, 5786, 5795, 5795, 5801, 5839, 5840, 5840, 5840, 5839, 5862, 5850,
        5850, 5850, 5883, 6363, 7049, 6945, 7081, 7270, 7393, 7580, 7764, 7948,
        8062, 8558, 9065, 10364, 8872, 6,
    )


def _so_b() -> List[UInt32]:
    return _of(
        779, 868, 1470, 3735, 3735, 3772, 3784, 4041, 5074, 5246, 5049, 5055,
        5055, 5055, 5055, 5055, 5055, 5569, 5569, 5078, 5075, 5189, 5581, 5639,
        5649, 5724, 5755, 5767, 5780, 5791, 5824, 5827, 5829, 5829, 5829, 5832,
        5835, 5860, 5872, 5871, 5890, 5892, 5893, 5929, 5929, 5929, 5931, 5931,
        5932, 5950, 5918, 5917, 5917, 5917, 5917, 5931, 6401, 7372, 7588, 7588,
        7485, 7485, 7485, 7485, 7485, 7486, 7485, 7496, 7643, 7694, 8192, 8581,
        9315, 9962, 8757, 8694,
    )


def _so_c() -> List[UInt32]:
    return _of(
        763, 894, 1371, 1446, 2529, 3681, 3682, 3688, 3769, 3787, 4044, 4985,
        5217, 5020, 5026, 5026, 5026, 5026, 5026, 5026, 5540, 5102, 5050, 5049,
        5177, 5538, 5588, 5600, 5666, 5700, 5701, 5714, 5722, 5756, 5761, 5763,
        5764, 5764, 5768, 5788, 5799, 5802, 5823, 5826, 5839, 5862, 5862, 5862,
        5862, 5862, 5874, 5865, 5865, 5865, 5865, 6097, 7040, 7297, 7210, 7210,
        7210, 7210, 7210, 7210, 7252, 7375, 7499, 7977, 8358, 9151, 9765, 8459,
    )


def _bench_a() -> List[UInt32]:
    return _of(
        708, 1109, 1715, 2874, 3653, 3654, 3729, 3749, 3754, 4109, 5204, 5369,
        5295, 5550, 5929, 6124, 6803, 5977, 5983, 6278, 6475, 6476, 6478, 6478,
        6480, 6478, 6477, 6477, 6478, 6477, 6477, 6477, 6477, 6477, 6477, 6478,
        6478, 6477, 6478, 6478, 6477, 6478, 6478, 6478, 6478, 6477, 6478, 7068,
        7798, 7789, 7790, 7790, 7790, 7789, 7789, 7789, 7881, 8010, 8158, 8523,
        8809, 10353, 9930, 8854, 2,
    )


def _bench_b() -> List[UInt32]:
    return _of(
        699, 851, 1402, 2429, 3319, 3323, 3474, 3517, 3521, 3875, 4928, 5238,
        5017, 5020, 5020, 5021, 5020, 5020, 5546, 5096, 5052, 5047, 5048, 5192,
        5457, 5472, 5507, 5535, 5545, 5554, 5568, 5581, 5584, 5599, 5604, 5628,
        5632, 5647, 5649, 5663, 5665, 5684, 5694, 5699, 5699, 5699, 5710, 5710,
        5710, 5710, 5955, 6529, 6545, 6512, 6602, 6719, 6841, 6949, 7090, 7215,
        7330, 7470, 7615, 8225, 8542, 9920, 8482, 8436,
    )


def _so() -> List[List[UInt32]]:
    # The runs of `so`, in the order the compiles on `a` follow them.
    var out = List[List[UInt32]]()
    out.append(_so_a())
    out.append(_so_b())
    out.append(_so_c())
    return out^


def _bench() -> List[List[UInt32]]:
    # The runs of `bench`.
    var out = List[List[UInt32]]()
    out.append(_bench_a())
    out.append(_bench_b())
    return out^


def _held(run: List[UInt32], age_s: UInt64) -> UInt64:
    # What a compile following `run` holds `age_s` seconds old, in MiB; 0 once the run has ended.
    var point = Int(age_s // UInt64(EVERY))
    if point < len(run):
        return UInt64(run[point])
    return 0


def _largest_mean(runs: List[List[UInt32]], age_s: UInt64) -> UInt64:
    # A class's figure `age_s` seconds into its runs, in bytes: the largest, over the lengths the `runs` reach past that age, of the mean of what the runs at least that long held there (the runs weigh alike), each mean rounded to the nearest byte, half up.
    var point = Int(age_s // UInt64(EVERY))
    var longest_first = List[Int]()
    for n in range(len(runs)):
        var at_ = len(longest_first)
        for k in range(len(longest_first)):
            if len(runs[longest_first[k]]) < len(runs[n]):
                at_ = k
                break
        longest_first.insert(at_, n)
    var total = UInt64(0)
    var count = UInt64(0)
    var most = UInt64(0)
    for n in longest_first:
        if point >= len(runs[n]):
            break
        total += UInt64(runs[n][point]) * MIB
        count += 1
        var mean = (2 * total + count) // (2 * count)
        if mean > most:
            most = mean
    return most


def _teach(mut engine: Engine, mut tables: Tables) raises:
    # Teaches the engine's history `so` and `bench` their runs.
    var so = _so()
    var bench = _bench()
    for pass_ in range(2):
        var series = so.copy() if pass_ == 0 else bench.copy()
        var class_ = String("so") if pass_ == 0 else String("bench")
        for n in range(len(series)):
            var id = class_ + "-" + String(n)
            var job = memory_run_at(tables, id, class_, EVERY, series[n])
            assert_true(observe(engine.sizes, job, run_booking()), id)


def _ages(count: UInt64, apart: UInt64) -> List[UInt64]:
    # The ages of `count` compiles on `a` at `NOW_MS`, in seconds: placed `apart` seconds apart, the youngest `apart` seconds old.
    var out = List[UInt64]()
    for n in range(1, Int(count) + 1):
        out.append(apart * UInt64(n))
    return out^


struct _Host(Movable):
    # Host `a`, whose memory the walk judges by its charge, with compiles of `so` of `ages` running on it, the `n`th following run `n % 3` of the class and reporting what it held at its age, and the reading of `a` showing `RESIDUAL_MIB` beside them, both heard 1 s before `NOW_MS`; and one compile of `bench` queued.
    var engine: Engine
    var booked: List[Tuple[String, Booked]]
    var queued: JobRecord

    def __init__(out self, ages: List[UInt64]) raises:
        var w = world(Curves.On, naming(names_of("a")), names_of("a"), BIG)
        _teach(w.engine, w.tables)
        var model = queued_of(w.tables, "model", "so")
        var so = _so()
        self.booked = List[Tuple[String, Booked]]()
        var reports = OrderedMap[String, UInt64]()
        var used = UInt64(0)
        for n in range(len(ages)):
            var name = "so-on-a-" + (String("0") if n < 10 else String("")) + String(n)
            var on = running(
                w.engine, "a", name, Optional[JobRecord](model.copy()), FLAT, Optional[UInt64](ages[n] * 1_000)
            )
            self.booked.append(Tuple[String, Booked](String("a"), on^))
            var bytes = _held(so[n % 3], ages[n]) * MIB
            reports.insert(name^, bytes)
            used += bytes
        used += RESIDUAL_MIB * MIB
        hear(w.engine, "a", 1, used, NOW_MS - 1_000)
        jobs_memory_heard(w.engine, host("a"), reports, at(NOW_MS - 1_000))
        self.queued = queued_of(w.tables, "bench-next", "bench")
        var spare = Tables()
        self.engine = w^.split(spare)

    def walk(mut self) raises -> Tuple[List[String], Optional[MemoryRefusal]]:
        # Walks the queued compile over `a` at `NOW_MS`: where it was placed, and the `memory-curve` refusal of `a`.
        var open = open_of(offer_a(Optional[UInt64](ROOM)))
        var queued = List[JobRecord]()
        queued.append(self.queued.copy())
        var decided = walk(self.engine, queued, open, self.booked, NOW_MS)
        return Tuple[List[String], Optional[MemoryRefusal]](placed_on(decided), memory_refusal_at(self.engine, "a"))


def _fullest(ages: List[UInt64], bench: List[UInt32]) -> UInt64:
    # What the compiles of `ages` (in seconds), each following its run of `so`, and a compile of `bench` started now following `bench`, hold together at their fullest from now to their ends, in MiB, with the host's residual beside them.
    var so = _so()
    var most = UInt64(0)
    for t in range(2_000):
        var total = _held(bench, UInt64(t))
        for n in range(len(ages)):
            total += _held(so[n % 3], ages[n] + UInt64(t))
        if total > most:
            most = total
    return most + RESIDUAL_MIB


# Asserts the rig: 21 compiles of `so`, 50 s to 17.5 minutes old, hold 116,735 MiB now, so the
# reading shows 130,221 MiB; the most each still holds from now to its end sums to 210,637 MiB,
# but they never hold that together: with a compile of `bench` started now, the host holds at
# most 145,756 MiB (following `bench`'s first run) or 145,226 MiB (its second), well within the
# 219,119 MiB it books. Catches a rig whose numbers are not the ones the tests here reason from.
def test_twenty_one_compiles_never_hold_their_late_peaks_together() raises:
    var ages = _ages(21, 50)
    var so = _so()
    var now = UInt64(0)
    for n in range(len(ages)):
        now += _held(so[n % 3], ages[n])
    assert_equal(now, UInt64(116_735))
    assert_equal(now + RESIDUAL_MIB, UInt64(130_221))
    var peaks = UInt64(0)
    for n in range(len(ages)):
        var from_ = Int(ages[n] // UInt64(EVERY))
        var run = so[n % 3].copy()
        var most = UInt32(0)
        for p in range(from_, len(run)):
            if run[p] > most:
                most = run[p]
        peaks += UInt64(most)
    assert_equal(peaks, UInt64(210_637))
    var first = _fullest(ages, _bench_a())
    var second = _fullest(ages, _bench_b())
    assert_equal(first, UInt64(145_756))
    assert_equal(second, UInt64(145_226))
    assert_true(first * MIB < ROOM)
    assert_true(second * MIB < ROOM)


# Asserts a compile is placed beside compiles whose peaks come at different times, and that the
# sum it is placed by covers what the host then holds: each of the 21 compiles is its class's
# curve at the age it will be at each offset, and at least what it reports until its curve ends,
# and the host term what the reading shows beyond the reports, so the sum at offset 0 is the
# larger of each compile's curve and its report (11 of the 21 report more than their curve,
# which is the mean of the class's runs and not one run's figure), 125,840,304,811 bytes, with
# the residual's 13,486 MiB and the waiting compile's own 703.5 MiB at offset 0:
# 140,719,073,963 bytes, 3,434,785,451 bytes above the reading and that compile. The waiting
# compile's own curve fits beside them at every point, so the host's sum with it never goes above
# the 219,119 MiB it books. Before, each was charged at slot 0 the most its class's runs still
# held from its age to their ends, 224,123 MiB with the residual there, and the compile was
# refused as `memory-curve` at slot 0. Catches a running job's later peak charged at every offset
# before it, which counts the peaks of jobs that never hold them together, and a report lower
# than the curve that lowers a term (the sum at offset 0 would be the reading's 130,924.5 MiB).
def test_a_compile_is_placed_beside_compiles_whose_peaks_come_at_different_times() raises:
    var ages = _ages(21, 50)
    var a = _Host(ages)
    var walked = a.walk()
    assert_equal(len(walked[0]), 1)
    assert_equal(walked[0][0], "bench-next@a")
    assert_false(Bool(walked[1]))
    var held = charged(a.engine, "a")
    var so = _so()
    var jobs = UInt64(0)
    for n in range(len(ages)):
        var curve = _largest_mean(so, ages[n])
        var report = _held(so[n % 3], ages[n]) * MIB
        jobs += curve if curve > report else report
    assert_equal(jobs, UInt64(125_840_304_811))
    var beside = jobs + RESIDUAL_MIB * MIB + _largest_mean(_bench(), 0)
    assert_equal(held.total_at(0), beside)
    assert_equal(held.total_at(0), UInt64(140_719_073_963))
    assert_true(held.peak().total <= ROOM)


# Asserts the boundary on the same compiles placed closer: 30 of them, 35 s apart (35 s to 17.5
# minutes old), leave room for the waiting compile at every offset, so it is placed, and the sum
# with it is within the memory the host books. Catches a sum that refuses every compile beside a
# host full of others.
def test_thirty_compiles_leave_room_for_it_at_every_offset() raises:
    var a = _Host(_ages(30, 35))
    var walked = a.walk()
    assert_equal(len(walked[0]), 1)
    assert_equal(walked[0][0], "bench-next@a")
    assert_false(Bool(walked[1]))
    assert_true(charged(a.engine, "a").peak().total <= ROOM)


def _held_ahead(ages: List[UInt64], t: UInt64) -> UInt64:
    # What the compiles of `ages` (in seconds), each its class's curve at its own age, hold `t` seconds ahead, in bytes: each holds the largest, over the runs of `so` that reach its age then, of the mean of the runs at least that long, so a run that has ended no longer counts but the longer runs it was shorter than do. The readings' correction has faded by then (beyond 62 s). A compile holds at least what it reported (what the run it follows held at its age) for as long as its curve runs: where the largest mean is below that figure, the figure, and 0 once the curve has ended.
    var so = _so()
    var total = UInt64(0)
    for n in range(len(ages)):
        var curve = _largest_mean(so, ages[n] + t)
        if curve > 0:
            var report = _held(so[n % 3], ages[n]) * MIB
            total += curve if curve > report else report
    return total


struct _Over(Movable):
    var counted: UInt64
    var new: UInt64
    var at_ms: UInt64

    def __init__(out self, counted: UInt64, new: UInt64, at_ms: UInt64):
        self.counted = counted
        self.new = new
        self.at_ms = at_ms


def _first_point_over(ages: List[UInt64]) -> _Over:
    # Where a compile of `bench` started now first does not fit beside the compiles of `ages` at `ROOM`, by the model of the sum: its curve is a point of 16 s each, the largest mean of the runs of `bench` at least as long as one of them there. The first point whose figure above 0 is over the room beside the largest the compiles hold over it is the one: the figure the compiles hold there, the point's figure and the first offset, in milliseconds, at which they hold it.
    var every = UInt64(EVERY)
    var bench = _bench()
    var point = UInt64(0)
    while True:
        var from_ = point * every
        var new = _largest_mean(bench, from_)
        var best = UInt64(0)
        var best_at = from_
        for t in range(from_, from_ + every):
            var counted = _held_ahead(ages, t)
            if counted > best:
                best = counted
                best_at = t
        if new > 0 and best + new > ROOM:
            return _Over(best, new, best_at * 1_000)
        point += 1


# Asserts the failure case: 36 of the compiles, 25 s apart (25 s to 15 minutes old), hold about
# 200,000 MiB now, within the 219,119 MiB the host books, but their curves together reach the room
# well before their end: their sum, with the waiting compile's own curve, is over it from about
# 200 s ahead, where the compiles that began first reach their late peaks as the ones that began
# last reach their middles. So the compile is refused as `memory-curve`, not at offset 0 where it
# would fit, and the refusal names the sum there, the point's figure and the limit: the point of
# 192 s to 208 s, whose figure is 5156 MiB (the mean of the two runs of `bench` there), beside the
# 226,151,454,038 bytes the compiles hold at its largest, 206 s ahead, as the model above sums
# them, each compile the largest mean of its class's runs at least as long as one of them at its
# age (the mean of the three runs where all reach it, a longer run alone where it holds more), or
# what it reported where that is more, as 12 MiB of the sum there is: the refusal's correction.
# Catches a sum that lets a job past the offset where the jobs on the host, held point by point,
# fill it, one that refuses at offset 0 for a host that is full only later, and a report that is
# faded away or left out of the sum past 62 s.
def test_thirty_six_compiles_leave_no_room_for_it_where_their_sum_fills_the_host() raises:
    var a = _Host(_ages(36, 25))
    var walked = a.walk()
    assert_equal(len(walked[0]), 0)
    assert_true(Bool(walked[1]), "refused as memory-curve")
    var found = walked[1].value().copy()
    assert_equal(found.job, "bench-next")
    assert_equal(found.limit, ROOM)
    var expected = _first_point_over(_ages(36, 25))
    assert_equal(found.counted, expected.counted)
    assert_equal(found.new, expected.new)
    assert_equal(found.offset_ms, expected.at_ms)
    assert_equal(found.counted, UInt64(226_151_454_038))
    var so = _so()
    var curves = UInt64(0)
    for age in _ages(36, 25):
        curves += _largest_mean(so, age + found.offset_ms // 1_000)
    assert_equal(found.correction, Int128(found.counted - curves))
    assert_equal(found.correction, Int128(12 * MIB))


def main() raises:
    test_twenty_one_compiles_never_hold_their_late_peaks_together()
    test_a_compile_is_placed_beside_compiles_whose_peaks_come_at_different_times()
    test_thirty_compiles_leave_room_for_it_at_every_offset()
    test_thirty_six_compiles_leave_no_room_for_it_where_their_sum_fills_the_host()
    print("test_memory_per_second: PASS")
