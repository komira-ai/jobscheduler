# =============================================================================
# test_memory_short_kin.mojo: a build action that has never run, whose sibling
# actions' only finished runs are the short ones, under `--placement-curves on`:
# its target class's curve ends where those runs end, and past that age it is
# charged its kind's curve, before it is placed as once it runs.
#
# The port of crates/js-sched-placer/src/memory_short_kin_tests.rs: the tests
# a_host_stops_taking_new_actions_whose_kind_outlasts_their_targets_short_runs,
# a_new_action_is_charged_at_an_age_what_it_is_charged_once_it_is_that_old and
# an_action_with_a_run_of_its_own_is_charged_nothing_past_that_run.
#
# The rig is a build host as a job server's log recorded it. The coverage compiles
# of one target, `sql_shell`, ran for the first time. The first to finish were the
# smallest, so the target class had kept five runs: 56 to 99 s long, 2,409 to 3,987
# MiB at their most. In that time the host took ten more of the target's coverage
# compiles, each of an action that had never run. The six longest of the kind's
# last 64 runs lasted 600 s and more, 1,413 s at most, and peaked at 13,202 MiB on
# average. The host's other jobs were counted at 117,890 MiB, of the 218,052 MiB it
# books. The runs are taught flat at the most each held, at 8 s a point.
#
# Differences from Rust:
#
#   - The rig is `testing_memory.mojo`'s; a tuple argument is separate arguments.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import Booked, JobId, JobRecord
from js_placer.engine import Engine
from js_placer.sizes_class import Curves
from js_placer.sizes_observe_on import observe
from js_placer.testing import Tables
from js_placer.testing_curves import memory_run_of, queued_spec, run_booking, spec_of_action
from js_placer.testing_memory import (
    BIG,
    MemoryRefusal,
    assert_refusal,
    charge,
    hear,
    memory_of,
    memory_refusal_at,
    naming,
    names_of,
    open_of,
    placed_on,
    running,
    walk,
    world,
)
from js_sizing import MIB

# The farm time of the walks, in milliseconds.
comptime NOW_MS: UInt64 = 5_000_000
# What the host books.
comptime ROOM: UInt64 = 218_052 * MIB
# What its other jobs were counted at.
comptime OTHERS: UInt64 = 117_890 * MIB
# What the kind's long runs held, in MiB.
comptime LONG_MIB: UInt32 = 13_202
# The seconds of a point of the runs' memory series.
comptime EVERY: UInt32 = 8
# The `size-class` label of `sql_shell`'s coverage compiles: its target and kind and `cov`.
comptime SQL_SHELL = "sql-shell.mojo-compile.cov.build"
# The `size-class` label of the coverage compiles of the target whose runs are long.
comptime SDK_EXEC = "sdk-exec.mojo-compile.cov.build"
# The `size-fallback` label of every Mojo compile: its kind.
comptime KIND = "mojo-compile.build.kind"
# The first age no finished run of the target reached, in points of the kind's 16 s: the longest
# ended at 104 s, so it is in the point from 96 s to 112 s, which holds the kind's figure too.
comptime PAST_TARGET_MS: UInt64 = 112_000
# The offset the kind's long runs ended at: 88 points of 16 s.
comptime KIND_ENDS_MS: UInt64 = 1_408_000
# The host's name.
comptime HOST = "skylake-9"


def _offer(memory: Optional[UInt64]) -> List[Tuple[String, Optional[UInt64]]]:
    # The offer of the host alone, held to `memory`.
    var out = List[Tuple[String, Optional[UInt64]]]()
    out.append(Tuple[String, Optional[UInt64]](String(HOST), memory))
    return out^


def _taken() -> List[String]:
    # The compiles the host took, in order.
    return names_of(
        "refusal_position",
        "grouped_float_workers",
        "union_all",
        "expr_beside_agg",
        "window_frames",
        "group_keys",
        "s3",
        "url_refused",
        "timers_off",
        "cli",
    )


def _teach_run(
    mut engine: Engine, mut tables: Tables, id: String, key: String, class_: String, every: UInt32, points: List[UInt32]
) raises:
    # Teaches the engine the run `id` of the action `key` of target class `class_`.
    var spec = spec_of_action(key, class_, KIND)
    var job = memory_run_of(tables, id, spec^, every, points)
    assert_true(observe(engine.sizes, job, run_booking()), id)


def _sql_shell(test: String) -> String:
    # The history key of `sql_shell`'s coverage compile of `test`.
    return "komira//src/sql_shell:sql_shell mojo_compile cov/tests/" + test + "/" + test


struct _Farm(Movable):
    var engine: Engine
    var tables: Tables

    def __init__(out self) raises:
        # An engine over the host, its memory judged by curve, taught the kind's six long runs and then the target's five.
        var w = world(Curves.On, naming(names_of(HOST)), names_of(HOST), BIG)
        for n in range(6):
            var key = "komira//src/sdk_exec:sdk_exec mojo_compile cov/tests/t" + String(n) + "/t" + String(n)
            var points = List[UInt32]()
            for _ in range(88):
                points.append(LONG_MIB)
            _teach_run(w.engine, w.tables, "long-" + String(n), key, SDK_EXEC, 16, points)
        var tests = names_of("test_input", "test_script", "test_library", "test_interrupt", "test_output")
        var counts = List[Int]()
        counts.append(7)
        counts.append(8)
        counts.append(11)
        counts.append(12)
        counts.append(13)
        var most = List[UInt32]()
        most.append(2_409)
        most.append(2_435)
        most.append(3_547)
        most.append(3_683)
        most.append(3_987)
        for n in range(5):
            var points = List[UInt32]()
            for _ in range(counts[n]):
                points.append(most[n])
            _teach_run(w.engine, w.tables, tests[n], _sql_shell(tests[n]), SQL_SHELL, EVERY, points)
        self.tables = Tables()
        self.engine = w^.split(self.tables)


def _queued(mut tables: Tables, test: String) raises -> JobRecord:
    # The queued coverage compile `test` of `sql_shell`, whose action has never run.
    return queued_spec(tables, test, spec_of_action(_sql_shell(test), SQL_SHELL, KIND))


def _some(v: UInt64) -> Optional[UInt64]:
    return Optional[UInt64](v)


def _expect(got: List[Optional[UInt64]], expected: List[Optional[UInt64]], label: String) raises:
    assert_equal(len(got), len(expected), label)
    for n in range(len(got)):
        assert_equal(Bool(got[n]), Bool(expected[n]), label + " " + String(n))
        if got[n]:
            assert_equal(got[n].value(), expected[n].value(), label + " " + String(n))


# Asserts the walk that offers the host the ten compiles it took places the seven that fit it
# by what their kind's long runs held (7 x 13,202 MiB beside the 117,890 MiB of the host's other
# jobs is 210,304 MiB of 218,052) and refuses the eighth as `memory-curve` 96 s ahead, in the
# point from 96 s to 112 s, where the target's runs end (104 s) and the kind's curve takes up: the
# kind's memory at a point is the largest mean over the runs that go on past it, which at every
# point is its six long runs alone (13,202 MiB; the target's five short runs are in the kind too,
# but only lower a mean that takes them in), so the point holds 13,202 MiB all through. The host is
# then held for it, and the last two wait. Catches a job of a new action counted 0 from the 104th
# second on, where its target's short runs end, which placed all ten: the host's jobs then held
# 131,210 MiB more than their curves said, and its swap filled.
def test_a_host_stops_taking_new_actions_whose_kind_outlasts_their_targets_short_runs() raises:
    var farm = _Farm()
    var others = running(farm.engine, HOST, "others", Optional[JobRecord](), OTHERS, Optional[UInt64](600_000))
    hear(farm.engine, HOST, 1, OTHERS, NOW_MS - 1_000)
    var taken = _taken()
    var queue = List[JobRecord]()
    for test in taken:
        queue.append(_queued(farm.tables, test))
    var open = open_of(_offer(Optional[UInt64](ROOM)))
    var on = List[Tuple[String, Booked]]()
    on.append(Tuple[String, Booked](String(HOST), others^))
    var decided = walk(farm.engine, queue, open, on, NOW_MS)
    var placed = placed_on(decided)
    assert_equal(len(placed), 7)
    for n in range(7):
        assert_equal(placed[n], taken[n] + "@" + String(HOST))
    var long = UInt64(LONG_MIB) * MIB
    var refused = memory_refusal_at(farm.engine, HOST)
    assert_refusal(
        refused,
        Optional[MemoryRefusal](MemoryRefusal(taken[7], OTHERS + 7 * long, long, ROOM, 96_000, 0)),
    )


# Asserts a compile of a new action is charged the same at an age before it is placed, just
# started and once it has passed the target's runs: its kind's 13,202 MiB from the 112th second,
# past its target's runs, to the end of its kind's, and nothing after, read by the walk that
# places it, by one 60 s later and by one 200 s later. Catches a charge that rises as the job ages with no new
# placement or reading: 0 at the walk that places it, 13,202 MiB at the one 200 s on.
def test_a_new_action_is_charged_at_an_age_what_it_is_charged_once_it_is_that_old() raises:
    var farm = _Farm()
    var compile = _queued(farm.tables, "union_all")
    var job = JobId.parse("union_all")
    var open = open_of(_offer(Optional[UInt64](ROOM)))
    var ages = List[UInt64]()
    ages.append(PAST_TARGET_MS)
    ages.append(300_000)
    ages.append(KIND_ENDS_MS - 1)
    ages.append(KIND_ENDS_MS)
    var long = UInt64(LONG_MIB) * MIB
    var queue = List[JobRecord]()
    queue.append(compile.copy())
    var decided = walk(farm.engine, queue, open, List[Tuple[String, Booked]](), NOW_MS)
    var held = charge(farm.engine, HOST).value().copy()
    var placed = List[Optional[UInt64]]()
    for age in ages:
        placed.append(_some(held.job_at(job, age).value()))
    var want = List[Optional[UInt64]]()
    want.append(_some(long))
    want.append(_some(long))
    want.append(_some(long))
    want.append(_some(0))
    _expect(placed, want, "placed")
    var flat = memory_of(decided[0].booked)
    for pass_ in range(2):
        var age_ms = UInt64(60_000) if pass_ == 0 else UInt64(200_000)
        var booked = running(
            farm.engine, HOST, "union_all", Optional[JobRecord](compile.copy()), flat, Optional[UInt64](age_ms)
        )
        var on = List[Tuple[String, Booked]]()
        on.append(Tuple[String, Booked](String(HOST), booked^))
        _ = walk(farm.engine, List[JobRecord](), open, on, NOW_MS)
        var after = charge(farm.engine, HOST).value().copy()
        var now = List[Optional[UInt64]]()
        for age in ages:
            if age < age_ms:
                now.append(Optional[UInt64]())
            else:
                now.append(_some(after.job_at(job, age - age_ms).value()))
        var expected = List[Optional[UInt64]]()
        if age_ms <= PAST_TARGET_MS:
            expected.append(_some(long))
        else:
            expected.append(Optional[UInt64]())
        expected.append(_some(long))
        expected.append(_some(long))
        expected.append(_some(0))
        _expect(now, expected, String(age_ms) + " ms old")


# Asserts a compile whose own action has kept a run is charged that run to its end and nothing
# after it, its target's and kind's runs not following it: its own run held 2,048 MiB for 80 s, so
# it is charged 2,048 MiB to its 80th second and 0 from there, also at its 300th second, where
# only the kind's long runs reach. Catches a job of an action with a run of its own charged its
# kin's long compiles past that run.
def test_an_action_with_a_run_of_its_own_is_charged_nothing_past_that_run() raises:
    var farm = _Farm()
    var points = List[UInt32]()
    for _ in range(10):
        points.append(2_048)
    _teach_run(farm.engine, farm.tables, "own", _sql_shell("union_all"), SQL_SHELL, EVERY, points)
    var compile = _queued(farm.tables, "union_all")
    var open = open_of(_offer(Optional[UInt64](ROOM)))
    var queue = List[JobRecord]()
    queue.append(compile^)
    _ = walk(farm.engine, queue, open, List[Tuple[String, Booked]](), NOW_MS)
    var held = charge(farm.engine, HOST).value().copy()
    var job = JobId.parse("union_all")
    assert_equal(held.job_at(job, 0).value(), 2_048 * MIB)
    assert_equal(held.job_at(job, 79_999).value(), 2_048 * MIB)
    assert_equal(held.job_at(job, 300_000).value(), UInt64(0))
    assert_equal(held.job_at(job, KIND_ENDS_MS).value(), UInt64(0))
    assert_equal(held.job_at(job, 80_000).value(), UInt64(0))


def main() raises:
    test_a_host_stops_taking_new_actions_whose_kind_outlasts_their_targets_short_runs()
    test_a_new_action_is_charged_at_an_age_what_it_is_charged_once_it_is_that_old()
    test_an_action_with_a_run_of_its_own_is_charged_nothing_past_that_run()
    print("test_memory_short_kin: PASS")
