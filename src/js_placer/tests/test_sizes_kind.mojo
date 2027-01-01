# =============================================================================
# test_sizes_kind.mojo: the kind's curve (`ahead_of`, `kind_curve_of`): runs of the job
# tables on the in-memory fake, each of a thin class of its own that names the kind
# `early` as its fallback, with the series its host recorded; every clock is the
# test's. The host has 88 cores.
#
# Ported from crates/js-sched-placer/src/sizes_kind_tests.rs.
#
# Differences from the Rust code:
#   - `ahead_of(sizes, keys, resource, age_ms, now, cache)` takes the Rust tuple
#     `(age_ms, now)` as two arguments, and `kind_curve_of(sizes, keys, now, cache)`
#     answers an `Optional[JobCurve]`; `curve_counts(sizes)[2]` is the Rust `.2`.
#   - `teach_kind_by` takes the series as two lists (the points and the seconds of
#     each point) where Rust took a slice of pairs, and the runs as `first`, `last`.
#   - The Rust `Read` struct is `Seen`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import JobRecord
from js_sizing import Bounds, GIB, JobCurve
from js_types.sched import FarmTime, Resources
from js_placer import Curves, JobSizes, KindCurves, bounds_of, observe, set_bounds
from js_placer.sizes_kind_on import kind_curves_of
from js_placer.sizes_mean import mean_keys_of
from js_placer.sizes_profile_ahead import Ahead, CurveCache, Resource
from js_placer.sizes_profile_ahead_on import ahead_of, kind_curve_of
from js_placer.sizes_profile_on import curve_counts
from js_placer.testing import Tables, at
from js_placer.testing_curves import (
    burst_at,
    failed_of,
    memory_run_at,
    memory_run_of,
    queued_falling_back,
    queued_of,
    series_run_of,
    spec_falling_back,
    teach,
    without_series_of,
)
from js_placer.testing_sizes import booked


def _now() -> FarmTime:
    """The farm time every curve is read at."""
    return at(5_000_000)


def _sizes_in(kinds: KindCurves) -> JobSizes:
    """A history with profiles under `on`, in the kind mode `kinds`, over one host of 88
    cores."""
    var sizes = JobSizes.new().with_curves(Curves.On).with_kind_curves(kinds)
    var hosts = List[Resources]()
    hosts.append(Resources.new(88_000, 256 * GIB))
    set_bounds(sizes, bounds_of(hosts))
    return sizes^


def _bursting(start: Int) -> List[UInt16]:
    """A run of 140 s bursting to 22 cores in the four seconds from second `start`."""
    return burst_at(start, 352, 140)


def _two(n: Int) -> String:
    """`n` in decimal, zero-padded to two digits."""
    var text = String(n)
    if text.byte_length() < 2:
        var joined = "0" + text
        text = joined^
    return text^


def _flat(level: UInt16, len: Int) -> List[UInt16]:
    """`len` points of `level`."""
    var out = List[UInt16]()
    for _ in range(len):
        out.append(level)
    return out^


def _teach_kind_by(
    mut sizes: JobSizes,
    mut tables: Tables,
    kind: String,
    first: Int,
    last: Int,
    series_points: List[List[UInt16]],
    series_seconds: List[UInt32],
) raises:
    """Teaches `sizes` the runs numbered `first` up to `last` of `kind` through targets of their
    own, run `n` recording the `n`-th of the series in turn (modulo their number), each a
    series and the seconds of each of its points."""
    for n in range(first, last):
        var id = kind + "-run-" + _two(n)
        var class_ = "thin-" + _two(n)
        var spec = spec_falling_back(class_, kind)
        var at_series = n % len(series_points)
        var job = series_run_of(
            tables, id, spec^, series_points[at_series], series_seconds[at_series]
        )
        assert_true(observe(sizes, job, booked(2000, 4 * GIB)), id)


def _teach_kind(
    mut sizes: JobSizes,
    mut tables: Tables,
    kind: String,
    runs: Int,
    points: List[UInt16],
) raises:
    """Teaches `sizes` `runs` runs of `kind` through targets of their own: run `n` is of the class
    `thin-n` and names `kind` as its fallback, with the CPU series `points` (a point every 2 s).
    No target has more than one run: each has a one-run curve of its own, which a job of that
    target would book; a job of a class with no run books its kind's."""
    var series_points = List[List[UInt16]]()
    series_points.append(points.copy())
    var series_seconds = List[UInt32]()
    series_seconds.append(2)
    _teach_kind_by(sizes, tables, kind, 0, runs, series_points, series_seconds)


@fieldwise_init
struct Seen(Copyable, Movable):
    """The curves a job of a class that falls back to a kind is read by."""

    # The curve it is booked by, when it has one.
    var booked: Optional[JobCurve]
    # The curve of its kind recorded beside its flat booking, when its class has none of its own
    # and its kind has one.
    var kind: Optional[JobCurve]


def _same(a: Optional[JobCurve], b: Optional[JobCurve]) -> Bool:
    """Whether `a` and `b` are both none or both the same curve."""
    if Bool(a) != Bool(b):
        return False
    if not a:
        return True
    return a.value() == b.value()


def _curves_of(
    sizes: JobSizes, mut tables: Tables, class_: String, kind: String
) raises -> Seen:
    """The curves of the queued job of `class_` that falls back to `kind`."""
    var job = queued_falling_back(tables, "next-" + class_ + "-" + kind, class_, kind)
    var keys = mean_keys_of(job)
    var cache = CurveCache()
    var ahead = ahead_of(sizes, keys, Resource.Cpu, 0, _now(), cache)
    var booked_curve = Optional[JobCurve]()
    if ahead:
        booked_curve = ahead.value().curve.copy()
    var kind_curve = kind_curve_of(sizes, keys, _now(), cache)
    return Seen(booked_curve^, kind_curve^)


def _own_curve(
    sizes: JobSizes, mut tables: Tables, class_: String
) raises -> Optional[JobCurve]:
    """The curve of the class `class_` of a job that names no fallback, read by its own key."""
    var job = queued_of(tables, "probe-" + class_, class_)
    var keys = mean_keys_of(job)
    var cache = CurveCache()
    var ahead = ahead_of(sizes, keys, Resource.Cpu, 0, _now(), cache)
    if ahead:
        return ahead.value().curve.copy()
    return Optional[JobCurve]()


def _class_curve(
    sizes: JobSizes, mut tables: Tables, class_: String
) raises -> JobCurve:
    """The curve of the class `class_`, which it has."""
    var found = _own_curve(sizes, tables, class_)
    assert_true(Bool(found), "the class has a curve")
    return found.value().copy()


# Asserts that under `--placement-kind-curves on` the 24 runs of 24 different targets of the
# kind `early` teach the kind a curve, and that a job of a class with no run of its own books
# that curve: 22 cores at the points of the burst (seconds 20 to 23), a quarter core elsewhere.
# Catches a run taught to its class alone (the kind never learns), and a thin class that books
# flat though its kind has a curve.
def test_a_thin_class_with_a_kind_that_has_a_curve_books_the_kinds_curve() raises:
    var tables = Tables()
    var sizes = _sizes_in(KindCurves.On)
    _teach_kind(sizes, tables, "early", 24, _bursting(20))
    var kind = _class_curve(sizes, tables, "early")
    var got = _curves_of(sizes, tables, "cold", "early")
    assert_true(_same(got.booked, Optional[JobCurve](kind.copy())))
    assert_true(_same(got.kind, Optional[JobCurve](kind.copy())))
    assert_equal(kind.value_at(19_999), UInt64(250))
    assert_equal(kind.value_at(20_000), UInt64(22_000))
    assert_equal(kind.value_at(23_999), UInt64(22_000))
    assert_equal(kind.value_at(24_000), UInt64(250))
    assert_false(Bool(_own_curve(sizes, tables, "cold")), "no curve of its own")


# Asserts that a thin class books its kind's curve whatever the kind's checks say, and flat only
# when its kind has no curve: a kind of one run (none scored), a kind of 23 (15 scored, short of
# 16) and a kind whose curve predicts no better than its flat level (runs flat at one core or
# two, by turns) each give the kind curve, booked and recorded; a kind with no profile, and one
# whose runs recorded no series, give none. Catches a kind curve the checks still gate, and one
# read for a kind that has kept no run.
def test_a_thin_class_books_its_kinds_curve_whatever_the_kinds_checks() raises:
    var tables = Tables()
    var sizes = _sizes_in(KindCurves.On)
    _teach_kind(sizes, tables, "single", 1, _bursting(20))
    _teach_kind(sizes, tables, "short", 23, _bursting(20))
    var level_points = List[List[UInt16]]()
    level_points.append(_flat(16, 10))
    level_points.append(_flat(32, 10))
    var level_seconds = List[UInt32]()
    level_seconds.append(1)
    level_seconds.append(1)
    _teach_kind_by(sizes, tables, "level", 0, 24, level_points, level_seconds)
    var kinds = List[String]()
    kinds.append("single")
    kinds.append("short")
    kinds.append("level")
    for kind in kinds:
        var got = _curves_of(sizes, tables, "cold", kind)
        var curve = _class_curve(sizes, tables, kind)
        assert_true(_same(got.booked, Optional[JobCurve](curve.copy())), kind)
        assert_true(_same(got.kind, Optional[JobCurve](curve.copy())), kind)
    var spec = spec_falling_back("bare-target", "bare")
    var bare = without_series_of(tables, "bare-run", spec^)
    assert_true(observe(sizes, bare, booked(2000, 4 * GIB)))
    var flat_kinds = List[String]()
    flat_kinds.append("bare")
    flat_kinds.append("unknown")
    for kind in flat_kinds:
        var got = _curves_of(sizes, tables, "cold", kind)
        assert_false(Bool(got.booked), kind)
        assert_false(Bool(got.kind), kind)


# Asserts that a class that passes its own checks books its own curve, never its kind's, and
# records no kind curve: the class bursts at second 20 and its kind at second 60. Catches a
# kind read in place of a class that passes.
def test_a_passing_class_books_its_own_curve_and_not_its_kinds() raises:
    var tables = Tables()
    var sizes = _sizes_in(KindCurves.On)
    teach(sizes, tables, "own", 24, _bursting(20))
    _teach_kind(sizes, tables, "late", 24, _bursting(60))
    var own = _class_curve(sizes, tables, "own")
    assert_false(own == _class_curve(sizes, tables, "late"))
    var got = _curves_of(sizes, tables, "own", "late")
    assert_true(_same(got.booked, Optional[JobCurve](own^)))
    assert_false(Bool(got.kind))


def _mode_case(kinds: KindCurves, books: Bool, records: Bool) raises:
    """Asserts what a thin class whose kind passes is booked and recorded under `kinds`."""
    var tables = Tables()
    var sizes = _sizes_in(kinds)
    _teach_kind(sizes, tables, "early", 24, _bursting(20))
    var got = _curves_of(sizes, tables, "cold", "early")
    assert_equal(Bool(got.booked), books, kinds.as_str() + ": booked")
    assert_equal(Bool(got.kind), records, kinds.as_str() + ": recorded")
    var taught = Bool(_own_curve(sizes, tables, "early"))
    assert_equal(taught, records, kinds.as_str() + ": the kind's profile")


# Asserts the three kind modes for a thin class whose kind passes: `on` books the kind's curve
# and records it; `shadow` records it and books flat; `off` neither, and teaches the kind
# nothing, so the kind has no profile though 24 of its runs were observed. Catches a shadow
# that books, and an off that still teaches or reads the kind.
def test_shadow_records_the_kinds_curve_and_off_neither_teaches_nor_reads_it() raises:
    _mode_case(KindCurves.On, True, True)
    _mode_case(KindCurves.Shadow, False, True)
    _mode_case(KindCurves.Off, False, False)


# Asserts that `off` reads no kind curve even when the kind's key holds a passing profile of
# its own (a class named as the kind is, taught directly): the mode, not the profile, decides.
# Catches a fallback read whatever the mode.
def test_off_reads_no_kind_curve_though_the_kinds_profile_passes() raises:
    var tables = Tables()
    var sizes = _sizes_in(KindCurves.Off)
    teach(sizes, tables, "early", 24, _bursting(20))
    var got = _curves_of(sizes, tables, "cold", "early")
    assert_false(Bool(got.booked))
    assert_false(Bool(got.kind))


# Asserts that a run of a target that is no success counts in its kind's check 4 as a run with
# no usable series, and that the kind keeps its curve: once 5 of its last 16 runs failed (11 of
# 16 usable, under the 12 of check 4) the kind no longer counts as usable on `/metrics`, and a
# thin class still books the kind's curve, unchanged. Catches a failed run left out of its
# kind's window, and a kind curve check 4 still turns flat.
def test_a_failed_run_counts_in_its_kinds_window_and_the_kind_keeps_its_curve() raises:
    var tables = Tables()
    var sizes = _sizes_in(KindCurves.On)
    _teach_kind(sizes, tables, "early", 24, _bursting(20))
    var before = _curves_of(sizes, tables, "cold", "early")
    assert_true(Bool(before.booked))
    var counts = curve_counts(sizes)
    assert_equal(UInt64(counts[2].usable), UInt64(1), "the kind alone")
    for n in range(5):
        var spec = spec_falling_back("failing-" + String(n), "early")
        var job = failed_of(tables, "failed-" + String(n), spec^)
        _ = observe(sizes, job, booked(2000, 4 * GIB))
    var after_counts = curve_counts(sizes)
    assert_equal(UInt64(after_counts[2].usable), UInt64(0), "5 failed runs")
    var after = _curves_of(sizes, tables, "cold", "early")
    assert_true(_same(after.booked, before.booked))


# Asserts the words of the kind mode: `off`, `shadow` and `on` read as the mode they name and
# spell it back; an upper-case, padded or empty word is none; and the mode is `on` unless set,
# so a job whose class has no curve books its kind's. Catches a parse that ignores case or trims,
# and a default that books flat where the kind has a curve.
def test_the_kind_modes_are_read_by_their_words_and_on_is_the_default() raises:
    var all = List[KindCurves]()
    all.append(KindCurves.Off)
    all.append(KindCurves.Shadow)
    all.append(KindCurves.On)
    for kinds in all:
        var parsed = KindCurves.parse(kinds.as_str())
        assert_true(Bool(parsed) and parsed.value() == kinds)
    assert_equal(KindCurves.Off.as_str(), "off")
    assert_equal(KindCurves.Shadow.as_str(), "shadow")
    assert_equal(KindCurves.On.as_str(), "on")
    var words = List[String]()
    words.append("On")
    words.append(" on")
    words.append("")
    for word in words:
        assert_false(Bool(KindCurves.parse(word)), word)
    assert_true(KindCurves.default() == KindCurves.On)
    assert_true(kind_curves_of(JobSizes.new()) == KindCurves.On)


# Asserts that a history that knows no host reads no kind curve and no term of any class: a
# class and a kind taught 24 runs, read before any host's bounds are set, answer none of
# `ahead_of` and `kind_curve_of`; with the bounds set the kind answers its
# curve. Catches a curve read with no host to hold it to.
def test_a_history_that_knows_no_host_reads_no_curve_of_a_class_or_its_kind() raises:
    var tables = Tables()
    var sizes = _sizes_in(KindCurves.On)
    _teach_kind(sizes, tables, "early", 24, _bursting(20))
    var unbounded = JobSizes.new().with_curves(Curves.On).with_kind_curves(KindCurves.On)
    _teach_kind(unbounded, tables, "late", 24, _bursting(20))
    var job = queued_falling_back(tables, "next-cold-late", "cold", "late")
    var keys = mean_keys_of(job)
    var cache = CurveCache()
    assert_false(Bool(kind_curve_of(unbounded, keys, _now(), cache)))
    var ahead = ahead_of(unbounded, keys, Resource.Cpu, 0, _now(), cache)
    assert_false(Bool(ahead))
    var early = queued_falling_back(tables, "next-cold-early", "cold", "early")
    var early_keys = mean_keys_of(early)
    assert_true(Bool(kind_curve_of(sizes, early_keys, _now(), cache)))


def _teach_kind_memory(
    mut sizes: JobSizes,
    mut tables: Tables,
    kind: String,
    runs: Int,
    secs: Int,
    mib: UInt32,
) raises:
    """Teaches `sizes` `runs` memory runs of `kind` through targets of their own: run `n` is of the
    class `thin-mem-n` and names `kind` as its fallback, holding `mib` MiB for `secs` seconds (a
    point a second)."""
    for n in range(runs):
        var id = kind + "-mem-" + _two(n)
        var class_ = "thin-mem-" + _two(n)
        var spec = spec_falling_back(class_, kind)
        var points = List[UInt32]()
        for _ in range(secs):
            points.append(mib)
        var job = memory_run_of(tables, id, spec^, 1, points)
        assert_true(observe(sizes, job, booked(2000, 4 * GIB)), id)


def _memory_ahead(
    sizes: JobSizes, mut tables: Tables, class_: String, kind: String, age_ms: UInt64
) raises -> Ahead:
    """What the queued job of `class_`, which falls back to `kind` and is `age_ms` old, is
    charged of memory."""
    var job = queued_falling_back(
        tables, "mem-" + class_ + "-" + kind + "-" + String(age_ms), class_, kind
    )
    var keys = mean_keys_of(job)
    var cache = CurveCache()
    var ahead = ahead_of(sizes, keys, Resource.Memory, age_ms, _now(), cache)
    assert_true(Bool(ahead), "bounds are known")
    return ahead.value().copy()


def _memory_mode_case(kinds: KindCurves, has_curve: Bool) raises:
    """Asserts what a job of the class `cold` that names `early` is charged of memory under
    `kinds`: twenty points of 1 GiB, or no curve and no kept run."""
    var tables = Tables()
    var sizes = _sizes_in(kinds)
    _teach_kind_memory(sizes, tables, "early", 3, 20, 1_024)
    var got = _memory_ahead(sizes, tables, "cold", "early", 0)
    assert_equal(got.has_run, has_curve, kinds.as_str())
    assert_equal(Bool(got.curve), has_curve, kinds.as_str())
    if has_curve:
        var values = got.curve.value().values()
        assert_equal(len(values), 20, kinds.as_str())
        for value in values:
            assert_equal(value, GIB, kinds.as_str())


# Asserts that a job whose class and target class have no memory run is charged its kind's
# memory curve under `--placement-kind-curves on` and its flat figure otherwise: three runs of
# 20 s at 1 GiB, taught through classes of their own that name the kind `early`, give a job of
# the class `cold` that names `early` twenty points of 1 GiB under `on`, and no curve, and no
# kept run, under `shadow` and `off`. Catches a memory curve read from the kind whatever the
# mode, and a kind's memory curve never read.
def test_a_job_with_no_memory_run_of_its_own_is_charged_its_kinds_memory_curve_under_on_only() raises:
    _memory_mode_case(KindCurves.On, True)
    _memory_mode_case(KindCurves.Shadow, False)
    _memory_mode_case(KindCurves.Off, False)


def _outlived_case(kinds: KindCurves) raises:
    """Asserts what a job of `own` that falls back to `early` is charged of memory at 15 s, 40 s
    and 5 s of age under `kinds`."""
    var tables = Tables()
    var sizes = _sizes_in(kinds)
    for n in range(3):
        var points = List[UInt32]()
        for _ in range(10):
            points.append(1_024)
        var own = memory_run_at(tables, "own-" + String(n), "own", 1, points)
        assert_true(observe(sizes, own, booked(2000, 4 * GIB)), "own-" + String(n))
    _teach_kind_memory(sizes, tables, "early", 3, 30, 2_048)
    var ages = List[UInt64]()
    ages.append(15_000)
    ages.append(40_000)
    for age_ms in ages:
        var got = _memory_ahead(sizes, tables, "own", "early", age_ms)
        var label = kinds.as_str() + " " + String(age_ms) + " ms old"
        assert_false(Bool(got.curve), label)
        assert_true(got.has_run, label)
        assert_equal(got.flat, GIB, label)
    var own_ahead = _memory_ahead(sizes, tables, "own", "early", 5_000)
    assert_true(Bool(own_ahead.curve), kinds.as_str())
    var values = own_ahead.curve.value().values()
    assert_equal(len(values), 5, kinds.as_str())
    for value in values:
        assert_equal(value, GIB, kinds.as_str())


# Asserts that a job that has outlived the runs of its own class has no curve, in every kind mode,
# and is charged its class's flat figure, not its kind's memory curve: the class `own` kept runs of
# 10 s at 1 GiB, its kind `early` runs of 30 s at 2 GiB. A job of `own` 15 s old, and one 40 s old,
# have no curve, a kept run and a flat figure of 1 GiB; a job 5 s old is charged its class's five
# points left of 1 GiB and nothing after them, with no kind's curve following. Catches an
# outlived job, or one within its class's runs, charged the kind's long compiles.
def test_a_job_that_outlived_its_class_s_memory_runs_is_charged_its_flat_figure_not_its_kinds_curve() raises:
    _outlived_case(KindCurves.On)
    _outlived_case(KindCurves.Shadow)
    _outlived_case(KindCurves.Off)


def main() raises:
    test_a_thin_class_with_a_kind_that_has_a_curve_books_the_kinds_curve()
    test_a_thin_class_books_its_kinds_curve_whatever_the_kinds_checks()
    test_a_passing_class_books_its_own_curve_and_not_its_kinds()
    test_shadow_records_the_kinds_curve_and_off_neither_teaches_nor_reads_it()
    test_off_reads_no_kind_curve_though_the_kinds_profile_passes()
    test_a_failed_run_counts_in_its_kinds_window_and_the_kind_keeps_its_curve()
    test_the_kind_modes_are_read_by_their_words_and_on_is_the_default()
    test_a_history_that_knows_no_host_reads_no_curve_of_a_class_or_its_kind()
    test_a_job_with_no_memory_run_of_its_own_is_charged_its_kinds_memory_curve_under_on_only()
    test_a_job_that_outlived_its_class_s_memory_runs_is_charged_its_flat_figure_not_its_kinds_curve()
    print("test_sizes_kind: PASS")
