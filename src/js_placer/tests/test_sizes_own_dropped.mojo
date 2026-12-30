# Ported from crates/js-sched-placer/src/memory_own_dropped_tests.rs (both of its tests), and from
# the two tests of #1598 that changed in crates/js-sched-placer/src/memory_sum_tests.rs
# (`a_class_with_no_kept_run_is_the_most_of_its_peaks_for_its_life`) and
# crates/js-sched-placer/src/memory_target_kind_tests.rs
# (`a_coverage_compile_with_a_peak_and_no_curve_of_its_own_is_charged_its_own_peak_for_its_life`).
#
# A class whose runs measured a memory figure and whose profile keeps no memory run (the bound of
# the profiles dropped it, or none of its runs recorded a whole series) ends the memory chain of
# `ahead_of`: a job with no curve before it is charged, for as long as it runs, the most that
# class's last 32 runs measured, with no margin.
#
# Differences from the Rust files: the Rust tests drive an `Engine` (its walk and its memory sum),
# which is not ported, and read what a job is charged on a host at each of its ages. What the
# engine charges a job is `memory_term` of `ahead_of`'s answer: the job's curve when it has one,
# else its flat figure for as long as it runs (`FOR_LIFE_MS`); `_term` is that, and `_charges`
# reads it at each age, where the Rust tests read the host's charge (`charge(..).job_at`). What
# the walk decides (which jobs a host takes, how large the host's sum stands) is not ported. The
# Rust `JobSizes::class_max_memory_of` is `_class_max_memory_of` below, and `peak_run` of the Rust
# rig is `_peak_run`. `drop_profiles_ended_by` is `js_placer.testing_profile.drop_profiles_ended_by`.
# The tables of runs are built by generator functions, as Mojo has no constant list of structs.
# A `Duration` is nanoseconds.

from std.testing import assert_equal, assert_true

from js_jobs import JobRecord, SizedFrom
from js_sizing import Day, JobCurve, Key
from js_types.sched import FarmTime, Resources as Capacity

from js_placer import Curves, FOR_LIFE_MS, JobSizes, KindCurves, bounds_of, key_of, observe, set_bounds, sized_from
from js_placer.sizes_base import millis
from js_placer.sizes_mean import mean_keys_of
from js_placer.sizes_profile_ahead import Ahead, CurveCache, Resource
from js_placer.sizes_profile_ahead_on import ahead_of
from js_placer.sizes_target import target_key_of
from js_placer.testing import Tables, at
from js_placer.testing_curves import (
    memory_run_of,
    queued_of,
    queued_spec,
    run_booking,
    spec_of_action,
    without_series_of,
)
from js_placer.testing_profile import drop_profiles_ended_by, sizes_with
from js_placer.testing_sizes import GIB, MIB, booked, exited, needs, of_class, ran_for

# The farm time of every read: after every run the rigs teach (the farm's runs end by 73,336 s),
# within their day.
comptime NOW_MS: UInt64 = 84_000_000

# The seconds of a point of the farm's memory series, as the agents sent them.
comptime EVERY: UInt32 = 8

# The seconds of a point of the runs of the second farm.
comptime EVERY_KIND: UInt32 = 16

# What a build host books (`memory_capacity_bytes` of its placement lines).
comptime ROOM: UInt64 = 228_653_490_176

# The `size-class` label of `sql_linked_tests`'s coverage compiles: their target, kind and `cov`.
comptime COV: String = "sql-linked-tests.mojo-compile.cov.build"

# The `size-class` label of `sql_linked_tests`'s test compiles: their target, kind and `tests`.
comptime TESTS: String = "sql-linked-tests.mojo-compile.tests.build"

# The `size-class` label of `run_sql_tests`'s coverage compiles.
comptime RUN_COV: String = "run-sql-tests.mojo-compile.cov.build"

# The `size-class` label of `run_sql_tests`'s test compiles.
comptime RUN_TESTS: String = "run-sql-tests.mojo-compile.tests.build"

# The `size-class` label of the short compiles of the kind, of another target.
comptime SHORT: String = "plan-harness.mojo-compile.cov.build"

# The `size-class` label of `sql_e2e_shell`'s coverage compiles.
comptime E2E: String = "sql-e2e-shell.mojo-compile.cov.build"

# The `size-fallback` label of every Mojo compile: its kind.
comptime KIND: String = "mojo-compile.build.kind"

# The program of every Mojo compile, as its history key names it.
comptime COMPILE: String = "komira/tools/build/mojo/__mojo_compile__/mojo_compile"

# The most a test compile's curve reaches, in MiB: 4,472,176,640 bytes.
comptime TESTS_PEAK_MIB: UInt32 = 4_265

# The shortest and the longest of the `run_sql_tests` compiles, in seconds.
comptime SHORTEST_S: UInt64 = 539
comptime LONGEST_S: UInt64 = 1_130

# What `sql_e2e_shell`'s coverage compile's own run held, in MiB, and its points of 16 s.
comptime E2E_MIB: UInt32 = 16_033
comptime E2E_POINTS: Int = 39

# The kind's short runs, in MiB, and their points of 16 s.
comptime KIND_MIB: UInt32 = 3_436
comptime KIND_POINTS: Int = 12



def _now() -> FarmTime:
    """The farm time every curve is read at."""
    return at(NOW_MS)


def _sizes_in(curves: Curves) -> JobSizes:
    """A history in mode `curves`, kinds read, over one host of 88 cores and
    256 GiB."""
    var sizes = sizes_with(curves).with_kind_curves(KindCurves.On)
    var caps = List[Capacity]()
    caps.append(Capacity.new(88_000, 256 * GIB))
    set_bounds(sizes, bounds_of(caps))
    return sizes^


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


def _v64(*values: UInt64) -> List[UInt64]:
    """The values `values` as a list."""
    var out = List[UInt64]()
    for i in range(len(values)):
        out.append(values[i])
    return out^


def _class_max_memory_of(sizes: JobSizes, key: Key, day: Day) -> Optional[UInt64]:
    """The most the runs of the class `key` measured on `day`, in bytes: the
    Rust `class_max_memory_of`, a test method of `JobSizes` that reads
    `Summaries.max_memory` of the history a job is sized from (the interim
    history of a teaching that is held, else the history)."""
    if sizes.held:
        return sizes.held.value().interim.max_memory(key, day)
    return sizes.summaries.max_memory(key, day)


def _most_of(sizes: JobSizes, key: Key) raises -> UInt64:
    """The largest of the last memory samples of `key`'s class: the most its
    own runs measured."""
    var most = _class_max_memory_of(sizes, key, Day(0))
    assert_true(Bool(most), "the class measured a memory figure")
    return most.value()


def _ahead(sizes: JobSizes, job: JobRecord, age_ms: UInt64) raises -> Ahead:
    """What the class of `job`, `age_ms` old, says of its memory."""
    var cache = CurveCache()
    var answer = ahead_of(sizes, mean_keys_of(job), Resource.Memory, age_ms, _now(), cache)
    assert_true(Bool(answer), "bounds are known")
    return answer.value().copy()


def _term(ahead: Ahead) -> JobCurve:
    """The term the engine's memory sum charges a job (`memory_term`): its curve
    when it has one, else its flat figure for as long as it runs."""
    if ahead.curve:
        return ahead.curve.value().copy()
    return JobCurve.held(ahead.flat, FOR_LIFE_MS)


def _charges(sizes: JobSizes, job: JobRecord, ages: List[UInt64]) raises -> List[UInt64]:
    """What a queued `job` is charged at each of `ages` ms after its start: the
    host's charge of it `age` ms after the walk."""
    var term = _term(_ahead(sizes, job, 0))
    var out = List[UInt64]()
    for i in range(len(ages)):
        out.append(term.value_at(ages[i]))
    return out^


def _ages() -> List[UInt64]:
    """The moments of a compile's life the farm tests read its charge at: its
    start, the 400th second (where the test compiles' curve is largest), the
    600th (past their end) and three hours on."""
    return _v64(0, 400_000, 600_000, 3 * 3_600_000)


def _peak_run(mut tables: Tables, id: String, class_: String, peak: UInt64) raises -> JobRecord:
    """A successful run of `class_` recorded as `id` and freed in `tables`, of
    ten seconds, that peaked at `peak` bytes and recorded no series: its class
    keeps the peak among its memory samples and keeps no memory run."""
    var end = exited(0, peak, 10_000_000_000)
    return ran_for(
        tables,
        id,
        Optional[String](),
        of_class(class_, needs(0, 0)),
        booked(2000, 16 * GIB),
        end^,
        10_000_000_000,
    )


def _ended_ms(job: JobRecord) -> UInt64:
    """When `job` ended, in milliseconds on the store's clock."""
    return millis(job.result.value().timing.ended_at.ns)


def _teach_run(
    mut sizes: JobSizes,
    mut tables: Tables,
    id: String,
    key: String,
    class_: String,
    every: UInt32,
    points: List[UInt32],
) raises -> JobRecord:
    """Teaches `sizes` the run `id` of the action `key` of target class
    `class_`, whose memory series is `points` MiB at `every` seconds a point;
    the run's record."""
    var spec = spec_of_action(key, class_, KIND)
    var job = memory_run_of(tables, id, spec^, every, points)
    assert_true(observe(sizes, job, run_booking()), id)
    return job^


# ---------------------------------------------------------------------------------------------
# The first farm: `sql_linked_tests`'s coverage compiles and test compiles.
# ---------------------------------------------------------------------------------------------


@fieldwise_init
struct _Run(Copyable, Movable):
    """A run of a coverage compile: its most memory in MiB and its seconds."""

    var mib: UInt32
    var secs: UInt32


@fieldwise_init
struct _File(Copyable, Movable):
    """A test file and the runs of its coverage compile, oldest first."""

    var name: String
    var runs: List[_Run]


def _runs(*values: Int) -> List[_Run]:
    """The runs whose most memory and seconds are `values`, two by two."""
    var out = List[_Run]()
    for i in range(0, len(values), 2):
        out.append(_Run(UInt32(values[i]), UInt32(values[i + 1])))
    return out^


def _files() -> List[_File]:
    """The coverage compiles of `sql_linked_tests` as the job store's rows
    recorded them, by test file (`test_run_sql_` left out), in the order a build
    host took them: each run's most memory in MiB (its memory series' largest
    point) and its seconds, oldest first."""
    var out = List[_File]()
    out.append(_File("multifile", _runs(17_088, 778)))
    out.append(_File("joins", _runs(16_557, 889, 16_638, 747, 14_877, 886, 15_865, 691)))
    out.append(_File("iceberg", _runs(18_719, 690)))
    out.append(_File("csv", _runs(16_253, 751, 16_173, 782, 18_393, 917, 15_879, 835)))
    out.append(_File("window", _runs(16_243, 758, 15_672, 809, 15_160, 851, 17_563, 791)))
    out.append(_File("distinct", _runs(14_479, 876, 14_997, 827, 16_747, 807, 18_948, 837)))
    out.append(_File("topn", _runs(16_980, 934, 16_132, 895, 16_011, 987, 13_821, 788)))
    out.append(_File("union_all", _runs(15_671, 1_016, 16_976, 898, 13_898, 919, 15_569, 699)))
    out.append(_File("correlated", _runs(14_725, 1_011, 16_832, 799, 15_897, 830, 16_464, 712)))
    out.append(_File("int_sum", _runs(15_866, 831, 13_103, 926, 17_283, 952, 16_773, 810)))
    out.append(_File("group_keys", _runs(15_641, 781, 16_468, 863, 18_912, 778, 16_759, 782)))
    out.append(_File("window_frames", _runs(18_756, 821, 18_672, 744, 20_479, 947, 15_954, 682)))
    out.append(_File("copy_partitioned", _runs(16_031, 828, 19_184, 779, 17_556, 815, 15_213, 782)))
    out.append(_File("join_kinds", _runs(16_406, 862, 18_410, 800, 13_828, 940, 15_824, 576)))
    return out^


def _tests_points() -> List[UInt32]:
    """The points of a test compile's memory series: 3,764 MiB for 400 s, then
    its most for its last 8 s, so its curve reaches `TESTS_PEAK_MIB` at
    400,000 ms."""
    var out = _u32s(3_764, 50)
    out.append(TESTS_PEAK_MIB)
    return out^


def _action(dir: String, test: String) -> String:
    """The history key of `sql_linked_tests`'s compile of `test` under `dir`
    (`cov` or `tests`)."""
    var name = String("test_run_sql_", test)
    return String("komira//src/sql_shell:sql_linked_tests ", COMPILE, " ", dir, "/tests/", name, "/", name)


def _farm(mut tables: Tables) raises -> JobSizes:
    """A history in mode `Curves.On` taught every coverage compile of `_files`
    and then 64 test compiles of the target, whose profiles have since dropped
    every class the coverage compiles alone taught: their own classes and their
    target class."""
    var sizes = _sizes_in(Curves.On)
    var files = _files()
    var last = UInt64(0)
    for file in files:
        for n in range(len(file.runs)):
            var run = file.runs[n].copy()
            var points = _u32s(run.mib, Int((run.secs + EVERY - 1) // EVERY))
            var id = String("cov-", file.name, "-", n)
            var job = _teach_run(sizes, tables, id, _action("cov", file.name), COV, EVERY, points^)
            last = _ended_ms(job)
    for n in range(64):
        var id = String("tests-", n)
        var key = _action("tests", files[n % len(files)].name)
        _ = _teach_run(sizes, tables, id, key, TESTS, EVERY, _tests_points())
    drop_profiles_ended_by(sizes, last)
    return sizes^


def _queued(mut tables: Tables, test: String) raises -> JobRecord:
    """The queued coverage compile of `test`."""
    var spec = spec_of_action(_action("cov", test), COV, KIND)
    return queued_spec(tables, test, spec^)


# Asserts a class with no kept run whose runs measured their peaks is the most they measured for
# as long as the job runs: the class `plain` records no memory series, so it keeps no memory run,
# and its three runs peaked at 1, 2 and 6 GiB. A job of it is charged the largest, 6 GiB, from now
# to the end of its life (at 0, just before 62 s and at 62 s), not their mean (3 GiB), its flat
# booking (7.5 GiB), a margin on the peak, a cold figure or nothing once 62 s have passed. Catches
# each of those. What stands for the engine's memory sum: `_charges` of the job, which the sum
# reads from `ahead_of` as `memory_term` does, for a job 10 s old.
def test_a_class_with_no_kept_run_is_the_most_of_its_peaks_for_its_life() raises:
    var tables = Tables()
    var sizes = _sizes_in(Curves.Shadow)
    var peaks = _v64(GIB, 2 * GIB, 6 * GIB)
    for n in range(3):
        var job = _peak_run(tables, String("plain-", n), "plain", peaks[n])
        assert_true(observe(sizes, job, booked(2000, 16 * GIB)), String(n))
    var model = queued_of(tables, "plain-model", "plain")
    var held = _ahead(sizes, model, 10_000)
    assert_true(not Bool(held.curve))
    assert_equal(held.flat, 6 * GIB)
    var term = _term(held)
    var moments = _v64(0, 61_999, 62_000, 10_000_000_000)
    for i in range(len(moments)):
        assert_equal(term.value_at(moments[i]), 6 * GIB, String("at ", moments[i], " ms"))


# Asserts a coverage compile whose own runs were measured is charged the most they measured,
# whatever its file: `multifile`, `joins` and `iceberg`, whose own classes the profiles dropped,
# are each charged the most its own runs held (17,088, 16,638 and 18,719 MiB), with no margin, at
# its start, at 400 s, at 600 s and three hours on, three different figures; their placement lines
# say `sized_from` `class`. A compile of a file whose own class has never run (`q6`) is charged as
# a new action: the most its target's coverage compiles held, whose class the profiles dropped as
# well. Catches the three charged one figure, the target kind class's curve of test compiles
# (3,764 MiB to 400 s, 4,472,176,640 bytes at 400 s and nothing past 408 s), as the farm's
# placements logged; and the mean of a compile's runs (15,984 MiB for `joins`, below what its
# heaviest run held) or a margin on the most. What stands for the engine: the charge of each
# queued compile at each age (`_charges`); the walk that places the four on the host, and its
# placement lines, are not ported.
def test_a_coverage_compile_whose_own_runs_were_measured_is_charged_them_after_its_profile_is_dropped() raises:
    var tables = Tables()
    var sizes = _farm(tables)
    var names: List[String] = ["multifile", "joins", "iceberg", "q6"]
    var queue = List[JobRecord]()
    for i in range(len(names)):
        queue.append(_queued(tables, names[i]))
    var files = _files()
    var figures = List[UInt64]()
    for i in range(3):
        var from_ = sized_from(sizes, queue[i], Day(0))
        assert_true(Bool(from_) and from_.value() == SizedFrom.Class, names[i])
        var own = _most_of(sizes, key_of(queue[i]))
        var most = UInt64(0)
        for file in files:
            if file.name == names[i]:
                for n in range(len(file.runs)):
                    if UInt64(file.runs[n].mib) > most:
                        most = UInt64(file.runs[n].mib)
        assert_equal(own, most * MIB, names[i])
        assert_true(_charges(sizes, queue[i], _ages()) == _u64s(own, 4), names[i])
        figures.append(own)
    assert_true(figures[0] != figures[1] and figures[1] != figures[2] and figures[0] != figures[2])
    var target = target_key_of(queue[3])
    assert_true(Bool(target), "a target class")
    var kin = _most_of(sizes, target.value())
    assert_true(_charges(sizes, queue[3], _ages()) == _u64s(kin, 4))


# Asserts the burst a build host took is charged the most each compile's own runs measured: the
# fourteen coverage compiles of `_files` alone are each charged the most its own class's runs held
# for as long as it runs (still at 600 s), and charged so they add up to more than the 228,653,490,176
# bytes a host books, so a host takes fewer than all of them. Catches the burst charged the test
# compiles' curve (at most 4,472,176,640 bytes, nothing past 408 s), as the farm placed 14 within
# five minutes and each held 10.6 to 17 GB. What stands for the engine: the host's walk, which is
# not ported (which of the fourteen it places, and the sum's largest point); the sum of the
# charges at the start of the compiles stands for what the walk tests against the host's room.
def test_the_burst_of_coverage_compiles_is_charged_their_own_runs() raises:
    var tables = Tables()
    var sizes = _farm(tables)
    var files = _files()
    var total = UInt64(0)
    for file in files:
        var job = _queued(tables, file.name)
        var own = _most_of(sizes, key_of(job))
        var moments = _v64(0, 600_000)
        assert_true(_charges(sizes, job, moments) == _u64s(own, 2), file.name)
        total += own
    assert_true(total > ROOM, String(total, " bytes in all"))


# ---------------------------------------------------------------------------------------------
# The second farm: a build farm's `run_sql_tests` compiles of the kind.
# ---------------------------------------------------------------------------------------------


@fieldwise_init
struct _Test(Copyable, Movable):
    """A compile of `run_sql_tests` of the kind that last ended before the
    burst: the test, the most it held in MiB and its seconds."""

    var name: String
    var mib: UInt32
    var secs: UInt32


def _run_sql_runs() -> List[_Test]:
    """The 64 compiles of `run_sql_tests` of the kind that last ended before
    the burst, as the log recorded them, oldest first: the test
    (`test_run_sql_` left out), the most it held in MiB and its seconds from its
    placement to its end."""
    var out = List[_Test]()
    out.append(_Test("test_sql_e2e_run_sql_checks", 11_301, 979))
    out.append(_Test("group_keys", 9_467, 539))
    out.append(_Test("timers_off", 9_638, 544))
    out.append(_Test("expr_beside_agg", 9_581, 549))
    out.append(_Test("grouped_float_workers", 9_773, 549))
    out.append(_Test("cte", 9_695, 552))
    out.append(_Test("joins", 10_043, 559))
    out.append(_Test("no_from", 9_950, 562))
    out.append(_Test("subquery", 9_795, 562))
    out.append(_Test("q6", 10_894, 563))
    out.append(_Test("refusal_position", 9_961, 572))
    out.append(_Test("set_ops", 9_881, 576))
    out.append(_Test("copy_parquet", 10_415, 575))
    out.append(_Test("union_all", 10_495, 577))
    out.append(_Test("make_date", 9_460, 584))
    out.append(_Test("correlated", 10_097, 585))
    out.append(_Test("join_kinds", 9_946, 588))
    out.append(_Test("window", 10_043, 591))
    out.append(_Test("star_exclude", 9_985, 593))
    out.append(_Test("csv", 10_422, 600))
    out.append(_Test("copy_text", 10_012, 601))
    out.append(_Test("copy_partitioned", 9_658, 605))
    out.append(_Test("generate_series", 10_278, 611))
    out.append(_Test("float_sum_workers", 11_840, 611))
    out.append(_Test("multifile", 9_938, 615))
    out.append(_Test("iceberg", 9_878, 623))
    out.append(_Test("group_keys_mixed", 10_872, 624))
    out.append(_Test("topn", 9_747, 624))
    out.append(_Test("window_frames", 9_835, 626))
    out.append(_Test("copy_csv_options", 10_158, 637))
    out.append(_Test("url_refused", 10_323, 638))
    out.append(_Test("spill", 10_506, 638))
    out.append(_Test("date_shift", 10_832, 642))
    out.append(_Test("partition_topn", 10_851, 644))
    out.append(_Test("int_sum", 10_142, 660))
    out.append(_Test("distinct", 10_762, 660))
    out.append(_Test("test_sql_e2e_run_sql", 10_945, 717))
    out.append(_Test("gcs_azure", 10_642, 731))
    out.append(_Test("s3", 11_823, 743))
    out.append(_Test("multifile", 10_960, 1_048))
    out.append(_Test("correlated", 10_060, 1_040))
    out.append(_Test("timers_off", 10_695, 872))
    out.append(_Test("partition_topn", 10_451, 846))
    out.append(_Test("csv", 10_503, 883))
    out.append(_Test("window", 10_745, 880))
    out.append(_Test("set_ops", 10_160, 878))
    out.append(_Test("refusal_position", 10_041, 809))
    out.append(_Test("no_from", 10_216, 917))
    out.append(_Test("gcs_azure", 11_285, 1_130))
    out.append(_Test("window_frames", 10_005, 947))
    out.append(_Test("url_refused", 10_666, 918))
    out.append(_Test("iceberg", 10_220, 911))
    out.append(_Test("s3", 11_199, 1_056))
    out.append(_Test("star_exclude", 10_353, 989))
    out.append(_Test("distinct", 10_889, 998))
    out.append(_Test("q6", 9_637, 867))
    out.append(_Test("cte", 9_709, 904))
    out.append(_Test("group_keys", 10_527, 912))
    out.append(_Test("union_all", 10_821, 923))
    out.append(_Test("joins", 10_971, 915))
    out.append(_Test("copy_parquet", 10_643, 866))
    out.append(_Test("copy_text", 10_497, 925))
    out.append(_Test("grouped_float_workers", 10_688, 906))
    out.append(_Test("join_kinds", 10_651, 955))
    return out^


def _run_sql_tests(dir: String, test: String) -> String:
    """The history key of `run_sql_tests`'s compile of `test` under `dir` (`cov`
    or `tests`)."""
    var name = String(test)
    if not test.startswith("test_"):
        name = String("test_run_sql_", test)
    return String("komira//src/sql_shell:run_sql_tests ", COMPILE, " ", dir, "/tests/", name, "/", name)


def _e2e() -> String:
    """The history key of `sql_e2e_shell`'s coverage compile."""
    var test = String("test_sql_capability_shell_checks")
    return String("komira//src/sql_shell:sql_e2e_shell ", COMPILE, " cov/tests/", test, "/", test)


def _kind_farm(mut tables: Tables) raises -> JobSizes:
    """A history in mode `Curves.On` taught the target's 64 compiles of the
    kind, `sql_e2e_shell`'s coverage compile's run and then the kind's 64 short
    runs."""
    var sizes = _sizes_in(Curves.On)
    var runs = _run_sql_runs()
    for n in range(len(runs)):
        var run = runs[n].copy()
        var points = _u32s(run.mib, Int((run.secs + EVERY_KIND - 1) // EVERY_KIND))
        var key = _run_sql_tests("tests", run.name)
        _ = _teach_run(sizes, tables, String("tests-", n), key, RUN_TESTS, EVERY_KIND, points^)
    _ = _teach_run(sizes, tables, "e2e-run", _e2e(), E2E, EVERY_KIND, _u32s(E2E_MIB, E2E_POINTS))
    for n in range(64):
        var key = String("komira//src/plan_harness:plan_harness ", COMPILE, " cov/tests/t", n, "/t", n)
        var id = String("plan-harness-", n)
        _ = _teach_run(sizes, tables, id, key, SHORT, EVERY_KIND, _u32s(KIND_MIB, KIND_POINTS))
    return sizes^


# Asserts a coverage compile whose own class holds a peak but no memory run (a run with no memory
# series, whose peak is its group's `memory.peak`: 1 GiB here) is booked flat from its own class
# and charged the most that class's runs measured, its own run's 1 GiB, at its start, at 200 s, at
# its target's shortest compile's 538th second and 200 s past their longest: what its own run
# measured, not its target's compiles' rows (9,460 to 11,840 MiB). Catches a class whose own run
# measured its memory read by its kin's curve because it keeps no memory run: on a build farm,
# coverage compiles whose own classes the profiles' bound had dropped were read by their target's
# test compiles, one low figure for every file. What stands for the engine: the charge of the
# queued compile at each age (`_charges`); the walk that offers it to a host is not ported, and
# `sized_from` reads the history as the walk's sizing does.
def test_a_coverage_compile_with_a_peak_and_no_curve_of_its_own_is_charged_its_own_peak_for_its_life() raises:
    var tables = Tables()
    var sizes = _kind_farm(tables)
    var spec = spec_of_action(_run_sql_tests("cov", "make_date"), RUN_COV, KIND)
    var peaked = without_series_of(tables, "own", spec^)
    assert_true(observe(sizes, peaked, run_booking()))
    var named = spec_of_action(_run_sql_tests("cov", "make_date"), RUN_COV, KIND)
    var compile = queued_spec(tables, "make_date", named^)
    assert_true(Bool(target_key_of(compile)))
    var from_ = sized_from(sizes, compile, Day(0))
    assert_true(Bool(from_) and from_.value() == SizedFrom.Class)
    var most = _class_max_memory_of(sizes, key_of(compile), Day(0))
    assert_true(Bool(most))
    assert_equal(most.value(), 1_024 * MIB)
    var ages = _v64(0, 200_000, SHORTEST_S * 1_000 - 1_000, (LONGEST_S + 200) * 1_000)
    assert_true(_charges(sizes, compile, ages) == _u64s(1_024 * MIB, 4))


def main() raises:
    test_a_class_with_no_kept_run_is_the_most_of_its_peaks_for_its_life()
    test_a_coverage_compile_whose_own_runs_were_measured_is_charged_them_after_its_profile_is_dropped()
    test_the_burst_of_coverage_compiles_is_charged_their_own_runs()
    test_a_coverage_compile_with_a_peak_and_no_curve_of_its_own_is_charged_its_own_peak_for_its_life()
    print("test_sizes_own_dropped: PASS")
