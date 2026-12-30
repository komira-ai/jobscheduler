# =============================================================================
# test_sizes_profile_budget.mojo: the budget a server sets on the class profiles
# (`ProfileBudget`, a share of its memory limit) and the two ways a class goes
# under it: the background release of the classes idle past the keep window,
# from nine tenths of the budget down to four fifths, and the eviction at the
# budget itself, the class whose last run ended earliest first.
#
# Ported from crates/js-sched-placer/src/sizes_profile_budget_tests.rs
# All five tests of that file are here.
#
# Differences from the Rust code:
#   - `classes.bytes()` is `byte_count()`, `classes.map.keys()` is `classes.keys()`,
#     `classes.budget` and `classes.bound` are the public fields of `Classes`, and
#     `budget.keep_ms` is the public field of `ProfileBudget`; its `bytes` is the
#     method `bytes()`.
#   - `Profiles::learn` with its closure is the pair `learn_take` and `learn_put`
#     the caller wraps its change in.
#   - The sizes are `JobSizes`, whose `set_profile_budget`, `release_profiles` and
#     `profile_memory` are the free functions of `js_placer.sizes_budget_on`; the
#     time the release takes is a `FarmTime`.
#   - The `INFO` line of a release that let classes go is read from the sizes' log
#     (`PlaceLog`, which `sizes_with` captures), where Rust reads the `tracing`
#     capture. It has no target in the text.
#   - A closure over a budget (`fill`) is the function `_fill`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_placer.sizes_budget_on import profile_memory, release_profiles, set_profile_budget
from js_placer.sizes_class import ClassProfile, Curves
from js_placer.sizes_profile import Profiles
from js_placer.sizes_profile_bound import Classes, MILLIS_PER_DAY, ProfileBudget, class_bytes
from js_placer.telemetry import ProfileMemory
from js_placer.testing import at
from js_placer.testing_profile import sizes_with
from js_sizing import Basis, Cfg, Instance, Key, PlatformClass, RunSeries, Shape

# The farm time the tests release at: day 20,000 since the epoch.
comptime NOW_MS: UInt64 = 20_000 * MILLIS_PER_DAY


def _u32s(value: UInt32, count: Int) -> List[UInt32]:
    var out = List[UInt32]()
    for _ in range(count):
        out.append(value)
    return out^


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


# The bytes a class of no run holds (every key of `_key` holds as many).
def _one() -> Int:
    return class_bytes(_key(0), _ended(0))


# The budget of a server whose memory limit gives `bytes` to the profiles, keeping the classes
# whose last run ended within `keep_days` days.
def _budget_of(bytes: Int, keep_days: UInt64) -> ProfileBudget:
    return ProfileBudget.of_memory_limit(UInt64(bytes) * 4, keep_days)


# The hashes of the classes `classes` holds, in key order.
def _held(classes: Classes) -> List[UInt64]:
    var out = List[UInt64]()
    var keys = classes.keys()
    for i in range(len(keys)):
        out.append(keys[i].shape().value)
    return out^


def _assert_held(classes: Classes, want: List[UInt64], label: String) raises:
    var held = _held(classes)
    assert_equal(len(held), len(want), label)
    for i in range(len(want)):
        assert_equal(held[i], want[i], label)


def _is_held(classes: Classes, n: UInt64) -> Bool:
    return classes.contains(_key(n))


def _is_budget(bytes: Optional[UInt64], want: UInt64) -> Bool:
    """Whether `bytes` is the figure `want`."""
    return Bool(bytes) and bytes.value() == want


# A class taught `runs` runs of `secs` seconds of CPU and memory through the path a run's check
# takes (`Profiles.learn_take` and `learn_put`), the last ending at `ended_ms`; taken out of
# `profiles`.
def _taught(
    mut profiles: Profiles, n: UInt64, runs: Int, secs: Int, ended_ms: UInt64
) raises -> ClassProfile:
    var points = _u32s(16, secs)
    var series = RunSeries(1, points.copy(), UInt64(secs) * 1_000_000)
    for i in range(runs):
        var end = ended_ms - UInt64(runs - 1 - i)
        var class_ = profiles.learn_take(_key(n), end)
        _ = class_.cpu.check_and_learn(series, end, True)
        _ = class_.memory.check_and_learn(series, end, True)
        profiles.learn_put(_key(n), class_^)
    var taken = profiles.classes.take(_key(n))
    assert_true(Bool(taken), "taught")
    return taken.take()


# Asserts that a farm-shaped day of classes, about 400 MiB of profiles all used within the last
# day, keeps every class and its curve under the budget of a server of a 16 GiB memory limit (4
# GiB), through the background release of each pass and through the eviction at the budget:
# nothing is released or evicted. The mix is the farm's (`docs/design/placement-profiles-live.md`,
# question 10): about a fifth of the classes that ran in a day keep 64 runs, half hold under
# 6 KB, most of those one run; here two classes in eleven are mature, one keeps 16 runs, three
# keep four and five keep one. The same
# classes under the 256 MiB the profiles were once held to lose those whose last run ended
# earliest, though they ran within the day. Catches a budget that is not the share of the limit,
# a release that lets go classes used within the keep window, and an eviction below the budget.
def test_a_farm_shaped_day_of_400_mib_of_classes_keeps_every_curve() raises:
    var teacher = Profiles()
    var shapes = List[ClassProfile]()
    shapes.append(_taught(teacher, 0, 70, 128, NOW_MS))
    shapes.append(_taught(teacher, 1, 16, 64, NOW_MS))
    shapes.append(_taught(teacher, 2, 4, 30, NOW_MS))
    shapes.append(_taught(teacher, 3, 1, 30, NOW_MS))
    var mix: List[Int] = [0, 0, 1, 2, 2, 2, 3, 3, 3, 3, 3]
    var profiles = Profiles()
    profiles.set_budget(ProfileBudget.of_memory_limit(UInt64(16 << 30), 90))
    var old = Classes.with_bound(256 << 20)
    var n = UInt64(0)
    var target = 400 << 20
    while profiles.classes.byte_count() < target:
        var class_ = shapes[mix[Int(n) % len(mix)]].copy()
        # Spread over the day before now, the earliest first.
        class_.last_ended_ms = NOW_MS - MILLIS_PER_DAY + 1 + n
        profiles.insert(_key(n + 10), class_.copy())
        old.put(_key(n + 10), class_^)
        n += 1
        if n % 1024 == 0:
            assert_equal(profiles.release(NOW_MS), 0, "class " + String(n))
    assert_equal(profiles.release(NOW_MS), 0)
    var memory = profiles.memory()
    assert_true(memory.held_bytes >= UInt64(400 << 20), String(memory.held_bytes))
    assert_true(_is_budget(memory.budget_bytes, UInt64(4 << 30)))
    assert_equal(memory.released, UInt64(0))
    assert_equal(memory.evicted, UInt64(0))
    assert_equal(UInt64(profiles.len()), n)
    for i in range(Int(n)):
        var class_ = profiles.get(_key(UInt64(i) + 10))
        assert_true(Bool(class_), "every class is kept")
        assert_true(class_.value().memory.runs() > 0, "class " + String(i) + " keeps its runs")
    # The fixed bound of before keeps fewer, and drops the earliest of the day first.
    assert_true(old.memory().evicted > 0)
    assert_true(UInt64(old.len()) < n)
    assert_false(Bool(old.get(_key(10))))
    assert_true(Bool(old.get(_key(n + 9))))


# Asserts that once a class puts the profiles over the whole budget the classes whose last run
# ended earliest go, and none used within the last day while an older one is held: classes of
# ten days, put in an order that is not their order of use, then classes of the last day until
# the budget is passed. The evicted classes are exactly the oldest ones, counted. Catches an
# eviction by key or by the order classes were put, one that spares the keep window at the budget
# (and so passes the budget), and one that goes past the oldest.
def test_at_the_budget_the_classes_used_longest_ago_go_and_none_used_in_the_last_day() raises:
    var classes = Classes()
    classes.set_budget(_budget_of(40 * _one(), 90))
    # 30 classes, three a day over the ten days before the last (each a millisecond or more
    # before it), put newest day first.
    for day in range(10):
        for j in range(3):
            var n = UInt64(day * 3 + j)
            var ended_ms = NOW_MS - UInt64(10 - day) * MILLIS_PER_DAY - UInt64(j) - 1
            classes.put(_key(100 - n), _ended(ended_ms))
    assert_equal(classes.len(), 30)
    # 25 classes of the last day: 15 more than the budget holds.
    for i in range(25):
        classes.put(_key(UInt64(200 + i)), _ended(NOW_MS - UInt64(i) * 1000))
    assert_equal(classes.len(), 40)
    assert_equal(classes.memory().evicted, UInt64(15))
    var day_ago = NOW_MS - MILLIS_PER_DAY
    var kept = classes.values()
    var recent = 0
    var oldest_kept = UInt64.MAX
    for i in range(len(kept)):
        if kept[i].last_ended_ms >= day_ago:
            recent += 1
        if kept[i].last_ended_ms < oldest_kept:
            oldest_kept = kept[i].last_ended_ms
    assert_equal(recent, 25)
    # The 15 evicted are the 15 oldest of the 30: the first five of the ten days.
    assert_equal(oldest_kept, NOW_MS - 5 * MILLIS_PER_DAY - 3)
    assert_equal(classes.memory().released, UInt64(0))


# The classes the release tests fill: `idle_count` classes idle past the keep window of a budget
# of 100 classes and `recent_count` used within it.
def _fill(budget: ProfileBudget, idle_count: Int, recent_count: Int) -> Classes:
    var classes = Classes()
    classes.set_budget(budget)
    for i in range(idle_count):
        classes.put(_key(UInt64(i)), _ended(NOW_MS - 31 * MILLIS_PER_DAY - UInt64(100 - i)))
    for i in range(recent_count):
        classes.put(_key(UInt64(1000 + i)), _ended(NOW_MS - UInt64(i)))
    return classes^


# Asserts the background release: past nine tenths of the budget the classes idle past the keep
# window go, the oldest first, until the profiles hold four fifths of it; a class used within
# the window is never released, even when that leaves them above four fifths; at nine tenths
# exactly nothing goes. Catches a release that starts at the budget or below nine tenths, one
# that stops above four fifths with idle classes left or goes below it, and one that lets go a
# class used within the window.
def test_past_nine_tenths_the_release_lets_idle_classes_go_down_to_four_fifths() raises:
    var budget = _budget_of(100 * _one(), 30)
    # 60 idle classes and 30 used within the window: 90 classes, nine tenths exactly.
    var at_line = _fill(budget, 60, 30)
    assert_equal(at_line.release(NOW_MS), 0, "nine tenths exactly")
    # One more: past nine tenths, released down to 80 classes, the ten oldest idle.
    var past = _fill(budget, 61, 30)
    assert_equal(past.release(NOW_MS), 11)
    assert_equal(past.len(), 80)
    assert_equal(past.byte_count(), 80 * _one())
    assert_false(_is_held(past, 10))
    assert_true(_is_held(past, 11))
    assert_equal(past.memory().released, UInt64(11))
    assert_equal(past.release(NOW_MS), 0, "under nine tenths again")
    # Mostly recent: every idle class goes and the release stops at the window, above 80.
    var recent_full = _fill(budget, 5, 90)
    assert_equal(recent_full.release(NOW_MS), 5)
    assert_equal(recent_full.len(), 90)
    var held = _held(recent_full)
    for i in range(len(held)):
        assert_true(held[i] >= 1000)
    # A class whose last run ended at the window's edge is within it.
    var edge = Classes()
    edge.set_budget(budget)
    for i in range(95):
        edge.put(_key(UInt64(i)), _ended(NOW_MS - 30 * MILLIS_PER_DAY + UInt64(i)))
    assert_equal(edge.release(NOW_MS), 0)


# Asserts that a budget set on classes held evicts at once down to it, the oldest first; that the
# default budget bounds nothing and reports no budget; that a budget is a quarter of the memory
# limit, rounded down, and the keep window whole days; that a copy of the classes (a teaching
# starts from one) keeps the budget and counts on the same counters; and that classes loaded in
# place of others take their budget and their counts. Catches a budget applied only from the next
# put (a start that loads more than its budget would keep it), a default bound left at a fixed
# size, a share other than a quarter, a copy that forgets the budget, and a dropped count that
# goes down when a teaching's history or a load takes the place of the classes.
def test_a_budget_set_on_held_classes_evicts_at_once_and_the_default_bounds_nothing() raises:
    var classes = Classes()
    for i in range(50):
        classes.put(_key(UInt64(i)), _ended(NOW_MS - 50 + UInt64(i)))
    var nothing = ProfileMemory(
        held_bytes=UInt64(50 * _one()),
        budget_bytes=Optional[UInt64](),
        released=0,
        evicted=0,
        over_budget=False,
        over_budget_total=0,
    )
    assert_true(classes.memory() == nothing)
    assert_equal(classes.release(NOW_MS), 0, "no budget, no release")
    classes.set_budget(_budget_of(20 * _one(), 90))
    assert_equal(classes.len(), 20)
    var newest = List[UInt64]()
    for i in range(30, 50):
        newest.append(UInt64(i))
    _assert_held(classes, newest, "the 20 whose last runs ended latest")
    assert_equal(classes.memory().evicted, UInt64(30))
    assert_true(_is_budget(classes.memory().budget_bytes, UInt64(20 * _one())))
    var copy = classes.copy()
    assert_true(copy.memory() == classes.memory())
    assert_true(copy.budget == classes.budget)
    # A copy (a teaching's history) counts on the counters of what it copies, so the counts do
    # not go down when it takes the original's place: here it evicts five more.
    copy.put(_key(100), _ended(NOW_MS))
    copy.set_budget(_budget_of(16 * _one(), 90))
    assert_equal(classes.memory().evicted, UInt64(35))
    # Classes loaded in place of others take their budget, evicting at once, and their counts.
    var loaded = Classes()
    for i in range(20):
        loaded.put(_key(UInt64(300 + i)), _ended(NOW_MS - 20 + UInt64(i)))
    loaded.carry_from(copy)
    assert_equal(loaded.len(), 16)
    assert_true(loaded.budget == copy.budget)
    assert_equal(loaded.memory().evicted, UInt64(39))
    assert_equal(classes.memory().evicted, UInt64(39))
    var budget = ProfileBudget.of_memory_limit(4 * 1000 + 3, 2)
    assert_true(_is_budget(budget.bytes(), UInt64(1000)))
    assert_equal(budget.keep_ms, 2 * MILLIS_PER_DAY)
    assert_false(Bool(ProfileBudget().bytes()))
    assert_equal(ProfileBudget().bound(), Int.MAX)


# Asserts what the sizes do with the budget: sizes that keep profiles hold them to it, run the
# release at the time given in farm milliseconds and report what they hold; sizes that keep none
# (`Curves.Off`) report nothing and release nothing. A release that let classes go logs one
# line, compared whole, with how many and what the profiles hold against their budget; one that
# let none go logs nothing. Catches a budget lost between the placer and its profiles, a release
# read in another unit of time, a report of profiles that do not exist, and a release that goes
# unlogged or logs other figures than the profiles hold.
def test_the_sizes_hold_their_profiles_to_the_budget_and_report_them() raises:
    var off = sizes_with(Curves.Off)
    set_profile_budget(off, _budget_of(10 * _one(), 1))
    release_profiles(off, at(NOW_MS))
    assert_false(Bool(profile_memory(off)))

    var sizes = sizes_with(Curves.Shadow)
    for i in range(12):
        sizes.profiles.value().insert(
            _key(UInt64(i)), _ended(NOW_MS - 2 * MILLIS_PER_DAY - UInt64(12 - i))
        )
    set_profile_budget(sizes, _budget_of(10 * _one(), 1))
    var evicted = profile_memory(sizes)
    assert_true(Bool(evicted))
    assert_equal(evicted.value().evicted, UInt64(2))
    # Ten classes of ten: past nine tenths, all idle past a day, released down to eight.
    var lines = sizes.log.copy()
    _ = lines.taken()
    release_profiles(sizes, at(NOW_MS))
    var memory = profile_memory(sizes)
    assert_true(Bool(memory))
    assert_equal(memory.value().released, UInt64(2))
    assert_equal(memory.value().held_bytes, UInt64(8 * _one()))
    var logged = (
        String(" INFO class profiles idle past the history retention released released=2")
        + " held_bytes="
        + String(8 * _one())
        + " budget_bytes="
        + String(10 * _one())
    )
    var said = lines.taken()
    assert_equal(len(said), 1)
    assert_equal(said[0], logged)
    # Under nine tenths a release lets nothing go, and logs nothing.
    release_profiles(sizes, at(NOW_MS))
    assert_equal(profile_memory(sizes).value().released, UInt64(2))
    assert_equal(len(lines.taken()), 0)


def main() raises:
    test_a_farm_shaped_day_of_400_mib_of_classes_keeps_every_curve()
    test_at_the_budget_the_classes_used_longest_ago_go_and_none_used_in_the_last_day()
    test_past_nine_tenths_the_release_lets_idle_classes_go_down_to_four_fifths()
    test_a_budget_set_on_held_classes_evicts_at_once_and_the_default_bounds_nothing()
    test_the_sizes_hold_their_profiles_to_the_budget_and_report_them()
    print("test_sizes_profile_budget: PASS")
