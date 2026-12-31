# =============================================================================
# test_sizes_profile_bound.mojo: the bound on the bytes the profiles hold: what
# a class counts, which classes go once the profiles pass it, and that a flood
# of classes of one run inside it evicts nothing.
#
# Ported from crates/js-sched-placer/src/sizes_profile_bound_tests.rs
# All four tests of that file are here, as it stands with komira-ai/jobscheduler#1597: the
# budget (`ProfileBudget`) replaces the fixed `PROFILE_BYTES`. The tests of the budget and of
# the classes in use are in test_sizes_profile_budget.mojo, test_sizes_profile_named.mojo and
# test_sizes_profile_use.mojo.
#
# Differences from the Rust code:
#   - `classes.bound` is the public field `bound` of `Classes`, `classes.bytes()`
#     is `byte_count()`, and the by-end index of Rust's `by_end` set is read
#     through `by_end_index()`, a list of (end of last run, key) copies in index
#     order.
#   - `Profiles::learn` with its closure is the pair `learn_take` and
#     `learn_put` the caller wraps its change in.
#   - `classes.map.keys()` is `classes.keys()`; a class is read by `get`, which
#     answers a copy.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_placer.sizes_base import key_of
from js_placer.sizes_class import ClassProfile, Curves
from js_placer.sizes_observe_on import observe
from js_placer.sizes_profile import Profiles
from js_placer.sizes_profile_bound import Classes, ProfileBudget, class_bytes
from js_placer.testing import Tables
from js_placer.testing_profile import bk, class_of, cpu_series, memory_series, run_with, sizes_with
from js_jobs import JobRecord
from js_sizing import Basis, CHECK_RUNS, Cfg, Instance, Key, MAX_RUNS, PlatformClass, RunSeries, Shape
from js_placer.sizes import JobSizes
from js_types import CpuSeries, MemorySeries


def _u16s(value: UInt16, count: Int) -> List[UInt16]:
    var out = List[UInt16]()
    for _ in range(count):
        out.append(value)
    return out^


def _u32s(value: UInt32, count: Int) -> List[UInt32]:
    var out = List[UInt32]()
    for _ in range(count):
        out.append(value)
    return out^


def _padded(n: Int, width: Int) -> String:
    var text = String(n)
    while text.byte_length() < width:
        var joined = "0" + text
        text = joined^
    return text^


# The key of the class of hash `n`.
def _key(n: UInt64) -> Key:
    return Key(
        Instance("kbf"),
        PlatformClass("linux/x86_64"),
        Basis.Cgroup,
        Shape(n),
        Optional[Cfg](),
    )


# A class that has learned nothing and whose last run ended at `ended_ms`.
def _ended(ended_ms: UInt64) -> ClassProfile:
    var class_ = ClassProfile.new()
    class_.last_ended_ms = ended_ms
    return class_^


# The hashes of the classes `classes` holds, in key order.
def _held(classes: Classes) -> List[UInt64]:
    var out = List[UInt64]()
    var keys = classes.keys()
    for i in range(len(keys)):
        out.append(keys[i].shape().value)
    return out^


def _is_held(held: List[UInt64], n: UInt64) -> Bool:
    for i in range(len(held)):
        if held[i] == n:
            return True
    return False


def _assert_held(classes: Classes, want: List[UInt64], at: String) raises:
    var held = _held(classes)
    assert_equal(len(held), len(want), at)
    for i in range(len(want)):
        assert_equal(held[i], want[i], at)


# The pairs (end of last run, key) of the classes `classes` holds, in order: what the by-end
# index must be.
def _expected_index(classes: Classes) -> List[Tuple[UInt64, Key]]:
    var out = List[Tuple[UInt64, Key]]()
    var keys = classes.keys()
    for i in range(len(keys)):
        var ended = classes.get(keys[i].copy()).value().last_ended_ms
        var pair = (ended, keys[i].copy())
        var at = len(out)
        while at > 0:
            var before = out[at - 1][0]
            if before < ended or (before == ended and out[at - 1][1] < keys[i]):
                break
            at -= 1
        out.insert(at, pair^)
    return out^


# Asserts that `classes` counts the sum of its classes' bytes, holds no more than its bound,
# and indexes each class it holds once, by the end of its last run.
def _assert_counted(classes: Classes, at: String) raises:
    var sum = 0
    var keys = classes.keys()
    for i in range(len(keys)):
        sum += class_bytes(keys[i], classes.get(keys[i].copy()).value())
    assert_equal(classes.byte_count(), sum, at)
    assert_true(classes.byte_count() <= classes.bound, at)
    var indexed = classes.by_end_index()
    var expected = _expected_index(classes)
    assert_equal(len(indexed), len(expected), at)
    for i in range(len(expected)):
        assert_equal(indexed[i][0], expected[i][0], at)
        assert_true(indexed[i][1] == expected[i][1], at)


# Asserts the order classes go in once the bytes pass the bound, for a bound of three classes:
# a fourth drops the class whose last run ended earliest, the smaller key of two that ended at
# once; a class whose own last run ended before every other's is dropped as it is put; a class
# taught a later run is no longer the earliest; and a bound below one class holds none.
# Catches an eviction by key or by the order classes were made, one that spares the class
# being put whatever its end, and one that reads a stale end from the index.
def test_the_classes_whose_last_run_ended_earliest_go_once_past_the_bound() raises:
    var one = class_bytes(_key(0), _ended(0))
    var classes = Classes.with_bound(3 * one)
    var ns = List[UInt64]()
    var ends = List[UInt64]()
    ns.append(5)
    ends.append(10)
    ns.append(1)
    ends.append(10)
    ns.append(7)
    ends.append(20)
    for i in range(len(ns)):
        classes.put(_key(ns[i]), _ended(ends[i]))
        _assert_counted(classes, "filling")
    var first = List[UInt64]()
    first.append(1)
    first.append(5)
    first.append(7)
    _assert_held(classes, first, "filling")
    classes.put(_key(9), _ended(30))
    var second = List[UInt64]()
    second.append(5)
    second.append(7)
    second.append(9)
    _assert_held(classes, second, "the tie at 10: the smaller key")
    classes.put(_key(2), _ended(5))
    _assert_held(classes, second, "the class put, its run the earliest")
    var taken = classes.take(_key(5))
    assert_true(Bool(taken), "held")
    var five = taken.value().copy()
    five.last_ended_ms = 40
    classes.put(_key(5), five^)
    classes.put(_key(3), _ended(35))
    var third = List[UInt64]()
    third.append(3)
    third.append(5)
    third.append(9)
    _assert_held(classes, third, "7 ended earliest once 5 ran again")
    _assert_counted(classes, "after the evictions")
    assert_false(Bool(classes.take(_key(7))))
    var none = Classes.with_bound(one - 1)
    none.put(_key(1), _ended(1))
    assert_equal(none.len(), 0)
    assert_equal(none.byte_count(), 0)


# Asserts that, as the history learns, the profiles' bytes are the sum of their classes' bytes
# and stay under their bound after every run: forty classes whose runs carry CPU and memory
# series of 10 s to 128 s (so from 5 slots to all 64), some failed, under a bound of 256 KiB
# that holds only part of them. Catches a class whose growth is not counted (a run learned
# after its bytes were counted), a failed run that changes a window uncounted, and a bound
# passed by the class just taught; and that a copy of the profiles (a teaching starts from one)
# counts its own bytes, so taking every class out of it leaves none. Catches a copy that keeps
# the original's count while its buffers hold less, which then evicts classes early.
def test_the_bound_holds_after_every_run_and_counts_every_class() raises:
    var tables = Tables()
    var sizes = sizes_with(Curves.Shadow)
    var bound = 256 << 10
    sizes.profiles.value().classes = Classes.with_bound(bound)
    var dropped = False
    for n in range(1200):
        var hash = UInt64(n * 7 % 40)
        var before = _held(sizes.profiles.value().classes)
        var secs = 10 + (n * 37 % 119)
        var cpu = _u16s(UInt16(16 + n % 5), secs)
        var memory = _u32s(UInt32(512 + n % 100), secs)
        var code = Int32(1) if n % 9 == 0 else Int32(0)
        var job = run_with(
            tables,
            "j" + _padded(n, 4),
            "c" + String(hash),
            code,
            Optional[CpuSeries](cpu_series(cpu, False)),
            Optional[MemorySeries](memory_series(memory, False)),
        )
        _ = observe(sizes, job, bk())
        _assert_counted(sizes.profiles.value().classes, "run " + String(n))
        var after = _held(sizes.profiles.value().classes)
        for i in range(len(before)):
            if not _is_held(after, before[i]):
                dropped = True
    assert_true(dropped, "the bound dropped classes")
    assert_true(
        sizes.profiles.value().classes.byte_count() > bound // 2,
        String(sizes.profiles.value().classes.byte_count()),
    )
    var copy = sizes.profiles.value().classes.copy()
    _assert_counted(copy, "a copy")
    var emptied = copy.copy()
    var keys = copy.keys()
    for i in range(len(keys)):
        _ = emptied.take(keys[i].copy())
    assert_equal(emptied.len(), 0)
    assert_equal(emptied.byte_count(), 0)


def _teach(mut profiles: Profiles, n: UInt64, ended_ms: UInt64, points: List[UInt32]):
    var series = RunSeries(1, points.copy(), UInt64(len(points)) * 1_000_000)
    var class_ = profiles.learn_take(_key(n), ended_ms)
    _ = class_.cpu.check_and_learn(series, ended_ms, True)
    _ = class_.memory.check_and_learn(series, ended_ms, True)
    profiles.learn_put(_key(n), class_^)


# Asserts that a mature class keeps its profiles while a flood of classes of one run each comes
# after it, as long as they all fit the bound (the 256 MiB budget of a server of a 1 GiB memory
# limit): a class taught 70 runs of 128 s (CPU and
# memory), then 17,000 other classes taught one run of 10 s (more than the 16,384 classes the
# profiles were once held to), through the path a run's check takes (`Profiles.learn`), and
# the mature class still keeps its 64 runs, with every class kept and the bytes under the
# bound. Catches a bound by the number of classes, which drops the mature class, whose last run
# is the earliest.
def test_a_mature_class_outlives_a_flood_of_one_run_classes_that_fits_the_bound() raises:
    var profiles = Profiles()
    profiles.set_budget(ProfileBudget.of_memory_limit(1 << 30, 90))
    for n in range(70):
        _teach(profiles, 0, UInt64(n), _u32s(16, 128))
    for n in range(17_000):
        _teach(profiles, UInt64(n + 1), UInt64(1_000 + n), _u32s(16, 10))
    assert_equal(profiles.classes.len(), 17_001)
    assert_true(profiles.classes.byte_count() <= 256 << 20)
    assert_equal(profiles.classes.bound, 256 << 20)
    _assert_counted(profiles.classes, "after the flood")
    var mature = profiles.classes.get(_key(0))
    assert_true(Bool(mature), "the mature class is kept")
    var kept = mature.value().copy()
    assert_equal(kept.cpu.runs(), MAX_RUNS)
    assert_equal(kept.memory.runs(), MAX_RUNS)


def _both(mut tables: Tables, id: String, class_: String, secs: Int) raises -> JobRecord:
    return run_with(
        tables,
        id,
        class_,
        0,
        Optional[CpuSeries](cpu_series(_u16s(16, secs), False)),
        Optional[MemorySeries](memory_series(_u32s(512, secs), False)),
    )


def _longest_run(mut tables: Tables, id: String) raises -> JobRecord:
    var memory = MemorySeries.new(16, _u32s(512, 125), 2_000_000_000, False)
    assert_true(Bool(memory))
    return run_with(
        tables,
        id,
        "longest",
        0,
        Optional[CpuSeries](cpu_series(_u16s(16, 128), False)),
        memory^,
    )


def _bytes(sizes: JobSizes, job: JobRecord) raises -> Int:
    return class_bytes(key_of(job), class_of(sizes, job))


# A budget of 256 MiB (a quarter of a server's 1 GiB memory limit) and what a class holds against
# it: a class whose CPU and memory
# profiles each keep 64 runs of 128 s or more holds under 117 KB (116,114 bytes), the 128-point
# series of its 64 runs of each resource (65,536 bytes of points and 6,144 of runs) included, where
# its profiles alone held under 45 KB; one whose 64 runs last past 1888 s, so that its memory spans
# hold all 56 spans of each run, holds under 132 KB (131,730 bytes), so the budget holds at least
# 2,000 such classes; a class of one run of 42 s holds under 2.3 KB. The class sizes and the count are
# what the series raise them to: before a class kept its runs' series they were 45 KB, 61 KB, 4,400
# classes and 1.5 KB. Catches a class size that no longer matches the numbers the docs give for
# it, memory spans left out of what a class holds, and series left out of it.
def test_a_budget_of_256_mib_holds_2000_classes_at_the_most_a_class_holds() raises:
    var limit = ProfileBudget.of_memory_limit(1 << 30, 90).bytes()
    assert_true(Bool(limit), "a budget of a memory limit bounds the bytes")
    assert_equal(limit.value(), UInt64(256 << 20))
    var budget = 256 << 20
    var tables = Tables()
    var sizes = sizes_with(Curves.Shadow)
    var jobs = List[JobRecord]()
    for n in range(100):
        jobs.append(_both(tables, "f" + _padded(n, 3), "full", 128))
    var longest = List[JobRecord]()
    for n in range(100):
        longest.append(_longest_run(tables, "l" + _padded(n, 3)))
    for i in range(len(jobs)):
        _ = observe(sizes, jobs[i], bk())
    for i in range(len(longest)):
        _ = observe(sizes, longest[i], bk())
    var one = _both(tables, "one", "one", 42)
    _ = observe(sizes, one, bk())
    var full = class_of(sizes, jobs[0])
    assert_equal(full.cpu.runs(), MAX_RUNS)
    assert_equal(full.memory.runs(), MAX_RUNS)
    assert_equal(full.series.runs(), CHECK_RUNS)
    var most = class_of(sizes, longest[0])
    assert_equal(most.memory_spans.len(), MAX_RUNS)
    var full_bytes = _bytes(sizes, jobs[0])
    var longest_bytes = _bytes(sizes, longest[0])
    assert_true(full_bytes < 117_000, String(full_bytes))
    assert_true(longest_bytes < 132_000, String(longest_bytes))
    # Its spans' 64 runs of 56 spans of 4 bytes are 14,336 bytes more than the 128 s class's, less
    # the 768 its memory series hold fewer (125 points of 4 bytes a run, not 128).
    assert_true(longest_bytes > full_bytes + 13_000)
    assert_true(budget // longest_bytes >= 2_000)
    var one_bytes = _bytes(sizes, one)
    assert_true(one_bytes < 2_300, String(one_bytes))


def main() raises:
    test_the_classes_whose_last_run_ended_earliest_go_once_past_the_bound()
    test_the_bound_holds_after_every_run_and_counts_every_class()
    test_a_mature_class_outlives_a_flood_of_one_run_classes_that_fits_the_bound()
    test_a_budget_of_256_mib_holds_2000_classes_at_the_most_a_class_holds()
    print("test_sizes_profile_bound: PASS")
