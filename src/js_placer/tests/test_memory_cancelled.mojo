# =============================================================================
# test_memory_cancelled.mojo: coverage compiles whose own classes ended one run
# each, cancelled, under `--placement-curves on` (`docs/design/sizing.md`, "A run
# cancelled or lost"): the farm's evening of the placement replay, when a build
# host took five coverage compiles of `run_sql_tests` and `sdk_exec` whose own
# class's one ended run had been cancelled at a peak of 23,437 to 24,034 MiB. A
# cancelled run was no sample, so each was charged as a new action, by its
# target's compiles of its kind, about 7 GiB, and the host took all five and
# stood above its memory and its swap.
#
# The rig: the target's 64 test compiles of the kind held 7,168 MiB for 600 s (its
# target kind class's curve), each coverage compile's own class ended one run
# cancelled at its peak, and the host books `ROOM` with `OTHERS` held by its
# other jobs.
#
# The port of crates/js-sched-placer/src/memory_cancelled_tests.rs: both of its
# tests, under the names the Rust file gives them.
#
# Differences from Rust:
#
#   - The rig is `testing_memory.mojo`'s; a tuple argument is separate arguments.
#   - The five compiles of `BURST` are parallel lists (`_targets`, `_classes`,
#     `_tests`, `_mibs`).
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import Booked, JobId, JobRecord
from js_placer.engine import Engine
from js_placer.sizes_class import Curves
from js_placer.sizes_observe_on import observe
from js_placer.testing import Tables
from js_placer.testing_curves import (
    cancelled_of,
    memory_run_of,
    queued_spec,
    run_booking,
    spec_of_action,
)
from js_placer.testing_memory import (
    charge,
    hear,
    names_of,
    naming,
    open_of,
    placed_on,
    running,
    walk,
    world,
)

# The farm time of the walks, in milliseconds.
comptime NOW_MS: UInt64 = 5_000_000
comptime MIB: UInt64 = 1 << 20
# The memory the scheduler's hosts have: enough for every flat booking of the tests.
comptime BIG: UInt64 = 256 << 30
# What the host books.
comptime ROOM: UInt64 = 120 << 30
# What the host's other jobs hold, at most, before the compiles.
comptime OTHERS: UInt64 = 40 << 30
# The program of every Mojo compile, as its history key names it.
comptime COMPILE = "komira/tools/build/mojo/__mojo_compile__/mojo_compile"
# The `size-fallback` label of every Mojo compile: its kind.
comptime KIND = "mojo-compile.build.kind"
# What the target's test compiles held, in MiB, and their points of 8 s (600 s).
comptime KIN_MIB: UInt32 = 7_168
comptime KIN_POINTS: Int = 75
comptime SQL = "komira//src/sql_shell:run_sql_tests"
comptime SDK = "komira//src/sdk:sdk_exec"
comptime SQL_COV = "run-sql-tests.mojo-compile.cov.build"
comptime SDK_COV = "sdk-exec.mojo-compile.cov.build"


def _targets() -> List[String]:
    # The target of each of the five compiles, in the order the host took them.
    var out = List[String]()
    out.append(SQL)
    out.append(SQL)
    out.append(SDK)
    out.append(SQL)
    out.append(SDK)
    return out^


def _classes() -> List[String]:
    # The `size-class` label of each of the five compiles.
    var out = List[String]()
    out.append(SQL_COV)
    out.append(SQL_COV)
    out.append(SDK_COV)
    out.append(SQL_COV)
    out.append(SDK_COV)
    return out^


def _tests() -> List[String]:
    # The test of each of the five compiles.
    var out = List[String]()
    out.append("window")
    out.append("joins")
    out.append("exec_basic")
    out.append("spill")
    out.append("exec_udf")
    return out^


def _mibs() -> List[UInt64]:
    # What each compile's own class's one run held when it was cancelled, in MiB.
    var out = List[UInt64]()
    out.append(24_034)
    out.append(23_437)
    out.append(23_910)
    out.append(23_602)
    out.append(23_795)
    return out^


def _action(target: String, dir: String, test: String) -> String:
    # The history key of the coverage compile (`cov`) or test compile (`tests`) of `test` of `target`.
    return target + " " + String(COMPILE) + " " + dir + "/tests/" + test + "/" + test


struct _Farm(Movable):
    var engine: Engine
    var tables: Tables

    def __init__(out self) raises:
        # An engine over `host-1`, its memory judged by curve, taught each target's 64 test compiles and each compile of the burst's cancelled run.
        var w = world(Curves.On, naming(names_of("host-1")), names_of("host-1"), BIG)
        var targets = List[String]()
        targets.append(SQL)
        targets.append(SDK)
        var names = List[String]()
        names.append("run-sql-tests")
        names.append("sdk-exec")
        for t in range(2):
            var class_ = names[t] + ".mojo-compile.tests.build"
            for n in range(64):
                var spec = spec_of_action(_action(targets[t], "tests", "t" + String(n)), class_, KIND)
                var id = "tests-" + names[t] + "-" + String(n)
                var points = List[UInt32]()
                for _ in range(KIN_POINTS):
                    points.append(KIN_MIB)
                var job = memory_run_of(w.tables, id, spec^, 8, points)
                assert_true(observe(w.engine.sizes, job, run_booking()), id)
        var burst_targets = _targets()
        var burst_classes = _classes()
        var burst_tests = _tests()
        var burst_mibs = _mibs()
        for i in range(5):
            var spec = spec_of_action(_action(burst_targets[i], "cov", burst_tests[i]), burst_classes[i], KIND)
            var id = "cancelled-" + burst_tests[i]
            var job = cancelled_of(w.tables, id, spec^, burst_mibs[i] * MIB, Optional[UInt64](), 400)
            assert_true(not observe(w.engine.sizes, job, run_booking()), id)
        self.tables = Tables()
        self.engine = w^.split(self.tables)


def _queued(mut tables: Tables, test: String) raises -> JobRecord:
    # The queued coverage compile of the burst's `test`.
    var targets = _targets()
    var classes = _classes()
    var tests = _tests()
    for i in range(5):
        if tests[i] == test:
            return queued_spec(tables, test, spec_of_action(_action(targets[i], "cov", test), classes[i], KIND))
    raise Error("no such compile: " + test)


def _terms(engine: Engine, job: String, ages_ms: List[UInt64]) raises -> List[UInt64]:
    # The charge of `job` on `host-1` at each of `ages_ms` after the last walk.
    var held = charge(engine, "host-1").value().copy()
    var id = JobId.parse(job)
    var out = List[UInt64]()
    for age in ages_ms:
        out.append(held.job_at(id, age).value())
    return out^


# Asserts a coverage compile whose own class's one ended run was cancelled at 24,034 MiB is
# charged exactly that, flat, at 0 s, 300 s, at its kin's 600th second and past it, and 3 h on;
# its flat booking still comes from its kind (a cancel is no sample). Catches the compile charged
# its target's test compiles, 7,168 MiB to their 600th second and nothing after, while its own
# class's run held over three times that before it was cancelled.
def test_a_compile_whose_class_ended_one_run_cancelled_is_charged_the_peak_it_held() raises:
    var farm = _Farm()
    var queue = List[JobRecord]()
    queue.append(_queued(farm.tables, "window"))
    var offers = List[Tuple[String, Optional[UInt64]]]()
    offers.append(Tuple[String, Optional[UInt64]](String("host-1"), Optional[UInt64](ROOM)))
    var open = open_of(offers)
    _ = walk(farm.engine, queue, open, List[Tuple[String, Booked]](), NOW_MS)
    var ages = List[UInt64]()
    ages.append(0)
    ages.append(300_000)
    ages.append(600_000)
    ages.append(900_000)
    ages.append(3 * 3_600_000)
    var got = _terms(farm.engine, "window", ages)
    assert_equal(len(got), 5)
    for n in range(5):
        assert_equal(got[n], 24_034 * MIB, String(n))


# Asserts the host, offered the five compiles beside the 40 GiB its other jobs hold, takes only
# those its 120 GiB books at what their own runs held: three (40 GiB and 71,381 MiB), each
# charged its own peak, and its sum at its largest stays within what it books. Catches the five
# placed at their kin's 7,168 MiB, which the host's sum holds at 75 GiB, and the host then standing
# at 156 GiB once they hold what their cancelled runs held.
def test_the_host_takes_only_the_compiles_their_cancelled_runs_say_it_holds() raises:
    var farm = _Farm()
    var others = running(farm.engine, "host-1", "others", Optional[JobRecord](), OTHERS, Optional[UInt64](600_000))
    hear(farm.engine, "host-1", 1, OTHERS, NOW_MS - 1_000)
    var tests = _tests()
    var mibs = _mibs()
    var queue = List[JobRecord]()
    for i in range(5):
        queue.append(_queued(farm.tables, tests[i]))
    var offers = List[Tuple[String, Optional[UInt64]]]()
    offers.append(Tuple[String, Optional[UInt64]](String("host-1"), Optional[UInt64](ROOM)))
    var open = open_of(offers)
    var held = List[Tuple[String, Booked]]()
    held.append(Tuple[String, Booked](String("host-1"), others^))
    var decided = walk(farm.engine, queue, open, held, NOW_MS)
    var placed = placed_on(decided)
    assert_equal(len(placed), 3)
    assert_equal(placed[0], "window@host-1")
    assert_equal(placed[1], "joins@host-1")
    assert_equal(placed[2], "exec_basic@host-1")
    for i in range(3):
        var ages = List[UInt64]()
        ages.append(0)
        ages.append(600_000)
        var got = _terms(farm.engine, tests[i], ages)
        assert_equal(got[0], mibs[i] * MIB, tests[i])
        assert_equal(got[1], mibs[i] * MIB, tests[i])
    var most = charge(farm.engine, "host-1").value().peak().total
    assert_equal(most, OTHERS + (24_034 + 23_437 + 23_910) * MIB)
    assert_true(most <= ROOM, String(most) + " bytes at most")


def main() raises:
    test_a_compile_whose_class_ended_one_run_cancelled_is_charged_the_peak_it_held()
    test_the_host_takes_only_the_compiles_their_cancelled_runs_say_it_holds()
    print("test_memory_cancelled: PASS")
