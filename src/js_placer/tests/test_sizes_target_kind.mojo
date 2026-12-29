# Ported from crates/js-sched-placer/src/sizes_target_kind_tests.rs (all of its tests are here),
# with one test of this file's own
# (`test_a_target_kind_class_is_hashed_as_the_rust_crate_hashes_it_and_reads_two_words_of_a_longer_key`).
#
# A job's target kind class (`target_kind_key_of`): the class of its history key's target and
# program, every action of its target its kind's program ran, which every run teaches and which a
# new action whose target class has kept no run is read by before its kind.
#
# Differences from the Rust file: `a_restarted_server_keeps_the_target_kind_class_s_memory_runs`
# has no SchedPlacer: a server is a `JobSizes` over one host of 88 cores and 256 GiB
# (`js_placer.testing_stored.sizes_in`), `load_sizes`, `begin_teaching`, `teach` and
# `sizes_pass` stand for the placer's start and pass, as in test_sizes_target.mojo.
# `mean_memory_of` (a test-only method of the Rust file `sizes_mean_tests.rs`) is
# `_mean_memory_of` below. A `Duration` is nanoseconds.

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Booked, CpuPeak, JobEnd, JobRecord, JobSpec
from js_sizing import Bounds, Day, Key
from js_types import CpuSeries, HistoryKey, Labels, MemorySeries

from js_placer import (
    BRIDGE_PAGES,
    Curves,
    JobSizes,
    KindCurves,
    TermSource,
    begin_teaching,
    key_of,
    load_sizes,
    observe,
    set_bounds,
    teach,
)
from js_placer.sizes_mean import MeanKeys, mean_keys_of
from js_placer.sizes_mean_on import class_mean_memory_of, mean_memory_under
from js_placer.sizes_profile_ahead import Ahead, CurveCache, Resource
from js_placer.sizes_profile_ahead_on import ahead_of, kind_curve_of
from js_placer.sizes_profile_on import memory_charge_of
from js_placer.sizes_target import target_key_of, target_kind_key_of
from js_placer.testing import Tables, at
from js_placer.testing_curves import memory_run_of, queued_spec, run_booking, spec_of_action
from js_placer.testing_sizes import (
    GIB,
    MIB,
    booked,
    exited,
    needs,
    of_class,
    output,
    ran,
    ran_for,
    sizes_pass,
)
from js_placer.testing_stored import sizes_in as placer_in

# The farm time of the placers: after every run the tests record.
comptime NOW_MS: UInt64 = 5_000_000

# The program of every Mojo compile, as a history key names it.
comptime COMPILE = "komira/tools/build/mojo/__mojo_compile__/mojo_compile"

# The `size-class` labels of `run_sql_tests`'s coverage compiles and test compiles.
comptime COV = "run-sql-tests.mojo-compile.cov.build"
comptime TESTS = "run-sql-tests.mojo-compile.tests.build"

# The `size-fallback` label of every Mojo compile: its kind.
comptime KIND = "mojo-compile.build.kind"

# The first two words of every history key of `run_sql_tests`'s compiles: its target and program.
comptime WORDS = "komira//src/sql_shell:run_sql_tests " + COMPILE


def _secs(n: UInt64) -> UInt64:
    """A duration of `n` seconds, in nanoseconds."""
    return n * 1_000_000_000


# The history key of `run_sql_tests`'s compile of `test` under `dir`.
def _action(dir: String, test: String) -> String:
    return String(WORDS, " ", dir, "/tests/", test, "/", test)


# The spec of `run_sql_tests`'s coverage compile of `test`.
def _cov(test: String) raises -> JobSpec:
    return spec_of_action(_action("cov", test), String(COV), String(KIND))


# The spec of `run_sql_tests`'s test compile of `test`.
def _tests(test: String) raises -> JobSpec:
    return spec_of_action(_action("tests", test), String(TESTS), String(KIND))


# The spec of a compile of another target of the kind, `json`'s library.
def _json() raises -> JobSpec:
    var key = String("komira//src/json:json ", COMPILE, " ungated/json.mojoc")
    return spec_of_action(key, "json.mojo-compile.ungated.build", String(KIND))


# The queued probe of `spec`.
def _probe(var spec: JobSpec) raises -> JobRecord:
    var tables = Tables()
    return queued_spec(tables, "probe", spec^)


# The target kind class's key of a queued job of `spec`.
def _target_kind_of(var spec: JobSpec) raises -> Optional[Key]:
    return target_kind_key_of(_probe(spec^))


# The spec of a job whose history key is `key` and that names no label.
def _keyed(key: String) raises -> JobSpec:
    var spec = of_class(String(TESTS), needs(0, 0))
    spec.labels = Labels()
    spec.history_key = Optional[HistoryKey](HistoryKey.parse(key))
    return spec^


# A history over hosts of 64 GiB and 32 cores, 4 GiB booked cold, that keeps the profiles
# `curves` names and teaches the kinds as `kinds` says.
def _sizes_under(curves: Curves, kinds: KindCurves) -> JobSizes:
    var sizes = JobSizes.new().with_curves(curves).with_kind_curves(kinds)
    set_bounds(sizes, Optional[Bounds](Bounds(4 * GIB, 64 * GIB, 32_000)))
    return sizes^


# Teaches `sizes` the run `id` of `spec` that exited 0 having held `peak`.
def _teach_peak(
    mut tables: Tables, mut sizes: JobSizes, id: String, var spec: JobSpec, peak: UInt64
) raises:
    var wide = booked(2_000, 32 * GIB)
    var end = exited(0, peak, _secs(10))
    var job = ran(tables, id, Optional[String](), spec^, wide, end^)
    assert_true(observe(sizes, job, wide), id)


# The flat figure on `day` of a job whose figure `keys` read, under the bounds the history
# holds; nothing while no host's bounds are known (`mean_memory_of` of `sizes_mean_tests.rs`).
def _mean_memory_of(sizes: JobSizes, keys: MeanKeys, day: Day) -> Optional[UInt64]:
    if not sizes.bounds:
        return Optional[UInt64]()
    return Optional[UInt64](mean_memory_under(sizes, keys, day, sizes.bounds.value()))


def _is(found: Optional[Key], want: Key) -> Bool:
    """Whether `found` is `Some(want)`."""
    return Bool(found) and found.value() == want


# Asserts a job's target kind class is named by its history key's first two words when a third
# follows them: a coverage compile and a test compile of `run_sql_tests` share it, a compile of
# another target has another, and it is neither the class of a history key of those two words
# (it is a key of `target-kind`, NUL and them) nor the test compile's target class. A job has
# none with no history key, with a key of one or two words, or with an empty word among the first
# three (two spaces in a row, a space at the end). Catches the class read from the label, from a
# key of no output path (which would name one action's class twice) or across targets, and a
# target kind class that a job naming its two words as its own key would share, or that is the
# target class itself.
def test_a_job_s_target_kind_class_is_its_history_key_s_target_and_program() raises:
    var target_kind = _target_kind_of(_cov("test_run_sql_q6")).value().copy()
    assert_true(_is(_target_kind_of(_tests("test_run_sql_cte")), target_kind), "a test compile")
    assert_false(_is(_target_kind_of(_json()), target_kind), "another target")
    assert_true(key_of(_probe(_keyed(String(WORDS)))) != target_kind, "a key of the two words")
    var target = target_key_of(_probe(_tests("test_run_sql_cte")))
    assert_false(_is(target, target_kind), "the target class")
    assert_false(Bool(_target_kind_of(of_class(String(TESTS), needs(0, 0)))), "no history key")
    assert_false(Bool(_target_kind_of(_keyed(String(WORDS)))), "two words")
    assert_false(
        Bool(_target_kind_of(_keyed("komira//src/sql_shell:run_sql_tests"))), "one word"
    )
    var gap = String("komira//src/sql_shell:run_sql_tests  ", COMPILE, " cov/x")
    assert_false(Bool(_target_kind_of(_keyed(gap))), "two spaces in a row")
    assert_false(Bool(_target_kind_of(_keyed(String(WORDS, " ")))), "a space at the end")


# Asserts the target kind class's shape is the hash the Rust crate gives it, so a row of it one
# server writes is the row the other reads: the first 8 bytes, big-endian, of the SHA-256 of
# `target-kind`, NUL, `run_sql_tests`'s target, a space and its program (14992549071714341261,
# as `hashlib.sha256` computes it). A key of more than three words, an output path with a space
# in it, has the same class as a path of one word, and so has a key whose third word is the rest
# of it after the second space, a space and `x` (Rust's `splitn(3, ' ')` reads the rest whole, so
# it is not empty). Catches a hash of other bytes (no NUL, the label's prefix, the whole key),
# which would key the class's stored rows apart from the Rust crate's, and a key split on every
# space, which would refuse a path with a space or a third word that starts with one.
def test_a_target_kind_class_is_hashed_as_the_rust_crate_hashes_it_and_reads_two_words_of_a_longer_key() raises:
    var target_kind = _target_kind_of(_cov("test_run_sql_q6")).value().copy()
    assert_equal(target_kind.shape().value, UInt64(14992549071714341261))
    var longer = String(WORDS, " cov/tests/a b/c")
    assert_true(_is(_target_kind_of(_keyed(longer)), target_kind), "a path with a space")
    assert_true(_is(_target_kind_of(_keyed(String(WORDS, " x"))), target_kind), "a path of one byte")
    var spaced = String(WORDS, "  x")
    assert_true(_is(_target_kind_of(_keyed(spaced)), target_kind), "a third word read whole")


# Asserts every run teaches its target kind class, and a coverage compile whose own class and
# target class have no sample has its target kind class's mean as its flat figure, before its
# kind's: two test compiles of `run_sql_tests` peaked at 10 GiB and `json`'s library at 1 GiB, so
# the kind's mean is 7 GiB and the target kind class's 10 GiB. Once a coverage compile of the
# target peaked at 15 GiB its target class's 15 GiB comes first. Catches the target kind class
# not taught, read after the kind, or read before the target class.
def test_a_new_coverage_compile_s_flat_figure_is_its_target_s_compiles_of_its_kind() raises:
    var tables = Tables()
    var sizes = _sizes_under(Curves.Off, KindCurves.Off)
    _teach_peak(tables, sizes, "cte", _tests("test_run_sql_cte"), 10 * GIB)
    _teach_peak(tables, sizes, "csv", _tests("test_run_sql_csv"), 10 * GIB)
    _teach_peak(tables, sizes, "json", _json(), GIB)
    var kind = key_of(_probe(of_class(String(KIND), needs(0, 0))))
    assert_true(class_mean_memory_of(sizes, kind, Day(0)) == Optional[UInt64](7 * GIB))
    var first = queued_spec(tables, "q6-first", _cov("test_run_sql_q6"))
    assert_true(_mean_memory_of(sizes, mean_keys_of(first), Day(0)) == Optional[UInt64](10 * GIB))
    _teach_peak(tables, sizes, "window", _cov("test_run_sql_window"), 15 * GIB)
    var second = queued_spec(tables, "q6-second", _cov("test_run_sql_q6"))
    assert_true(_mean_memory_of(sizes, mean_keys_of(second), Day(0)) == Optional[UInt64](15 * GIB))


def _rep32(value: UInt32, n: Int) -> List[UInt32]:
    var out = List[UInt32]()
    for _ in range(n):
        out.append(value)
    return out^


# A successful run `id` of `spec` of `secs` seconds that records a CPU series of `cpu` sixteenths
# of a core at every point (two seconds a point) and a memory series of 1 GiB at every second.
def _cpu_run(mut tables: Tables, id: String, var spec: JobSpec, cpu: UInt16, secs: Int) raises -> JobRecord:
    var wall = UInt64(secs)
    var used = UInt64(cpu) * wall * 62_500 * 1000
    var out = output(GIB, used)
    var points = List[UInt16]()
    for _ in range(secs // 2):
        points.append(cpu)
    out.cpu_series = CpuSeries.new(2, points^, wall * 1_000_000, False)
    out.memory_series = MemorySeries.new(1, _rep32(1_024, secs), wall * 1_000_000, False)
    var usage = out.usage.value().copy()
    usage.cpu_peak = Optional[CpuPeak]()
    out.usage = Optional(usage^)
    return ran_for(
        tables,
        id,
        Optional[String](),
        spec^,
        booked(2_000, 4 * GIB),
        JobEnd.exited(0, out^),
        _secs(wall),
    )


@fieldwise_init
struct _Read(Copyable, Movable):
    """What a probe of a spec reads of its CPU at age 0: the source of its term, its curve's
    first value, its flat figure, and whether it has a kind curve."""

    var source: TermSource
    var first: Optional[UInt64]
    var flat: UInt64
    var kind_curve: Bool


# What a queued probe of `spec` reads of its CPU at age 0 in `sizes`.
def _read(sizes: JobSizes, var spec: JobSpec) raises -> _Read:
    var keys = mean_keys_of(_probe(spec^))
    var now = at(NOW_MS)
    var cache = CurveCache()
    var ahead = ahead_of(sizes, keys, Resource.Cpu, 0, now, cache)
    var kind_curve = kind_curve_of(sizes, keys, now, cache)
    assert_true(Bool(ahead), "bounds are known")
    var read = ahead.value().copy()
    var first = Optional[UInt64]()
    if read.curve:
        first = Optional[UInt64](read.curve.value().value_at(0))
    return _Read(read.source, first, read.flat, Bool(kind_curve))


# Asserts a coverage compile whose target's test compile kept a CPU run is read by that run's
# curve (counted as its target's, 4 cores at age 0) with that class's CPU as its flat figure
# (3,999 millicores: the run's CPU time over the wall time its record holds, a little over its
# 20 s), and has no kind curve; while a compile of another target of the kind, whose target kind
# class kept none, has the kind's curve and the kind's median CPU (999 millicores, of the test
# compile's 4 cores and `json`'s two runs of 1 core, measured the same way). Catches the target
# kind class left out of the CPU chain, the flat CPU or the kind curve's test, each of which
# would read the kind's mixed runs for every coverage compile.
def test_a_new_coverage_compile_is_read_by_its_target_s_cpu_curve_before_its_kind_s() raises:
    var tables = Tables()
    var sizes = _sizes_under(Curves.On, KindCurves.On)
    var run = _cpu_run(tables, "cte", _tests("test_run_sql_cte"), 64, 20)
    assert_true(observe(sizes, run, booked(2_000, 4 * GIB)), "cte")
    var ids: List[String] = ["json-0", "json-1"]
    for i in range(2):
        var json = _cpu_run(tables, ids[i], _json(), 16, 20)
        assert_true(observe(sizes, json, booked(2_000, 4 * GIB)), ids[i])
    var new = _read(sizes, _cov("test_run_sql_q6"))
    assert_true(new.source == TermSource.Target, "read as its target's")
    assert_true(new.first == Optional[UInt64](4_000), "4 cores at age 0")
    assert_equal(new.flat, UInt64(3_999))
    assert_false(new.kind_curve, "no kind curve")
    var key = String("komira//src/csv:csv ", COMPILE, " ungated/csv.mojoc")
    var other = _read(sizes, spec_of_action(key, "csv.mojo-compile.ungated.build", String(KIND)))
    assert_true(other.source == TermSource.Kind, "read as its kind's")
    assert_equal(other.flat, UInt64(999))
    assert_true(other.kind_curve, "a kind curve")


def _concat(a: List[UInt32], b: List[UInt32]) -> List[UInt32]:
    var out = a.copy()
    for i in range(len(b)):
        out.append(b[i])
    return out^


# Asserts a restarted server keeps the target kind class's memory runs: a test compile of
# `run_sql_tests` with a whole memory series, taught to one server, gives the next server's
# target kind class a kept run and a coverage compile's own class and target class none. Catches
# the class's profile learned and never written, which would charge every new coverage compile
# its kind's curve again after each restart.
def test_a_restarted_server_keeps_the_target_kind_class_s_memory_runs() raises:
    var tables = Tables()
    var first = placer_in(Curves.On)
    assert_false(Bool(load_sizes(tables.jobs, first)))
    var teaching = begin_teaching(tables.jobs, first, at(NOW_MS), BRIDGE_PAGES)
    _ = teach(first, teaching^, at(NOW_MS))
    var points = _concat(_rep32(2_048, 8), _rep32(10_240, 67))
    var run = memory_run_of(tables, "cte", _tests("test_run_sql_cte"), 8, points)
    assert_true(observe(first, run, run_booking()))
    _ = sizes_pass(tables, first, at(NOW_MS))
    var second = placer_in(Curves.On)
    assert_true(Bool(load_sizes(tables.jobs, second)))
    var job = _probe(_cov("test_run_sql_q6"))
    var now = at(NOW_MS)
    var target_kind = target_kind_key_of(job).value().copy()
    var curve = memory_charge_of(second, target_kind, 4 * GIB, now)
    assert_true(Bool(curve), "the target kind class's kept run")
    var charge = curve.value().mean_charge(0, Optional[UInt64]())
    assert_true(Bool(charge))
    assert_equal(charge.value()[0], 2_048 * MIB)
    var target = target_key_of(job).value().copy()
    assert_false(Bool(memory_charge_of(second, target, 4 * GIB, now)), "the target class")
    assert_false(Bool(memory_charge_of(second, key_of(job), 4 * GIB, now)), "its own class")


# Teaches `sizes` the successful run `id` of `spec` whose memory series is `secs` points of `mib`
# MiB, one second a point.
def _teach_memory_run(
    mut tables: Tables, mut sizes: JobSizes, id: String, var spec: JobSpec, secs: Int, mib: UInt32
) raises:
    var run = memory_run_of(tables, id, spec^, 1, _rep32(mib, secs))
    assert_true(observe(sizes, run, run_booking()), id)


# A history that keeps profiles and reads the kinds' curves, taught a test compile of
# `run_sql_tests` that names no label (so its run teaches its own class and its target kind
# class, not the kind), 20 s at 2 GiB, and `json`'s library 40 s at 1 GiB: the target kind
# class's curve is twenty points of 2 GiB and the kind's forty of 1 GiB, no point of either a
# mean of two runs.
def _memory_history(mut tables: Tables) raises -> JobSizes:
    var sizes = _sizes_under(Curves.On, KindCurves.On)
    var cte = _keyed(_action("tests", "test_run_sql_cte"))
    _teach_memory_run(tables, sizes, "cte", cte^, 20, 2_048)
    _teach_memory_run(tables, sizes, "json", _json(), 40, 1_024)
    return sizes^


def _held(var into: List[UInt64], value: UInt64, n: Int) -> List[UInt64]:
    """`into` followed by `n` points of `value`."""
    for _ in range(n):
        into.append(value)
    return into^


# What a queued probe of `spec`, at age 0, is charged of memory.
def _memory_read(sizes: JobSizes, var spec: JobSpec) raises -> Ahead:
    var keys = mean_keys_of(_probe(spec^))
    var cache = CurveCache()
    var ahead = ahead_of(sizes, keys, Resource.Memory, 0, at(NOW_MS), cache)
    assert_true(Bool(ahead), "bounds are known")
    return ahead.value().copy()


# Asserts `read` is a curve of the points `expected`, read from the class `source` names.
def _assert_charged(read: Ahead, source: TermSource, expected: List[UInt64], label: String) raises:
    assert_true(read.source == source, label)
    assert_true(Bool(read.curve), label)
    assert_true(read.curve.value().values() == expected, label)


# Asserts a coverage compile whose own class and target class have kept no memory run is
# charged its target kind class's memory curve, and past that curve's end its kind's: in
# `_memory_history` a new coverage compile of `run_sql_tests` is charged twenty points of
# 2 GiB (the test compile's run) and then twenty of 1 GiB (`json`'s run past 20 s), counted as
# its target's. Catches the target kind class left out of the memory chain, which would charge
# the compile the kind's forty points of 1 GiB, and the kind read before the target kind class.
def test_a_new_coverage_compile_s_memory_is_its_target_kind_class_s_curve_before_its_kind_s() raises:
    var tables = Tables()
    var sizes = _memory_history(tables)
    var expected = _held(_held(List[UInt64](), 2 * GIB, 20), GIB, 20)
    var read = _memory_read(sizes, _cov("test_run_sql_q6"))
    _assert_charged(read, TermSource.Target, expected, "the target kind class's, then the kind's")


# Asserts a coverage compile whose target class has kept a memory run is charged that class's
# curve before its target kind class's: `_memory_history` and a coverage compile of
# `run_sql_tests` of 10 s at 3 GiB (taught to the target class, the target kind class and the
# kind) charge a new coverage compile ten points of 3 GiB (its target class's), then the target
# kind class's ten of 2 GiB past the coverage run's end (the test compile alone runs there), then
# the kind's twenty of 1 GiB. Catches the target kind class read before the target class (its
# first ten points are a mean of the coverage run and the test compile's, not 3 GiB), and the
# target kind class left out of the chain, which would charge 1 GiB from 10 s on.
def test_a_new_coverage_compile_s_memory_is_its_target_class_s_curve_before_its_target_kind_class_s() raises:
    var tables = Tables()
    var sizes = _memory_history(tables)
    _teach_memory_run(tables, sizes, "window", _cov("test_run_sql_window"), 10, 3_072)
    var expected = _held(_held(_held(List[UInt64](), 3 * GIB, 10), 2 * GIB, 10), GIB, 20)
    var read = _memory_read(sizes, _cov("test_run_sql_q6"))
    _assert_charged(read, TermSource.Target, expected, "the target class's first")


# Asserts a compile with no target kind class, its history key `run_sql_tests`'s target and
# program with no output path, is charged its kind's memory curve as before: in
# `_memory_history` it is charged the kind's forty points of 1 GiB, counted as its kind's,
# while a coverage compile of the target, with an output path, is charged the target kind
# class's twenty points of 2 GiB first. Catches a target kind class read for a key with no
# output path, and the target kind class left out of the memory chain, which would charge the
# two compiles alike.
def test_a_compile_with_no_target_kind_class_is_charged_its_kind_s_memory_curve() raises:
    var tables = Tables()
    var sizes = _memory_history(tables)
    var pathless = String(WORDS)
    var spec = spec_of_action(pathless, String(COV), String(KIND))
    assert_false(Bool(_target_kind_of(spec^)), "no target kind class")
    var read = _memory_read(sizes, spec_of_action(pathless, String(COV), String(KIND)))
    _assert_charged(read, TermSource.Kind, _held(List[UInt64](), GIB, 40), "the kind's")
    var with_path = _memory_read(sizes, _cov("test_run_sql_q6"))
    assert_true(Bool(with_path.curve), "a coverage compile's curve")
    var values = with_path.curve.value().values()
    assert_true(len(values) >= 20, "a coverage compile's points")
    for i in range(20):
        assert_equal(values[i], 2 * GIB, "a coverage compile's point " + String(i))


def main() raises:
    test_a_job_s_target_kind_class_is_its_history_key_s_target_and_program()
    test_a_target_kind_class_is_hashed_as_the_rust_crate_hashes_it_and_reads_two_words_of_a_longer_key()
    test_a_new_coverage_compile_s_flat_figure_is_its_target_s_compiles_of_its_kind()
    test_a_new_coverage_compile_is_read_by_its_target_s_cpu_curve_before_its_kind_s()
    test_a_restarted_server_keeps_the_target_kind_class_s_memory_runs()
    var failed = String()
    try:
        test_a_new_coverage_compile_s_memory_is_its_target_kind_class_s_curve_before_its_kind_s()
    except e:
        failed += " target-kind-before-kind(" + String(e) + ")"
    try:
        test_a_new_coverage_compile_s_memory_is_its_target_class_s_curve_before_its_target_kind_class_s()
    except e:
        failed += " target-before-target-kind(" + String(e) + ")"
    try:
        test_a_compile_with_no_target_kind_class_is_charged_its_kind_s_memory_curve()
    except e:
        failed += " no-target-kind(" + String(e) + ")"
    raise Error("CHECK: the new memory tests that failed:" + failed)
    print("test_sizes_target_kind: PASS")
