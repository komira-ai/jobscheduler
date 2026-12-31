# =============================================================================
# test_sizes_profile_use.mojo: the classes a job still names (a job queued,
# placed or running) and the bound on the bytes the profiles hold: every class
# of a farm day keeps its curve, and a class a queued job names is not let go
# when the bound is passed.
#
# Ported from crates/js-sched-placer/src/sizes_profile_use_tests.rs
# All three tests of that file are here, and one more (below).
#
# Differences from the Rust code:
#   - `Profiles::learn` with its closure is the pair `learn_take` and `learn_put`
#     the caller wraps its change in; `profiles.classes.set_bound` is the method
#     of `Classes` that sets the public field `bound`.
#   - `js_placer` has no `Engine`: `walked` builds the sizes of an engine under
#     `--placement-curves on` over one host (`sizes_in`, the host `a` of 88 cores
#     and 256 GiB) and teaches each class 24 runs as Rust does, and the walk of
#     the queued jobs, whose effect on the sizes is to name the classes of every
#     job it walks as in use (`Engine::walk_jobs` calls `name_all_in_use`), is that
#     call on the queued jobs.
#   - The queued jobs' keys are `key_of` of each job.
#   - `test_the_pass_keeps_the_classes_of_queued_and_live_jobs_and_lets_go_the_others` is not
#     in the Rust file: it drives `retain_in_use` (`JobSizes::retain_in_use`, which the Rust
#     reaches only through the pass of `jobs.rs`) with a queued job, a live allocation and a job
#     that is neither.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import AllocationRecord, Booked, JobRecord
from js_placer.sizes import JobSizes
from js_placer.sizes_base import key_of
from js_placer.sizes_budget_on import name_all_in_use, retain_in_use
from js_placer.sizes_class import ClassProfile, Curves
from js_placer.sizes_profile import Profiles
from js_placer.sizes_profile_bound import class_bytes
from js_placer.testing import Tables
from js_placer.testing_curves import burst_at, queued_of, teach
from js_placer.testing_stored import sizes_in
from js_sizing import Basis, Cfg, Instance, Key, PlatformClass, RunSeries, Shape
from js_types import HostId, JobId

# Milliseconds in a day.
comptime DAY_MS: UInt64 = 86_400_000

# The farm time the classes of the day end before: day 20,000 since the epoch.
comptime NOW_MS: UInt64 = 20_000 * DAY_MS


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
    var target = 400 << 20
    while counted < target:
        var class_ = shapes[mix[Int(n) % len(mix)]].copy()
        # Spread over the day before now, the earliest first.
        class_.last_ended_ms = NOW_MS - DAY_MS + 1 + n
        counted += class_bytes(_key(n + 10), class_)
        profiles.insert(_key(n + 10), class_^)
        n += 1
    assert_equal(UInt64(profiles.len()), n, "every class of the day is kept")
    for i in range(Int(n)):
        var class_ = profiles.get(_key(UInt64(i) + 10))
        assert_true(Bool(class_), "every class is kept")
        assert_true(class_.value().memory.runs() > 0, "class " + String(i) + " keeps its runs")


# The sizes of an engine under `--placement-curves on` over one host, taught each of `classes` 24
# runs, and a job of each of `named` queued and walked once: the placer has seen, when the walk
# ends, the classes of the queued jobs. The walk's effect on the sizes is the naming of the
# classes of the jobs it walks (`name_all_in_use`). Answers the keys of the queued jobs.
def _walked(
    mut sizes: JobSizes, mut tables: Tables, classes: List[String], named: List[String]
) raises -> List[Key]:
    for i in range(len(classes)):
        teach(sizes, tables, classes[i], 24, burst_at(20, 352, 140))
    var jobs = List[JobRecord]()
    for i in range(len(named)):
        jobs.append(queued_of(tables, "waiting-" + named[i], named[i]))
    name_all_in_use(sizes, jobs)
    var keys = List[Key]()
    for i in range(len(jobs)):
        keys.append(key_of(jobs[i]))
    return keys^


# Sets the bound of the sizes' profiles to one byte, so that any class held is over it.
def _bound_below_every_class(mut sizes: JobSizes):
    sizes.profiles.value().classes.set_bound(1)


def _names(*names: String) -> List[String]:
    var out = List[String]()
    for i in range(len(names)):
        out.append(names[i].copy())
    return out^


# Asserts that the profiles of a class a queued job names are kept when another class is taught
# a run and the bound is passed, while a class no job names goes: the classes `queued` and
# `idle` are taught, a job of `queued` is queued and walked, the bound is set below any one
# class, and a run of the class `other` is taught. Catches an eviction that drops the class of a
# queued job because its last run ended earliest.
def test_the_class_a_queued_job_names_keeps_its_profiles_when_the_bound_is_passed() raises:
    var tables = Tables()
    var sizes = sizes_in(Curves.On)
    var queued = _walked(sizes, tables, _names("queued", "idle"), _names("queued"))
    _bound_below_every_class(sizes)
    teach(sizes, tables, "other", 1, burst_at(20, 352, 140))
    var idle = key_of(queued_of(tables, "unused", "idle"))
    var class_ = sizes.profiles.value().classes.get(queued[0])
    assert_true(Bool(class_), "the class a queued job names keeps its profiles")
    assert_true(class_.value().cpu.runs() > 0)
    assert_false(Bool(sizes.profiles.value().classes.get(idle)), "no job names idle")


# Asserts that when every class held has a job queued, none is let go, whatever the bound: the
# classes `a`, `b` and `c` each have a job queued and walked, `a` and `b` are taught, the bound
# is set below any one class, and a run of `c` is taught. All three keep their profiles. Catches
# an eviction that empties the profiles of classes the farm is waiting to run.
def test_when_every_class_has_a_job_queued_none_is_let_go_below_the_smallest_bound() raises:
    var tables = Tables()
    var sizes = sizes_in(Curves.On)
    var queued = _walked(sizes, tables, _names("a", "b"), _names("a", "b", "c"))
    _bound_below_every_class(sizes)
    teach(sizes, tables, "c", 1, burst_at(20, 352, 140))
    var named = _names("a", "b", "c")
    for i in range(len(queued)):
        var class_ = sizes.profiles.value().classes.get(queued[i])
        assert_true(Bool(class_), named[i])
        assert_true(class_.value().cpu.runs() > 0, named[i])


# Asserts that the pass's hold on the classes in use (`retain_in_use`) keeps the classes of the
# jobs still queued and of the jobs a live allocation holds, names a queued job it had not seen,
# and lets go every other job, whose class then goes at the bound: the classes `queued`, `live`
# and `gone` are taught and a job of each is walked, the `live` job is placed, a job of the class
# `fresh` is queued unwalked, the bound is set below any one class, and the pass holds `queued`
# and `fresh` queued and the `live` allocation. Catches a pass that lets go a job a live
# allocation holds (its class would go), one that keeps a job neither queued nor live (its class
# would stay over the bound), and one that does not name the queued jobs it holds.
def test_the_pass_keeps_the_classes_of_queued_and_live_jobs_and_lets_go_the_others() raises:
    var tables = Tables()
    var sizes = sizes_in(Curves.On)
    var walked = List[JobRecord]()
    var names = _names("queued", "live", "gone")
    for i in range(len(names)):
        teach(sizes, tables, names[i], 24, burst_at(20, 352, 140))
        walked.append(queued_of(tables, "waiting-" + names[i], names[i]))
    name_all_in_use(sizes, walked)
    var placed = tables.jobs.place(
        JobId.parse("waiting-live"), HostId.new("a"), Booked.shape(1_000, UInt64(1) << 30, 0, 0, 0)
    )
    var live = List[AllocationRecord]()
    live.append(placed[1].copy())
    var queued = List[JobRecord]()
    queued.append(walked[0].copy())
    queued.append(queued_of(tables, "waiting-fresh", "fresh"))
    _bound_below_every_class(sizes)
    retain_in_use(sizes, queued, live)
    ref profiles = sizes.profiles.value()
    assert_true(profiles.is_named(JobId.parse("waiting-queued")), "queued")
    assert_true(profiles.is_named(JobId.parse("waiting-live")), "live")
    assert_true(profiles.is_named(JobId.parse("waiting-fresh")), "a queued job is named")
    assert_false(profiles.is_named(JobId.parse("waiting-gone")), "neither queued nor live")
    assert_true(Bool(profiles.classes.get(key_of(walked[0]))), "the class of a queued job is kept")
    assert_true(Bool(profiles.classes.get(key_of(walked[1]))), "the class of a live job is kept")
    assert_false(Bool(profiles.classes.get(key_of(walked[2]))), "the class of a job that left goes")


def main() raises:
    test_every_class_of_a_farm_day_keeps_its_runs_though_together_they_hold_400_mib()
    test_the_class_a_queued_job_names_keeps_its_profiles_when_the_bound_is_passed()
    test_when_every_class_has_a_job_queued_none_is_let_go_below_the_smallest_bound()
    test_the_pass_keeps_the_classes_of_queued_and_live_jobs_and_lets_go_the_others()
    print("test_sizes_profile_use: PASS")
