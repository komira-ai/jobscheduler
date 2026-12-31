# =============================================================================
# test_sizes_profile_use.mojo: the bound on the bytes the profiles hold against a
# farm day of classes: every class of a farm day keeps its curve, though
# together they hold more than the 256 MiB the profiles were once held to.
#
# Ported from crates/js-sched-placer/src/sizes_profile_use_tests.rs
# The test every_class_of_a_farm_day_keeps_its_runs_though_together_they_hold_400_mib.
# The other two tests of that file
# (the_class_a_queued_job_names_keeps_its_profiles_when_the_bound_is_passed and
# when_every_class_has_a_job_queued_none_is_let_go_below_the_smallest_bound) walk jobs
# through an `Engine` and are in test_sizes_profile_walk.mojo; `test_sizes_profile_named.mojo`
# holds the behaviour they check on the classes themselves.
#
# Differences from the Rust code:
#   - `Profiles::learn` with its closure is the pair `learn_take` and `learn_put`.
#   - The running count of bytes is `class_bytes` summed as the class is put.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_placer.sizes_class import ClassProfile
from js_placer.sizes_profile import Profiles
from js_placer.sizes_profile_bound import class_bytes
from js_sizing import Basis, Cfg, Instance, Key, PlatformClass, RunSeries, Shape

# Milliseconds in a day.
comptime DAY_MS: UInt64 = 86_400_000

# The farm time the classes of the day end before: day 20,000 since the epoch.
comptime NOW_MS: UInt64 = 20_000 * DAY_MS


# The key of the class of hash `n`.
def _key(n: UInt64) -> Key:
    return Key(
        Instance("kbf"),
        PlatformClass("linux/x86_64"),
        Basis.Cgroup,
        Shape(n),
        Optional[Cfg](),
    )


def _u32s(value: UInt32, count: Int) -> List[UInt32]:
    var out = List[UInt32]()
    for _ in range(count):
        out.append(value)
    return out^


# A class taught `runs` runs of `secs` seconds of CPU and memory through the path a run's check
# takes (`Profiles.learn`), the last ending at `ended_ms`; taken out of `profiles`.
def _taught(mut profiles: Profiles, n: UInt64, runs: UInt64, secs: Int, ended_ms: UInt64) raises -> ClassProfile:
    var points = _u32s(16, secs)
    for at in range(Int(runs)):
        var series = RunSeries(1, points.copy(), UInt64(secs) * 1_000_000)
        var end = ended_ms - (runs - 1 - UInt64(at))
        var class_ = profiles.learn_take(_key(n), end)
        _ = class_.cpu.check_and_learn(series, end, True)
        _ = class_.memory.check_and_learn(series, end, True)
        profiles.learn_put(_key(n), class_^)
    var taken = profiles.classes.take(_key(n))
    assert_true(Bool(taken), "taught")
    return taken.take()


# Asserts that a farm-shaped day of classes, about 400 MiB of profiles, all of them run within
# the last day (so every one has a job the farm still names), keeps every class and its runs,
# with the profiles as the placer builds them. The mix is the farm's
# (`docs/design/placement-profiles-live.md`, question 10): about a fifth of the classes that ran
# in a day keep 64 runs, half hold under 6 KB, most of those one run; here two classes in eleven
# are mature, one keeps 16 runs, three keep four and five keep one. Catches a bound that lets go
# classes the farm ran within the day because together they hold more than it does: the 256 MiB
# of the incident, which dropped the classes whose last run ended earliest and with them their
# curves.
def test_every_class_of_a_farm_day_keeps_its_runs_though_together_they_hold_400_mib() raises:
    var teacher = Profiles()
    var shapes = List[ClassProfile]()
    shapes.append(_taught(teacher, 0, 70, 128, NOW_MS))
    shapes.append(_taught(teacher, 1, 16, 64, NOW_MS))
    shapes.append(_taught(teacher, 2, 4, 30, NOW_MS))
    shapes.append(_taught(teacher, 3, 1, 30, NOW_MS))
    var mix: List[Int] = [0, 0, 1, 2, 2, 2, 3, 3, 3, 3, 3]
    var profiles = Profiles()
    var counted = 0
    var n = UInt64(0)
    while counted < 400 << 20:
        var class_ = shapes[mix[Int(n) % len(mix)]].copy()
        # Spread over the day before now, the earliest first.
        class_.last_ended_ms = NOW_MS - DAY_MS + 1 + n
        counted += class_bytes(_key(n + 10), class_)
        profiles.insert(_key(n + 10), class_^)
        n += 1
    assert_equal(UInt64(profiles.len()), n, "every class of the day is kept")
    for at in range(Int(n)):
        var found = profiles.get(_key(UInt64(at) + 10))
        assert_true(Bool(found), "every class is kept")
        assert_true(found.value().memory.runs() > 0, "class " + String(at) + " keeps its runs")


def main() raises:
    test_every_class_of_a_farm_day_keeps_its_runs_though_together_they_hold_400_mib()
    print("test_sizes_profile_use: PASS")
