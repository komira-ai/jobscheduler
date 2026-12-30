# Ported from crates/js-sched-placer/src/sizes_profile_ahead_tests.rs (the last nine of its seventeen tests).
# The first eight are in test_sizes_profile_ahead.mojo.
#
# What a job's class says of the job (`ahead_of`): its term of each resource, from the
# class's curve read at the job's own age, or its flat figure. Runs of the job tables on the
# in-memory fake, each with the series its host recorded; every clock is the test's.
#
# Differences from the Rust file: a `Duration` is nanoseconds; the `(resource, age_ms)` and
# `(age_ms, now)` tuples are separate arguments; the tests of both halves keep the helper
# block below (`_now`, `_sizes_in`, `_read`, `_ahead`, the list builders), because a test
# file imports no other test file.

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import ClassCurve, Day, JobCurve, Key, TailSpans
from js_types.sched import FarmTime, Resources as Capacity

from js_placer import Curves, JobSizes, KindCurves, TermSource, bounds_of, observe, set_bounds
from js_placer.sizes_mean import MeanKeys, mean_keys_of
from js_placer.sizes_profile_ahead import (
    Ahead,
    CurveCache,
    FLAT_TERM_MS,
    Resource,
    followed_by,
)
from js_placer.sizes_profile_ahead_on import ahead_of, kind_curve_of
from js_placer.testing import Tables, at
from js_placer.testing_curves import (
    memory_run_at,
    memory_run_of,
    queued_of,
    queued_spec,
    series_run,
    series_run_of,
    spec_of_action,
    teach_both,
)
from js_placer.testing_profile import bk, sizes_with
from js_placer.testing_sizes import GIB, exited, ran_for


# The history key of the compile `test` of the target `target`.
def _action_key(target: String, test: String) -> String:
    return String("komira//src/", target, ":", target, " mojo_compile cov/tests/", test, "/", test)


# The farm time every curve is read at.
def _now() -> FarmTime:
    return at(5_000_000)


# A history in mode `curves` over one host of 88 cores and 256 GiB.
def _sizes_in(curves: Curves) -> JobSizes:
    var sizes = sizes_with(curves)
    var caps = List[Capacity]()
    caps.append(Capacity.new(88_000, 256 * GIB))
    set_bounds(sizes, bounds_of(caps))
    return sizes^


def _u16s(value: UInt16, n: Int) -> List[UInt16]:
    """`n` points of `value`."""
    var out = List[UInt16]()
    for _ in range(n):
        out.append(value)
    return out^


def _u32s(value: UInt32, n: Int) -> List[UInt32]:
    """`n` points of `value`."""
    var out = List[UInt32]()
    for _ in range(n):
        out.append(value)
    return out^


def _u64s(value: UInt64, n: Int) -> List[UInt64]:
    """`n` copies of `value`."""
    var out = List[UInt64]()
    for _ in range(n):
        out.append(value)
    return out^


def _v16(*values: UInt16) -> List[UInt16]:
    """The points `values` as a list."""
    var out = List[UInt16]()
    for i in range(len(values)):
        out.append(values[i])
    return out^


def _v32(*values: UInt32) -> List[UInt32]:
    """The points `values` as a list."""
    var out = List[UInt32]()
    for i in range(len(values)):
        out.append(values[i])
    return out^


def _v64(*values: UInt64) -> List[UInt64]:
    """The values `values` as a list."""
    var out = List[UInt64]()
    for i in range(len(values)):
        out.append(values[i])
    return out^


def _vint(*values: Int) -> List[Int]:
    """The numbers `values` as a list."""
    var out = List[Int]()
    for i in range(len(values)):
        out.append(values[i])
    return out^


def _vmodes(*values: KindCurves) -> List[KindCurves]:
    """The kind-curve modes `values` as a list."""
    var out = List[KindCurves]()
    for i in range(len(values)):
        out.append(values[i])
    return out^


def _cat16(a: List[UInt16], b: List[UInt16]) -> List[UInt16]:
    var out = a.copy()
    out.extend(b.copy())
    return out^


def _cat32(a: List[UInt32], b: List[UInt32]) -> List[UInt32]:
    var out = a.copy()
    out.extend(b.copy())
    return out^


# What the class `keys` name says of its `resource` at `age_ms`, with a cache of its own.
def _read(sizes: JobSizes, keys: MeanKeys, resource: Resource, age_ms: UInt64) raises -> Ahead:
    var cache = CurveCache()
    var answer = ahead_of(sizes, keys, resource, age_ms, _now(), cache)
    assert_true(Bool(answer), "bounds are known")
    return answer.value().copy()


# What the class of a queued job of `class_` says of its `resource` at `age_ms`.
def _ahead(
    sizes: JobSizes, mut tables: Tables, class_: String, resource: Resource, age_ms: UInt64
) raises -> Ahead:
    var of = String("mem")
    if resource == Resource.Cpu:
        of = String("cpu")
    var job = queued_of(tables, String("q-", class_, "-", of, "-", age_ms), class_)
    return _read(sizes, mean_keys_of(job), resource, age_ms)

def _tail_to(whole: List[UInt64], n: Int) -> List[UInt64]:
    """The first `n` elements of `whole`."""
    var out = List[UInt64]()
    for i in range(n):
        out.append(whole[i])
    return out^

# Asserts the flat CPU of a class that has kept no CPU sample, which a job is charged for 62 s
# when it has no curve: the median of its target class's runs' means before its kind's. `lib`'s
# compiles ran three times at 2 cores and `big`'s five times at 40 cores, none with a series, so
# no class has a curve: a new compile of `lib` is charged its target's figure, and a new compile
# of a target that has never run its kind's (the median of three runs of 2 cores and five of
# 40), each a run's mean over the 10 s and 2 ms the rig's record measures as its wall: 1,999
# and 39,992 millicores. Catches a flat figure read from the kind while the target has
# samples.
def test_a_class_with_no_cpu_sample_is_charged_flat_by_its_target_before_its_kind() raises:
    var tables = Tables()
    var sizes = _sizes_in(Curves.On)
    var targets: List[String] = ["lib", "big"]
    var times = _vint(3, 5)
    var cpu_secs = _v64(20, 400)
    for t in range(2):
        for n in range(times[t]):
            var class_ = targets[t] + ".target"
            var spec = spec_of_action(
                _action_key(targets[t], String("old", n)), class_, "lib.kind"
            )
            var end = exited(0, GIB, cpu_secs[t] * 1_000_000_000)
            var id = String(targets[t], "-", n)
            var job = ran_for(
                tables, id, Optional[String](), spec^, bk(), end^, 10_000_000_000
            )
            assert_true(observe(sizes, job, bk()), id)
    var named: List[String] = ["lib", "new"]
    var flats = _v64(1_999, 39_992)
    for t in range(2):
        var class_ = named[t] + ".target"
        var spec = spec_of_action(_action_key(named[t], "fresh"), class_, "lib.kind")
        var keys = mean_keys_of(queued_spec(tables, named[t] + "-q", spec^))
        var cpu = _read(sizes, keys, Resource.Cpu, 0)
        assert_false(Bool(cpu.curve), named[t])
        assert_false(cpu.has_run, named[t])
        assert_equal(cpu.flat, flats[t], named[t])


def _at_points(
    sizes: JobSizes, keys: MeanKeys, mut cache: CurveCache
) raises -> Tuple[UInt64, UInt64]:
    """The CPU a new job of the class `keys` name is charged at its 10th and 30th second."""
    var answer = ahead_of(sizes, keys, Resource.Cpu, 0, _now(), cache).value().copy()
    var curve = answer.curve.value().copy()
    return (curve.value_at(10_000), curve.value_at(30_000))


# Asserts a cache reads each point over only the runs that reached it, and, set to the reading
# placement once used, with a run that ended counting 0, and back again: a class `mixed` of runs
# of 20 s at a core and runs of 60 s at a core for 20 s and two cores after, six of each, is a
# core at 10 s for a new job by either reading (every run is there), and at 30 s two cores (the
# only runs there are the long ones') and strictly between 0 and two cores by the ended-0 reading,
# which counts the 20 s runs, which have ended, as 0; the same cache then reads the first again
# after being set back, with its curves kept. Catches an ended-0 reading that is the other's, a
# reading that leaves the long runs' points mixed with the ended ones, and a cache that cannot be
# set back.
def test_a_cache_reads_each_point_over_the_runs_that_reached_it_and_set_to_ended0_counts_ended_runs_0() raises:
    var tables = Tables()
    var sizes = _sizes_in(Curves.On)
    var long_run = _cat16(_u16s(16, 5), _u16s(32, 10))
    for n in range(6):
        var short = series_run(tables, String("short-", n), "mixed", _u16s(16, 5), 4)
        assert_true(observe(sizes, short, bk()))
        var id = String("long-", n)
        assert_true(observe(sizes, series_run(tables, id, "mixed", long_run.copy(), 4), bk()))
    var keys = mean_keys_of(queued_of(tables, "model", "mixed"))
    var cache = CurveCache()
    var first = _at_points(sizes, keys, cache)
    assert_equal(first[0], 1_000)
    assert_equal(first[1], 2_000)
    cache.ended0(True)
    var second = _at_points(sizes, keys, cache)
    assert_equal(second[0], 1_000)
    assert_true(UInt64(0) < second[1] and second[1] < 2_000, String(second[1]))
    cache.ended0(False)
    var third = _at_points(sizes, keys, cache)
    assert_equal(third[0], 1_000)
    assert_equal(third[1], 2_000)


# What a job of the class `keys` name, `age_ms` old, is charged of `resource` at each of `moments`
# (milliseconds of its age, each at least `age_ms`): its term read `moment - age_ms` ahead.
def _charged_at(
    sizes: JobSizes,
    keys: MeanKeys,
    resource: Resource,
    age_ms: UInt64,
    moments: List[UInt64],
) raises -> List[UInt64]:
    var term = _read(sizes, keys, resource, age_ms).term()
    var out = List[UInt64]()
    for i in range(len(moments)):
        out.append(term.value_at(moments[i] - age_ms))
    return out^


# The moments, in milliseconds of a job's age, at which the tests of the class `mixed` read its
# charge: every second from `from_ms` to the end of its long runs, 60 s, and one past.
def _moments_from(from_ms: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    for secs in range(Int(from_ms // 1_000), 61):
        out.append(UInt64(secs) * 1_000)
    return out^


def _tail_of(whole: List[UInt64], skip: Int) -> List[UInt64]:
    """The elements of `whole` from index `skip`."""
    var out = List[UInt64]()
    for i in range(skip, len(whole)):
        out.append(whole[i])
    return out^


# Asserts a job's memory charge at each moment of its age does not change as it outlives its
# class's shorter runs: the class `mixed` keeps six runs of 20 s at 1 GiB and six of 60 s at
# 1 GiB for 20 s and 4 GiB after (4 s a point). A new job is charged 1 GiB to its 20th second and
# 4 GiB from it to its 60th (the runs still running there are the long ones), and a job 12 s,
# 20 s, 24 s and 40 s old is charged the same at every moment ahead of it. Catches a new job
# charged with the ended short runs counted 0 (2 GiB from 20 s) and the same job charged 4 GiB
# once older than them: a charge that rises with no placement and no reading.
def test_a_job_s_memory_charge_at_each_moment_does_not_change_as_it_outlives_the_shorter_runs() raises:
    var tables = Tables()
    var sizes = _sizes_in(Curves.On)
    var long_run = _cat32(_u32s(1_024, 5), _u32s(4_096, 10))
    for n in range(6):
        var short = memory_run_at(tables, String("short-", n), "mixed", 4, _u32s(1_024, 5))
        assert_true(observe(sizes, short, bk()))
        var long = memory_run_at(tables, String("long-", n), "mixed", 4, long_run.copy())
        assert_true(observe(sizes, long, bk()))
    var keys = mean_keys_of(queued_of(tables, "model", "mixed"))
    var new = _charged_at(sizes, keys, Resource.Memory, 0, _moments_from(0))
    var expected = _u64s(GIB, 20)
    expected.extend(_u64s(4 * GIB, 40))
    expected.append(0)
    assert_true(new == expected)
    var ages = _v64(12_000, 20_000, 24_000, 40_000)
    for i in range(len(ages)):
        var older = _charged_at(sizes, keys, Resource.Memory, ages[i], _moments_from(ages[i]))
        var skip = Int(ages[i] // 1_000)
        assert_true(older == _tail_of(new, skip), String("a job ", ages[i], " ms old"))


# Asserts CPU follows the same rule: the class `mixed` keeps six runs of 20 s at a core and six
# of 60 s at a core for 20 s and two cores after (4 s a point). A new job is charged 1,000
# millicores to its 20th second and 2,000 from it to its 60th, and a job 12 s, 20 s, 24 s and
# 40 s old the same at every moment ahead of it. Catches a CPU charge of a new job with the ended
# short runs counted 0 (1,000 from 20 s) that doubles once the job is older than them.
def test_a_job_s_cpu_charge_at_each_moment_does_not_change_as_it_outlives_the_shorter_runs() raises:
    var tables = Tables()
    var sizes = _sizes_in(Curves.On)
    var long_run = _cat16(_u16s(16, 5), _u16s(32, 10))
    for n in range(6):
        var short = series_run(tables, String("short-", n), "mixed", _u16s(16, 5), 4)
        assert_true(observe(sizes, short, bk()))
        var long = series_run(tables, String("long-", n), "mixed", long_run.copy(), 4)
        assert_true(observe(sizes, long, bk()))
    var keys = mean_keys_of(queued_of(tables, "model", "mixed"))
    var new = _charged_at(sizes, keys, Resource.Cpu, 0, _moments_from(0))
    var expected = _u64s(1_000, 20)
    expected.extend(_u64s(2_000, 40))
    expected.append(0)
    assert_true(new == expected)
    var ages = _v64(12_000, 20_000, 24_000, 40_000)
    for i in range(len(ages)):
        var older = _charged_at(sizes, keys, Resource.Cpu, ages[i], _moments_from(ages[i]))
        var skip = Int(ages[i] // 1_000)
        assert_true(older == _tail_of(new, skip), String("a job ", ages[i], " ms old"))


# Asserts the runs still running at a moment weigh by how recently each ended: the class `mixed`
# keeps a long run of 60 s at a core that ended long before the curve is read (its weight below
# a whole one), then two short runs of 20 s at a core and a long run of 60 s at three cores that
# ended just before it. At 30 s, where only the two long runs are still running, a new job is
# charged their mean weighted by recency: above the 2,000 millicores of their plain mean (the
# recent run weighs more) and below the recent run's 3,000. Catches a mean whose runs weigh
# alike, and one that counts the ended short runs as 0 there (about 1,000).
def test_the_runs_still_running_at_a_moment_weigh_by_how_recently_each_ended() raises:
    var tables = Tables()
    var sizes = _sizes_in(Curves.On)
    var old = series_run(tables, "old-long", "mixed", _u16s(16, 15), 4)
    assert_true(observe(sizes, old, bk()))
    tables.set_ms(_now().as_millis() - 300_000)
    for n in range(2):
        var short = series_run(tables, String("short-", n), "mixed", _u16s(16, 5), 4)
        assert_true(observe(sizes, short, bk()))
    var recent = series_run(tables, "recent-long", "mixed", _u16s(48, 15), 4)
    assert_true(observe(sizes, recent, bk()))
    var keys = mean_keys_of(queued_of(tables, "model", "mixed"))
    var at_30 = _charged_at(sizes, keys, Resource.Cpu, 0, _v64(30_000))[0]
    assert_true(UInt64(2_000) < at_30 and at_30 < UInt64(3_000), String(at_30))


def _curve(period_ms: UInt64, age_ms: UInt64, values: List[UInt64]) -> JobCurve:
    """The curve of `values` at `period_ms` a point, a job `age_ms` old."""
    return JobCurve(period_ms, age_ms % period_ms, values.copy())


# Asserts what a job read by two curves in turn is charged, `near` to its end and `far` from there:
# of one period, `near`'s points and then `far`'s, for a new job and for one halfway into a point;
# where the periods differ, points of the longer one counted from the job's start, each the
# largest figure in it, whichever of the two has it; and `near` as it is when `far` ends with it
# or before it. Catches a job charged nothing from `near`'s end on, `far` read where `near` still
# says what the job holds, and points counted from now rather than from the job's start.
def test_a_job_is_read_by_one_curve_to_its_end_and_by_the_next_from_there() raises:
    var new = followed_by(
        _curve(1_000, 0, _v64(2, 3)), _curve(1_000, 0, _v64(9, 9, 9, 8)), 0
    )
    assert_true(new == _curve(1_000, 0, _v64(2, 3, 9, 8)))
    var old = followed_by(
        _curve(1_000, 1_500, _v64(3)),
        _curve(1_000, 1_500, _v64(9, 9, 8)),
        1_500,
    )
    assert_true(old == _curve(1_000, 1_500, _v64(3, 9, 8)))
    assert_equal(old.value_at(499), 3)
    assert_equal(old.value_at(500), 9)
    var finer = _curve(1_000, 0, _v64(1, 2, 4, 3, 5))
    var joined = followed_by(finer^, _curve(4_000, 0, _v64(9, 7, 6)), 0)
    assert_true(joined == _curve(4_000, 0, _v64(4, 7, 6)))
    var finer2 = _curve(1_000, 6_000, _v64(5, 6))
    joined = followed_by(finer2^, _curve(4_000, 6_000, _v64(9, 7)), 6_000)
    assert_true(joined == _curve(4_000, 6_000, _v64(6, 7)))
    var coarser = _curve(4_000, 0, _v64(5))
    joined = followed_by(
        coarser^, _curve(1_000, 0, _v64(9, 9, 9, 9, 7, 8)), 0
    )
    assert_true(joined == _curve(4_000, 0, _v64(5, 8)))
    var fars = List[JobCurve]()
    fars.append(_curve(1_000, 0, _v64(9, 9)))
    fars.append(_curve(1_000, 0, _v64(9)))
    for i in range(len(fars)):
        var near = _curve(1_000, 0, _v64(2, 3))
        assert_true(followed_by(near.copy(), fars[i], 0) == near)


def _gib(held: List[UInt64]) -> List[UInt64]:
    """`held` GiB figures in bytes."""
    var out = List[UInt64]()
    for i in range(len(held)):
        out.append(held[i] * GIB)
    return out^


@fieldwise_init
struct _Held(Copyable, Movable):
    """What a job of an action is read as: its curve's values, and whether its class has run."""

    var values: Optional[List[UInt64]]
    var has_run: Bool


# What the class of the action `action` of the target `target`, `age_ms` old, is read as.
def _held_of(
    sizes: JobSizes, mut tables: Tables, action: String, target: String, age_ms: UInt64
) raises -> _Held:
    var spec = spec_of_action(action, target, "kind")
    var job = queued_spec(tables, String("job-", action, "-", age_ms), spec^)
    var keys = mean_keys_of(job)
    var read = _read(sizes, keys, Resource.Memory, age_ms)
    var values = Optional[List[UInt64]]()
    if read.curve:
        values = Optional[List[UInt64]](read.curve.value().values())
    return _Held(values^, read.has_run)


def _is_held(found: _Held, want: List[UInt64], has_run: Bool) -> Bool:
    return Bool(found.values) and found.values.value() == want and found.has_run == has_run


# Asserts a job of an action that has kept a run is read by that class alone, and a job of a new
# action by its target class's curve and then its kind's from where the target class's end. The
# action `own` kept a run of 1 GiB for 10 s (under the target `t`), the action `near` of the target
# `u` a run of 2 GiB for 20 s and the action `far` of another target 3 GiB for 30 s. A job of `own` 5 s old
# is charged 1 GiB for 5 s and nothing after; one 15 s old has no curve and a flat figure of 1 GiB.
# A new action of the target `u`, 15 s old, is charged 2 GiB for 5 s and 3 GiB for the 10 s after;
# at 5 s old, 2 GiB for 15 s and 3 GiB for 10; and under `--placement-kind-curves shadow`, which
# books nothing by a kind, 2 GiB for 5 s and 2 GiB for 15. Catches the kind or the target read past
# the end of an action's own runs, and a new action charged nothing past its target class's.
def test_a_job_of_an_action_with_runs_is_read_by_it_alone_and_a_new_action_by_its_target_then_kind() raises:
    var after = _v64(2, 2, 2, 2, 2, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3)
    var young = List[UInt64]()
    for _ in range(15):
        young.append(2)
    for _ in range(10):
        young.append(3)
    var modes = _vmodes(KindCurves.On, KindCurves.Shadow)
    for m in range(2):
        var kinds = modes[m]
        var left = _gib(after.copy())
        var within = _gib(young.copy())
        if kinds == KindCurves.Shadow:
            left = _gib(_tail_to(after, 5))
            within = _gib(_tail_to(young, 15))
        var why = kinds.as_str()
        var tables = Tables()
        var sizes = _sizes_in(Curves.On).with_kind_curves(kinds)
        var keys_: List[String] = ["own", "near", "far"]
        var targets: List[String] = ["t", "u", "v"]
        var secs = _vint(10, 20, 30)
        var mibs = _v32(1_024, 2_048, 3_072)
        for i in range(3):
            var spec = spec_of_action(keys_[i], targets[i], "kind")
            var run = memory_run_of(tables, keys_[i], spec^, 1, _u32s(mibs[i], secs[i]))
            assert_true(observe(sizes, run, bk()), keys_[i])
        assert_true(
            _is_held(_held_of(sizes, tables, "own", "t", 5_000), _gib(_u64s(1, 5)), True), why
        )
        var past = _held_of(sizes, tables, "own", "t", 15_000)
        assert_false(Bool(past.values), why)
        assert_true(past.has_run, why)
        assert_true(_is_held(_held_of(sizes, tables, "fresh", "u", 15_000), left, True), why)
        assert_true(_is_held(_held_of(sizes, tables, "fresh", "u", 5_000), within, True), why)


# Asserts a job of an action that has kept a CPU run is read by that class alone, as its memory
# is, in every kind mode: the action `own` kept a run of a core for 10 s, the action `near` of
# the same target `t` a run of 2 cores for 20 s and the action `far` of another target 3 cores
# for 30 s, all of the kind `kind`. A job of `own` 5 s old is charged a core for 5 s and nothing
# after, by its class; one 15 s old has no curve and is charged its flat figure for 62 s. Catches
# the target or the kind read past the end of an action's own CPU runs, whose late part is the
# longest runs of its kin.
def test_a_job_of_an_action_with_cpu_runs_is_read_by_it_alone_past_its_runs() raises:
    var modes = _vmodes(KindCurves.On, KindCurves.Shadow, KindCurves.Off)
    for m in range(3):
        var kinds = modes[m]
        var why = kinds.as_str()
        var tables = Tables()
        var sizes = _sizes_in(Curves.On).with_kind_curves(kinds)
        var keys_: List[String] = ["own", "near", "far"]
        var targets: List[String] = ["t", "t", "v"]
        var secs = _vint(10, 20, 30)
        var sixteenths = _v16(16, 32, 48)
        for i in range(3):
            var spec = spec_of_action(keys_[i], targets[i], "kind")
            var run = series_run_of(tables, keys_[i], spec^, _u16s(sixteenths[i], secs[i]), 1)
            assert_true(observe(sizes, run, bk()), keys_[i])
        var job = queued_spec(tables, "job-own", spec_of_action("own", "t", "kind"))
        var keys = mean_keys_of(job)
        var young = _read(sizes, keys, Resource.Cpu, 5_000)
        assert_true(Bool(young.curve), why)
        assert_true(young.curve.value().values() == _u64s(1_000, 5), why)
        assert_true(young.source == TermSource.Class, why)
        var past = _read(sizes, keys, Resource.Cpu, 15_000)
        assert_false(Bool(past.curve), why)
        assert_true(past.has_run, why)
        assert_true(past.source == TermSource.Flat, why)
        assert_true(past.term() == JobCurve.held(past.flat, FLAT_TERM_MS), why)


# The most the runs of the class `key` measured on `day`, in bytes: the Rust `class_max_memory_of`, a
# test method of `JobSizes` that reads `Summaries.max_memory` of the history a job is sized from (the
# interim history of a teaching that is held, else the history).
def _class_max_memory_of(sizes: JobSizes, key: Key, day: Day) -> Optional[UInt64]:
    if sizes.held:
        return sizes.held.value().interim.max_memory(key, day)
    return sizes.summaries.max_memory(key, day)


# Asserts a class that kept no memory run but measured a memory figure ends the chain after a
# class that kept a curve, and leaves that job's flat figure the mean: `lib`'s compiles `one`
# (1 GiB for 10 s) and `three` (3 GiB for 10 s) teach its target class, its target kind class and
# its kind, and a compile of another target teaches the kind alone a run of 20 s. With the target
# kind class's curve gone from the cache (as when the profiles' bound has dropped it, which it
# does to no class before its target class's), a new compile of `lib` is read by its target
# class's curve, ten points that its kind's longer curve does not follow, and its flat figure is
# its target class's mean, 2 GiB, not the target kind class's most, 3 GiB. Catches the most of
# the class that ended the chain charged to a job a class before it reads, and a class after the
# end read.
def test_a_class_that_measured_its_memory_and_kept_no_curve_ends_the_chain_after_a_class_with_one() raises:
    var tables = Tables()
    var sizes = _sizes_in(Curves.On).with_kind_curves(KindCurves.On)
    var tests: List[String] = ["one", "three"]
    var mibs = _v32(1_024, 3_072)
    for i in range(2):
        var spec = spec_of_action(_action_key("lib", tests[i]), "lib.target", "lib.kind")
        var run = memory_run_of(tables, tests[i], spec^, 1, _u32s(mibs[i], 10))
        assert_true(observe(sizes, run, bk()), tests[i])
    var other = spec_of_action(_action_key("other", "long"), "other.target", "lib.kind")
    var long = memory_run_of(tables, "long", other^, 1, _u32s(1_024, 20))
    assert_true(observe(sizes, long, bk()))
    var fresh = spec_of_action(_action_key("lib", "fresh"), "lib.target", "lib.kind")
    var keys = mean_keys_of(queued_spec(tables, "fresh", fresh^))
    assert_true(Bool(keys.target_kind), "a target kind class")
    var kin = keys.target_kind.value().copy()
    var most = _class_max_memory_of(sizes, kin, Day(0))
    assert_true(Bool(most))
    assert_equal(most.value(), 3 * GIB)
    var cache = CurveCache()
    cache.put(kin, Resource.Memory, Optional[ClassCurve]())
    var answer = ahead_of(sizes, keys, Resource.Memory, 0, _now(), cache)
    assert_true(Bool(answer), "bounds are known")
    var memory = answer.value().copy()
    assert_true(memory.has_run)
    assert_true(Bool(memory.curve))
    assert_equal(len(memory.curve.value().values()), 10)
    assert_equal(memory.flat, 2 * GIB)


def main() raises:
    test_a_class_with_no_cpu_sample_is_charged_flat_by_its_target_before_its_kind()
    test_a_cache_reads_each_point_over_the_runs_that_reached_it_and_set_to_ended0_counts_ended_runs_0()
    test_a_job_s_memory_charge_at_each_moment_does_not_change_as_it_outlives_the_shorter_runs()
    test_a_job_s_cpu_charge_at_each_moment_does_not_change_as_it_outlives_the_shorter_runs()
    test_the_runs_still_running_at_a_moment_weigh_by_how_recently_each_ended()
    test_a_job_is_read_by_one_curve_to_its_end_and_by_the_next_from_there()
    test_a_job_of_an_action_with_runs_is_read_by_it_alone_and_a_new_action_by_its_target_then_kind()
    test_a_job_of_an_action_with_cpu_runs_is_read_by_it_alone_past_its_runs()
    test_a_class_that_measured_its_memory_and_kept_no_curve_ends_the_chain_after_a_class_with_one()
    print("test_sizes_profile_ahead_more: PASS")
