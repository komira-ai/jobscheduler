# =============================================================================
# test_memory_own_dropped.mojo: coverage compiles whose own runs were measured,
# under `--placement-curves on`, once the bound of the profiles has dropped their
# classes: the profiles keep at most 256 MiB, and once a farm's classes fill them
# the classes whose last run ended earliest go, while the summaries the flat sizes
# read keep them.
#
# The port of crates/js-sched-placer/src/memory_own_dropped_tests.rs: the tests
# a_coverage_compile_whose_own_runs_were_measured_is_charged_them_after_its_profile_is_dropped
# and the_burst_of_coverage_compiles_is_charged_their_own_runs.
#
# The rig is `sql_linked_tests` of a build farm as the job store's rows recorded it
# over one day: its coverage compiles of fourteen test files (`_files`) ran
# together a few times, each run succeeding with a whole memory series that held
# 13,103 to 20,479 MiB for 576 to 1,016 s. Its test compiles of the same files (the
# same program, under `tests/`) ran far more often; the 64 last to end before the
# placements are modelled on the figure every placement of the night read, 4,265
# MiB at 400 s, and end with it (`_tests_points`). Hours after the coverage
# compiles' last run, the bound has dropped their own classes and their target
# class and keeps the target kind class, whose last 64 runs are the test compiles.
#
# Differences from Rust:
#
#   - The rig is `testing_memory.mojo`'s; a tuple argument is separate arguments.
#   - The runs of a test file are one line of text `<file> <mib> <secs> <mib> <secs> ...`
#     that `_runs_of` reads.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import Booked, JobId, JobRecord, SizedFrom
from js_placer.engine import Engine
from js_placer.sizes_base import key_of
from js_placer.sizes_class import Curves
from js_placer.sizes_mean_on import class_max_memory_of
from js_placer.sizes_observe_on import observe
from js_placer.sizes_on import sized_from
from js_placer.sizes_profile_on import drop_profiles_ended_by
from js_placer.sizes_target import target_key_of
from js_placer.testing import Tables
from js_placer.testing_curves import memory_run_of, queued_spec, run_booking, spec_of_action
from js_placer.testing_memory import (
    charge,
    naming,
    names_of,
    open_of,
    placed_on,
    walk,
    world,
)
from js_sizing import Day, Key, MIB

# The farm time of the walks, in milliseconds: after every run the rig teaches, within their day.
comptime NOW_MS: UInt64 = 84_000_000
# The memory the scheduler's hosts have: enough for every flat booking of the tests.
comptime BIG: UInt64 = 256 << 30
# What a build host of the farm books.
comptime ROOM: UInt64 = 228_653_490_176
# The seconds of a point of the runs' memory series, as the farm's agents sent them.
comptime EVERY: UInt32 = 8
# The host the walks offer.
comptime ON = "build-host"
# The `size-class` label of `sql_linked_tests`'s coverage compiles: their target, kind and `cov`.
comptime COV = "sql-linked-tests.mojo-compile.cov.build"
# The `size-class` label of `sql_linked_tests`'s test compiles: their target, kind and `tests`.
comptime TESTS = "sql-linked-tests.mojo-compile.tests.build"
# The `size-fallback` label of every Mojo compile: its kind.
comptime KIND = "mojo-compile.build.kind"
# The program of every Mojo compile, as its history key names it.
comptime COMPILE = "komira/tools/build/mojo/__mojo_compile__/mojo_compile"
# The most a test compile's curve reaches, in MiB: 4,472,176,640 bytes, the `memory_peak_bytes` of every placement of the night.
comptime TESTS_PEAK_MIB: UInt32 = 4_265


def _offer(memory: Optional[UInt64]) -> List[Tuple[String, Optional[UInt64]]]:
    # The offer of the host alone, held to `memory`.
    var out = List[Tuple[String, Optional[UInt64]]]()
    out.append(Tuple[String, Optional[UInt64]](String(ON), memory))
    return out^


def _files() -> List[String]:
    # The coverage compiles of `sql_linked_tests` as the job store's rows recorded them, by test file (`test_run_sql_` left out), in the order a build host took them: each run's most memory in MiB (its memory series' largest point) and its seconds, oldest first.
    var out = List[String]()
    out.append("multifile 17088 778")
    out.append("joins 16557 889 16638 747 14877 886 15865 691")
    out.append("iceberg 18719 690")
    out.append("csv 16253 751 16173 782 18393 917 15879 835")
    out.append("window 16243 758 15672 809 15160 851 17563 791")
    out.append("distinct 14479 876 14997 827 16747 807 18948 837")
    out.append("topn 16980 934 16132 895 16011 987 13821 788")
    out.append("union_all 15671 1016 16976 898 13898 919 15569 699")
    out.append("correlated 14725 1011 16832 799 15897 830 16464 712")
    out.append("int_sum 15866 831 13103 926 17283 952 16773 810")
    out.append("group_keys 15641 781 16468 863 18912 778 16759 782")
    out.append("window_frames 18756 821 18672 744 20479 947 15954 682")
    out.append("copy_partitioned 16031 828 19184 779 17556 815 15213 782")
    out.append("join_kinds 16406 862 18410 800 13828 940 15824 576")
    return out^


def _name_of(line: String) -> String:
    var parts = line.split(" ")
    return String(parts[0])


def _runs_of(line: String) raises -> List[Tuple[UInt32, UInt32]]:
    # The runs of a test file's line: each run's most memory in MiB and its seconds.
    var parts = line.split(" ")
    var out = List[Tuple[UInt32, UInt32]]()
    var i = 1
    while i + 1 < len(parts):
        out.append(Tuple[UInt32, UInt32](UInt32(Int(String(parts[i]))), UInt32(Int(String(parts[i + 1])))))
        i += 2
    return out^


def _most_mib(line: String) raises -> UInt64:
    # The most any run of the line held, in MiB.
    var most = UInt32(0)
    for run in _runs_of(line):
        if run[0] > most:
            most = run[0]
    return UInt64(most)


def _tests_points() -> List[UInt32]:
    # The points of a test compile's memory series: 3,764 MiB for 400 s, then its most for its last 8 s, so its curve reaches `TESTS_PEAK_MIB` at 400,000 ms.
    var out = List[UInt32]()
    for _ in range(50):
        out.append(3_764)
    out.append(TESTS_PEAK_MIB)
    return out^


def _action(dir: String, test: String) -> String:
    # The history key of `sql_linked_tests`'s compile of `test` under `dir` (`cov` or `tests`).
    var name = "test_run_sql_" + test
    return "komira//src/sql_shell:sql_linked_tests " + String(COMPILE) + " " + dir + "/tests/" + name + "/" + name


def _teach_run(
    mut engine: Engine, mut tables: Tables, id: String, key: String, class_: String, points: List[UInt32]
) raises -> JobRecord:
    # Teaches the engine the run `id` of the action `key` of target class `class_`, whose memory series is `points` MiB at `EVERY` seconds a point; the run's record.
    var spec = spec_of_action(key, class_, KIND)
    var job = memory_run_of(tables, id, spec^, EVERY, points)
    assert_true(observe(engine.sizes, job, run_booking()), id)
    return job^


def _ended_ms(job: JobRecord) -> UInt64:
    # When `job` ended, in milliseconds on the store's clock.
    return job.result.value().timing.ended_at.ns // 1_000_000


struct _Farm(Movable):
    var engine: Engine
    var tables: Tables

    def __init__(out self) raises:
        # An engine over one build host, its memory judged by curve, taught every coverage compile of `_files` and then 64 test compiles of the target, whose profiles have since dropped every class the coverage compiles alone taught: their own classes and their target class.
        var w = world(Curves.On, naming(names_of(ON)), names_of(ON), BIG)
        var last = UInt64(0)
        var files = _files()
        for line in files:
            var test = _name_of(line)
            var runs = _runs_of(line)
            for n in range(len(runs)):
                var points = List[UInt32]()
                var count = (Int(runs[n][1]) + Int(EVERY) - 1) // Int(EVERY)
                for _ in range(count):
                    points.append(runs[n][0])
                var run = _teach_run(
                    w.engine, w.tables, "cov-" + test + "-" + String(n), _action("cov", test), COV, points
                )
                last = _ended_ms(run)
        for n in range(64):
            var test = _name_of(files[n % len(files)])
            _ = _teach_run(w.engine, w.tables, "tests-" + String(n), _action("tests", test), TESTS, _tests_points())
        drop_profiles_ended_by(w.engine.sizes, last)
        self.tables = Tables()
        self.engine = w^.split(self.tables)


def _queued(mut tables: Tables, test: String) raises -> JobRecord:
    # The queued coverage compile of `test`.
    return queued_spec(tables, test, spec_of_action(_action("cov", test), COV, KIND))


def _terms(engine: Engine, job: String, ages_ms: List[UInt64]) raises -> List[UInt64]:
    # The charge of `job` on the host at each of `ages_ms` after the last walk.
    var held = charge(engine, ON).value().copy()
    var id = JobId.parse(job)
    var out = List[UInt64]()
    for age in ages_ms:
        out.append(held.job_at(id, age).value())
    return out^


def _most_of(engine: Engine, key: Key) -> UInt64:
    # The largest of the last memory samples of `key`'s class: the most its own runs measured.
    return class_max_memory_of(engine.sizes, key, Day(0)).value()


def _ages() -> List[UInt64]:
    # The moments of a compile's life the tests read its charge at: its start, the 400th second (where the test compiles' curve is largest), the 600th (past their end) and three hours on.
    var out = List[UInt64]()
    out.append(0)
    out.append(400_000)
    out.append(600_000)
    out.append(3 * 3_600_000)
    return out^


def _assert_all(got: List[UInt64], want: UInt64, label: String) raises:
    assert_equal(len(got), 4, label)
    for n in range(len(got)):
        assert_equal(got[n], want, label + " " + String(n))


# Asserts a coverage compile whose own runs were measured is charged the most they measured,
# whatever its file: `multifile`, `joins` and `iceberg`, whose own classes the profiles dropped,
# are each charged the most its own runs held (17,088, 16,638 and 18,719 MiB), with no margin, at
# its start, at 400 s, at 600 s and three hours on, three different figures; their placement lines
# say `sized_from` `class`. A compile of a file whose own class has never run (`q6`) is charged as
# a new action: the most its target's coverage compiles held, whose class the profiles dropped as
# well. Catches the three charged one figure, the target kind class's curve of test compiles
# (3,764 MiB to 400 s, 4,472,176,640 bytes at 400 s and nothing past 408 s), as the farm's
# placements logged; and the mean of a compile's runs (15,984 MiB for `joins`, below what its
# heaviest run held) or a margin on the most.
def test_a_coverage_compile_whose_own_runs_were_measured_is_charged_them_after_its_profile_is_dropped() raises:
    var farm = _Farm()
    var names = names_of("multifile", "joins", "iceberg", "q6")
    var queue = List[JobRecord]()
    for name in names:
        queue.append(_queued(farm.tables, name))
    var open = open_of(_offer(Optional[UInt64](ROOM)))
    var decided = walk(farm.engine, queue, open, List[Tuple[String, Booked]](), NOW_MS)
    var placed = placed_on(decided)
    assert_equal(len(placed), 4)
    for n in range(4):
        assert_equal(placed[n], String(queue[n].id.as_str()) + "@" + String(ON))
    var figures = List[UInt64]()
    var files = _files()
    for n in range(3):
        var from_ = sized_from(farm.engine.sizes, queue[n], Day(0))
        assert_true(Bool(from_) and from_.value() == SizedFrom.Class, names[n])
        var own = _most_of(farm.engine, key_of(queue[n]))
        var most = UInt64(0)
        for line in files:
            if _name_of(line) == names[n]:
                most = _most_mib(line)
        assert_equal(own, most * MIB, names[n])
        _assert_all(_terms(farm.engine, names[n], _ages()), own, names[n])
        var seen = False
        for f in figures:
            if f == own:
                seen = True
        if not seen:
            figures.append(own)
    assert_equal(len(figures), 3)
    var target = target_key_of(queue[3]).value().copy()
    var kin = _most_of(farm.engine, target)
    _assert_all(_terms(farm.engine, "q6", _ages()), kin, "q6")


# Asserts the burst a build host took is charged the most each compile's own runs measured:
# offered the fourteen coverage compiles of `_files` alone, a host that books 228,653,490,176
# bytes takes fewer than all of them, each placed one charged the most its own class's runs held
# for as long as it runs (still at 600 s), and its sum at its largest within what it books.
# Catches the burst placed whole, each compile charged the test compiles' curve (at most
# 4,472,176,640 bytes, nothing past 408 s), as the farm placed 14 within five minutes and each
# held 10.6 to 17 GB.
def test_the_burst_of_coverage_compiles_is_charged_their_own_runs() raises:
    var farm = _Farm()
    var queue = List[JobRecord]()
    var files = _files()
    for line in files:
        queue.append(_queued(farm.tables, _name_of(line)))
    var open = open_of(_offer(Optional[UInt64](ROOM)))
    var decided = walk(farm.engine, queue, open, List[Tuple[String, Booked]](), NOW_MS)
    assert_true(len(decided) > 0)
    assert_true(len(decided) < len(files), String(len(decided)) + " placed")
    for one in decided:
        var record = Optional[JobRecord]()
        for q in queue:
            if q.id == one.job:
                record = Optional[JobRecord](q.copy())
        var own = _most_of(farm.engine, key_of(record.value()))
        var at = List[UInt64]()
        at.append(0)
        at.append(600_000)
        var got = _terms(farm.engine, String(one.job.as_str()), at)
        assert_equal(got[0], own, String(one.job.as_str()))
        assert_equal(got[1], own, String(one.job.as_str()))
    var most = charge(farm.engine, ON).value().peak().total
    assert_true(most <= ROOM, String(most) + " bytes at most")


def main() raises:
    test_a_coverage_compile_whose_own_runs_were_measured_is_charged_them_after_its_profile_is_dropped()
    test_the_burst_of_coverage_compiles_is_charged_their_own_runs()
    print("test_memory_own_dropped: PASS")
