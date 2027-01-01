# =============================================================================
# test_memory_target_kind.mojo: a coverage compile of an action that has never
# finished a run, under `--placement-curves on`: neither its own class nor its
# target class (its target's coverage compiles) has kept a run, and it is charged
# its target's compiles of its kind (every action of its target that its kind's
# program ran) before its kind, which mixes every target and whose last runs were
# the short ones.
#
# The port of crates/js-sched-placer/src/memory_target_kind_tests.rs. The rig is
# build host `host-8` as the job server's log recorded it, 01:50 to 02:20 UTC of
# the night it thrashed. Every coverage compile of `run_sql_tests` that ended in
# the seven hours before ended without success, so neither their own classes nor
# their target class kept a run. The 64 compiles of the same target and kind that
# last ended before the burst, the target's non-coverage compiles of the same test
# files (`RUN_SQL_TESTS`), held 9,460 to 11,840 MiB for 539 to 1,130 s. The kind's
# curve, which charged the burst, read 3,602,208,085 bytes to its 192nd second and
# nothing after (`KIND_MIB`): its last 64 runs were short compiles. At 02:10:24
# the host's sum stood at 29,201,911,411 bytes at its largest (`OTHERS`), of the
# 228,653,490,176 it books (`ROOM`); in the next 16 s it took nine coverage
# compiles of `run_sql_tests` and one of `sql_e2e_shell` (`BURST`), which its
# class's one run charged 16,033 MiB to its 624th second. The burst's compiles
# then each held 15 to 21 GB for 8 to 12 minutes; the host's swap filled and the
# kernel killed seven of them.
#
# The runs are taught flat at the most each held, at 16 s a point: the log has no
# series.
#
# Differences from Rust:
#
#   - `RUN_SQL_TESTS` is `_run_sql_tests()`, a list of `_Run` rows; `BURST` is
#     `_burst()`.
#   - `farm` returns a `World`.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import Booked, JobId, JobRecord, SizedFrom
from js_placer.engine import Engine
from js_placer.sizes_base import key_of
from js_placer.sizes_class import Curves
from js_placer.sizes_mean_on import class_max_memory_of
from js_placer.sizes_observe_on import observe
from js_placer.sizes_on import sized_from
from js_placer.sizes_target import target_key_of
from js_placer.testing import Tables
from js_placer.testing_curves import memory_run_of, queued_spec, run_booking, spec_of_action, without_series_of
from js_placer.testing_memory import (
    World,
    charged,
    hear,
    naming,
    names_of,
    offer_a,
    open_of,
    placed_on,
    running,
    walk,
    world,
)
from js_placer.room import OpenHost
from js_sched.ordered import OrderedMap
from js_sizing import Day, MIB
from js_types import HostId

comptime NOW_MS: UInt64 = 5_000_000
comptime BIG: UInt64 = 256 << 30
"""The memory the scheduler's hosts have: enough for every flat booking of the tests."""
comptime ROOM: UInt64 = 228_653_490_176
"""What `host-8` books (`memory_capacity_bytes` of its placement lines)."""
comptime OTHERS: UInt64 = 29_201_911_411
"""The largest total of `host-8`'s sum before the burst (`booked_max_before_bytes` of the burst's first placement)."""
comptime EVERY: UInt32 = 16
"""The seconds of a point of the runs' memory series: a series holds at most 128 points, and the longest run lasted 1,130 s."""
comptime KIND_MIB: UInt32 = 3_436
"""The kind's short runs: 3,602,208,085 bytes rounded up to MiB, for 12 points of 16 s."""
comptime KIND_POINTS: Int = 12
comptime COV = "run-sql-tests.mojo-compile.cov.build"
"""The `size-class` label of `run_sql_tests`'s coverage compiles: their target, kind and `cov`."""
comptime TESTS = "run-sql-tests.mojo-compile.tests.build"
"""The `size-class` label of `run_sql_tests`'s test compiles: their target, kind and `tests`."""
comptime SHORT = "plan-harness.mojo-compile.cov.build"
"""The `size-class` label of the short compiles of the kind, of another target."""
comptime E2E = "sql-e2e-shell.mojo-compile.cov.build"
"""The `size-class` label of `sql_e2e_shell`'s coverage compiles."""
comptime KIND = "mojo-compile.build.kind"
"""The `size-fallback` label of every Mojo compile: its kind."""
comptime COMPILE = "komira/tools/build/mojo/__mojo_compile__/mojo_compile"
"""The program of every Mojo compile, as its history key names it."""
comptime LEAST_MIB: UInt64 = 9_460
comptime MOST_MIB: UInt64 = 11_840
"""The least and the most any of `RUN_SQL_TESTS` held, in MiB."""
comptime SHORTEST_S: UInt64 = 539
comptime LONGEST_S: UInt64 = 1_130
"""The shortest and the longest of `RUN_SQL_TESTS`, in seconds."""
comptime E2E_MIB: UInt32 = 16_033
comptime E2E_POINTS: Int = 39
"""What `sql_e2e_shell`'s coverage compile's own run held, in MiB, and its points of 16 s."""


struct _Run(Copyable, Movable):
    var test: String
    var most: UInt32
    var secs: UInt32

    def __init__(out self, test: String, most: UInt32, secs: UInt32):
        self.test = test
        self.most = most
        self.secs = secs


def _run_sql_tests() -> List[_Run]:
    # The 64 compiles of `run_sql_tests` of the kind that last ended before the burst, as the log recorded them, oldest first: the test (`test_run_sql_` left out), the most it held in MiB and its seconds from its placement to its end.
    var out = List[_Run]()
    var rows: List[_Run] = [
        _Run("test_sql_e2e_run_sql_checks", 11301, 979),
        _Run("group_keys", 9467, 539),
        _Run("timers_off", 9638, 544),
        _Run("expr_beside_agg", 9581, 549),
        _Run("grouped_float_workers", 9773, 549),
        _Run("cte", 9695, 552),
        _Run("joins", 10043, 559),
        _Run("no_from", 9950, 562),
        _Run("subquery", 9795, 562),
        _Run("q6", 10894, 563),
        _Run("refusal_position", 9961, 572),
        _Run("set_ops", 9881, 576),
        _Run("copy_parquet", 10415, 575),
        _Run("union_all", 10495, 577),
        _Run("make_date", 9460, 584),
        _Run("correlated", 10097, 585),
        _Run("join_kinds", 9946, 588),
        _Run("window", 10043, 591),
        _Run("star_exclude", 9985, 593),
        _Run("csv", 10422, 600),
        _Run("copy_text", 10012, 601),
        _Run("copy_partitioned", 9658, 605),
        _Run("generate_series", 10278, 611),
        _Run("float_sum_workers", 11840, 611),
        _Run("multifile", 9938, 615),
        _Run("iceberg", 9878, 623),
        _Run("group_keys_mixed", 10872, 624),
        _Run("topn", 9747, 624),
        _Run("window_frames", 9835, 626),
        _Run("copy_csv_options", 10158, 637),
        _Run("url_refused", 10323, 638),
        _Run("spill", 10506, 638),
        _Run("date_shift", 10832, 642),
        _Run("partition_topn", 10851, 644),
        _Run("int_sum", 10142, 660),
        _Run("distinct", 10762, 660),
        _Run("test_sql_e2e_run_sql", 10945, 717),
        _Run("gcs_azure", 10642, 731),
        _Run("s3", 11823, 743),
        _Run("multifile", 10960, 1048),
        _Run("correlated", 10060, 1040),
        _Run("timers_off", 10695, 872),
        _Run("partition_topn", 10451, 846),
        _Run("csv", 10503, 883),
        _Run("window", 10745, 880),
        _Run("set_ops", 10160, 878),
        _Run("refusal_position", 10041, 809),
        _Run("no_from", 10216, 917),
        _Run("gcs_azure", 11285, 1130),
        _Run("window_frames", 10005, 947),
        _Run("url_refused", 10666, 918),
        _Run("iceberg", 10220, 911),
        _Run("s3", 11199, 1056),
        _Run("star_exclude", 10353, 989),
        _Run("distinct", 10889, 998),
        _Run("q6", 9637, 867),
        _Run("cte", 9709, 904),
        _Run("group_keys", 10527, 912),
        _Run("union_all", 10821, 923),
        _Run("joins", 10971, 915),
        _Run("copy_parquet", 10643, 866),
        _Run("copy_text", 10497, 925),
        _Run("grouped_float_workers", 10688, 906),
        _Run("join_kinds", 10651, 955),
    ]
    for row in rows:
        out.append(row.copy())
    return out^


def _burst() -> List[String]:
    # The jobs `host-8` took from 02:10:24 to 02:10:40, in order: `run_sql_tests`'s coverage compiles of these tests (`test_run_sql_` left out), and, fourth, `sql_e2e_shell`'s (`e2e`).
    var out = List[String]()
    out.append("window_frames")
    out.append("gcs_azure")
    out.append("timers_off")
    out.append("e2e")
    out.append("topn")
    out.append("copy_partitioned")
    out.append("expr_beside_agg")
    out.append("csv")
    out.append("window")
    out.append("union_all")
    return out^


def _run_sql_key(dir: String, test: String) -> String:
    # The history key of `run_sql_tests`'s compile of `test` under `dir` (`cov` or `tests`).
    var name = test
    if not test.startswith("test_"):
        name = "test_run_sql_" + test
    return String("komira//src/sql_shell:run_sql_tests ") + COMPILE + " " + dir + "/tests/" + name + "/" + name


def _e2e_key() -> String:
    # The history key of `sql_e2e_shell`'s coverage compile.
    var test = "test_sql_capability_shell_checks"
    return String("komira//src/sql_shell:sql_e2e_shell ") + COMPILE + " cov/tests/" + test + "/" + test


def _flat(mib: UInt32, secs: UInt32) -> List[UInt32]:
    # The points of `EVERY` seconds a run of `secs` seconds holding `mib` fills.
    var out = List[UInt32]()
    var count = (secs + EVERY - 1) // EVERY
    for _ in range(Int(count)):
        out.append(mib)
    return out^


def _repeat(mib: UInt32, count: Int) -> List[UInt32]:
    var out = List[UInt32]()
    for _ in range(count):
        out.append(mib)
    return out^


def _teach_run(mut engine: Engine, mut tables: Tables, id: String, key: String, class_: String, points: List[UInt32]) raises:
    # Teaches the engine the run `id` of the action `key` of target class `class_`.
    var spec = spec_of_action(key, class_, KIND)
    var job = memory_run_of(tables, id, spec^, EVERY, points)
    assert_true(observe(engine.sizes, job, run_booking()), id)


def _farm() raises -> World:
    # An engine over `host-8`, its memory judged by curve, taught the target's 64 compiles of the kind, `sql_e2e_shell`'s coverage compile's run and then the kind's 64 short runs.
    var on = "host-8"
    var w = world(Curves.On, naming(names_of(on)), names_of(on), BIG)
    var rows = _run_sql_tests()
    for n in range(len(rows)):
        _teach_run(
            w.engine, w.tables, "tests-" + String(n), _run_sql_key("tests", rows[n].test), TESTS, _flat(rows[n].most, rows[n].secs)
        )
    _teach_run(w.engine, w.tables, "e2e-run", _e2e_key(), E2E, _repeat(E2E_MIB, E2E_POINTS))
    for n in range(64):
        var key = String("komira//src/plan_harness:plan_harness ") + COMPILE + " cov/tests/t" + String(n) + "/t" + String(n)
        _teach_run(w.engine, w.tables, "plan-harness-" + String(n), key, SHORT, _repeat(KIND_MIB, KIND_POINTS))
    return w^


def _queued(mut tables: Tables, id: String) raises -> JobRecord:
    # The queued job `id` of the burst: `run_sql_tests`'s coverage compile of `id`, or, for `e2e`, `sql_e2e_shell`'s.
    var spec = spec_of_action(_e2e_key(), E2E, KIND) if id == "e2e" else spec_of_action(_run_sql_key("cov", id), COV, KIND)
    return queued_spec(tables, id, spec^)


def _terms(engine: Engine, job: String, ages_ms: List[UInt64]) raises -> List[UInt64]:
    # The charge of `job` on `host-8` at each of `ages_ms` after the last walk.
    var held = charged(engine, "host-8")
    var id = JobId.parse(job)
    var out = List[UInt64]()
    for age in ages_ms:
        out.append(held.job_at(id, age).value())
    return out^


def _one(var job: JobRecord) -> List[JobRecord]:
    var out = List[JobRecord]()
    out.append(job^)
    return out^


def _ms(*values: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    for v in values:
        out.append(v)
    return out^


def _open_host() raises -> OrderedMap[HostId, OpenHost]:
    return open_of(_offer())


def _offer() -> List[Tuple[String, Optional[UInt64]]]:
    var out = List[Tuple[String, Optional[UInt64]]]()
    out.append(Tuple[String, Optional[UInt64]](String("host-8"), Optional[UInt64](ROOM)))
    return out^


# Asserts a coverage compile of `run_sql_tests` whose action and target class have kept no run is
# charged its target's compiles of its kind from age 0 to the end of the shortest of them, each
# point at least the least any of them held and at most the most (the mean of those still
# running), and nothing past the longest: at 0, at the kind's 180th second and past it, and at
# the shortest's 538th second; and nothing 200 s past the longest. Catches the job charged its
# kind's short runs, 3,436 MiB to its 192nd second and nothing after, while its target's compiles
# of the same test files held 9,460 to 11,840 MiB for nine minutes and more.
def test_a_new_coverage_compile_is_charged_its_targets_compiles_of_its_kind_before_its_kind() raises:
    var w = _farm()
    var compile = _queued(w.tables, "window_frames")
    var open = _open_host()
    _ = walk(w.engine, _one(compile^), open, List[Tuple[String, Booked]](), NOW_MS)
    var ages = _ms(0, 180_000, 200_000, SHORTEST_S * 1_000 - 1_000)
    var found = _terms(w.engine, "window_frames", ages)
    for n in range(len(ages)):
        var term = found[n]
        var within = term >= LEAST_MIB * MIB and term <= MOST_MIB * MIB
        assert_true(within, String(term) + " bytes at " + String(ages[n]) + " ms")
    var past = _terms(w.engine, "window_frames", _ms((LONGEST_S + 200) * 1_000))
    assert_equal(past[0], UInt64(0))


# Asserts the burst `host-8` took is charged by its target's compiles: the walk that offers it
# the ten jobs beside its 29,201,911,411 bytes places all ten (the host books 228,653,490,176),
# and then holds at its largest at least those bytes, nine times the least a compile of the
# target held (9,460 MiB) and `sql_e2e_shell`'s 16,033 MiB: 135,289,491,059 bytes. Catches the
# nine charged their kind's 3,436 MiB to their 192nd second, which left the host's sum at about
# 45 GB, as its placement lines logged (`booked_max_after_bytes` 45,440,865,762 after the last),
# and the host open to the compiles that followed.
#
# The ten are all placed after the change too: charged what the target's compiles held, nine of
# them and `sql_e2e_shell` fit the 199 GB the host had free. They held 15 to 21 GB each, more
# than any run of their kin: none of the target's coverage compiles that ended in the seven hours
# before had succeeded, so no run taught what a coverage compile of it holds.
def test_the_burst_host_8_took_is_charged_its_targets_compiles() raises:
    var w = _farm()
    var others = running(w.engine, "host-8", "others", Optional[JobRecord](), OTHERS, Optional[UInt64](600_000))
    hear(w.engine, "host-8", 1, OTHERS, NOW_MS - 1_000)
    var queue = List[JobRecord]()
    var ids = _burst()
    for id in ids:
        queue.append(_queued(w.tables, id))
    var open = _open_host()
    var booked = List[Tuple[String, Booked]]()
    booked.append(Tuple[String, Booked](String("host-8"), others^))
    var decided = walk(w.engine, queue, open, booked, NOW_MS)
    var placed = placed_on(decided)
    assert_equal(len(placed), len(ids))
    for n in range(len(ids)):
        assert_equal(placed[n], ids[n] + "@host-8")
    var held = charged(w.engine, "host-8")
    var least = OTHERS + 9 * LEAST_MIB * MIB + UInt64(E2E_MIB) * MIB
    assert_equal(least, UInt64(135_289_491_059))
    var most = held.peak().total
    assert_true(most >= least, String(most) + " bytes at most")
    assert_true(most <= ROOM, String(most) + " bytes at most")


# Asserts a coverage compile whose own class holds a peak but no memory run (a run with no memory
# series, whose peak is its group's `memory.peak`: 1 GiB here) is booked flat from its own class
# and charged the most that class's runs measured, its own run's 1 GiB, at its start, at 200 s, at
# its target's shortest compile's 538th second and 200 s past their longest: what its own run
# measured, not its target's compiles' rows (9,460 to 11,840 MiB). Catches a class whose own run
# measured its memory read by its kin's curve because it keeps no memory run: on a build farm,
# coverage compiles whose own classes the profiles' bound had dropped were read by their target's
# test compiles, one low figure for every file.
def test_a_coverage_compile_with_a_peak_and_no_curve_of_its_own_is_charged_its_own_peak_for_its_life() raises:
    var w = _farm()
    var spec = spec_of_action(_run_sql_key("cov", "make_date"), COV, KIND)
    var peaked = without_series_of(w.tables, "own", spec^)
    assert_true(observe(w.engine.sizes, peaked, run_booking()))
    var compile = _queued(w.tables, "make_date")
    assert_true(Bool(target_key_of(compile)))
    var open = _open_host()
    _ = walk(w.engine, _one(compile.copy()), open, List[Tuple[String, Booked]](), NOW_MS)
    var from_ = sized_from(w.engine.sizes, compile, Day(0))
    assert_true(Bool(from_))
    assert_true(from_.value() == SizedFrom.Class)
    var own = key_of(compile)
    var most = class_max_memory_of(w.engine.sizes, own, Day(0))
    assert_equal(most.value(), 1_024 * MIB)
    var ages = _ms(0, 200_000, SHORTEST_S * 1_000 - 1_000, (LONGEST_S + 200) * 1_000)
    var found = _terms(w.engine, "make_date", ages)
    for n in range(4):
        assert_equal(found[n], 1_024 * MIB)


def main() raises:
    test_a_new_coverage_compile_is_charged_its_targets_compiles_of_its_kind_before_its_kind()
    test_the_burst_host_8_took_is_charged_its_targets_compiles()
    test_a_coverage_compile_with_a_peak_and_no_curve_of_its_own_is_charged_its_own_peak_for_its_life()
    print("test_memory_target_kind: PASS")
