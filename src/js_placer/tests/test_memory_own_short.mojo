# =============================================================================
# test_memory_own_short.mojo: many compiles of one build action whose own kept
# runs are short, under `--placement-curves on`: the action's class's curve ends
# where its runs end, and a compile that runs past that age is charged the
# action's flat figure for as long as it runs, not its kind's long compiles, so
# it is tested and charged the same before it is placed as once it runs.
#
# The port of crates/js-sched-placer/src/memory_own_short_tests.rs: the tests
# a_host_takes_all_the_compiles_of_a_short_action_that_its_own_runs_say_fit and
# a_compile_is_charged_its_actions_runs_and_then_its_flat_figure_once_it_outlives_them.
#
# The shape is that of a target whose actions' own runs are short and small while
# its kind holds long, large compiles: the action's own three runs held 2,048 MiB
# for 80 s, and its kind's six long runs held 13,202 MiB for 1,408 s. The host
# books 218,052 MiB and runs nothing else. The runs are taught flat, the action's
# at 8 s a point and the kind's at 16 s.
#
# Differences from Rust:
#
#   - The rig is `testing_memory.mojo`'s; a tuple argument is separate arguments.
#   - A walk's placements are `Decided` values; a compile's record is found by its id.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Booked, JobId, JobRecord
from js_placer.engine import Engine
from js_placer.sizes_class import Curves
from js_placer.sizes_observe_on import observe
from js_placer.testing import Tables
from js_placer.testing_curves import memory_run_of, queued_spec, run_booking, spec_of_action
from js_placer.testing_memory import (
    BIG,
    charge,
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
# The host's name.
comptime HOST = "build-1"
# What the host books.
comptime ROOM: UInt64 = 218_052 * MIB
# What the action's own runs held, in MiB, for `OWN_POINTS` points of 8 s.
comptime OWN_MIB: UInt32 = 2_048
# The points of 8 s of the action's own runs: 80 s.
comptime OWN_POINTS: Int = 10
# Where the action's own runs end, in milliseconds.
comptime OWN_ENDS_MS: UInt64 = 80_000
# What the kind's long runs held, in MiB, for 88 points of 16 s.
comptime LONG_MIB: UInt32 = 13_202
# Where the kind's long runs end, in milliseconds: 88 points of 16 s.
comptime KIND_ENDS_MS: UInt64 = 1_408_000
# The `size-class` label of the action's target and kind.
comptime README = "readme.mojo-compile.build"
# The `size-class` label of the target whose compiles run long.
comptime LONG = "long.mojo-compile.build"
# The `size-fallback` label of every Mojo compile: its kind.
comptime KIND = "mojo-compile.build.kind"
# The history key of the action every queued compile is a job of.
comptime ACTION = "komira//src/readme:readme mojo_compile build/tests/readme/bin/readme"
# How many of its compiles are queued at once.
comptime QUEUED: Int = 20


def _offer(memory: Optional[UInt64]) -> List[Tuple[String, Optional[UInt64]]]:
    # The offer of the host alone, held to `memory`.
    var out = List[Tuple[String, Optional[UInt64]]]()
    out.append(Tuple[String, Optional[UInt64]](String(HOST), memory))
    return out^


def _teach_run(
    mut engine: Engine, mut tables: Tables, id: String, key: String, class_: String, every: UInt32, points: List[UInt32]
) raises:
    # Teaches the engine the run `id` of the action `key` of target class `class_`, a point every `every` seconds.
    var spec = spec_of_action(key, class_, KIND)
    var job = memory_run_of(tables, id, spec^, every, points)
    assert_true(observe(engine.sizes, job, run_booking()), id)


struct _Farm(Movable):
    var engine: Engine
    var tables: Tables

    def __init__(out self) raises:
        # An engine over `HOST`, its memory judged by curve, taught the kind's six long runs and then the action's three short ones.
        var w = world(Curves.On, naming(names_of(HOST)), names_of(HOST), BIG)
        for n in range(6):
            var key = "komira//src/long:long mojo_compile build/t" + String(n)
            var points = List[UInt32]()
            for _ in range(88):
                points.append(LONG_MIB)
            _teach_run(w.engine, w.tables, "long-" + String(n), key, LONG, 16, points)
        for n in range(3):
            var points = List[UInt32]()
            for _ in range(OWN_POINTS):
                points.append(OWN_MIB)
            _teach_run(w.engine, w.tables, "readme-run-" + String(n), ACTION, README, 8, points)
        self.tables = Tables()
        self.engine = w^.split(self.tables)


def _queued(mut tables: Tables, id: String) raises -> JobRecord:
    # The queued compile `id` of `ACTION`.
    return queued_spec(tables, id, spec_of_action(ACTION, README, KIND))


def _id_of(n: Int) -> String:
    return "readme_" + (String("0") if n < 10 else String("")) + String(n)


def _ages() -> List[UInt64]:
    var out = List[UInt64]()
    out.append(0)
    out.append(OWN_ENDS_MS - 1)
    out.append(OWN_ENDS_MS)
    out.append(KIND_ENDS_MS - 1)
    out.append(KIND_ENDS_MS)
    return out^


# Asserts that the walk that offers the host twenty compiles of one action whose own runs held
# 2,048 MiB for 80 s places all twenty, each charged those runs and then its flat 2,048 MiB, and
# refuses none; and that the host's sum, with the twenty running 100 s old (on an engine that holds
# them alone), is 20 x 2,048 MiB at its largest, within the 218,052 MiB the host books. Catches a
# compile charged its kind's 13,202 MiB past its own class's runs, which refuses the seventeenth
# of the twenty although the compiles hold 2,048 MiB each.
def test_a_host_takes_all_the_compiles_of_a_short_action_that_its_own_runs_say_fit() raises:
    var farm = _Farm()
    var queue = List[JobRecord]()
    for n in range(QUEUED):
        queue.append(_queued(farm.tables, _id_of(n)))
    var open = open_of(_offer(Optional[UInt64](ROOM)))
    var decided = walk(farm.engine, queue, open, List[Tuple[String, Booked]](), NOW_MS)
    var refused = memory_refusal_at(farm.engine, HOST)
    var later = _Farm()
    var booked = List[Tuple[String, Booked]]()
    for one in decided:
        var model = Optional[JobRecord]()
        for q in queue:
            if q.id == one.job:
                model = Optional[JobRecord](q.copy())
        var on = running(
            later.engine, HOST, String(one.job.as_str()), model^, memory_of(one.booked), Optional[UInt64](100_000)
        )
        booked.append(Tuple[String, Booked](String(HOST), on^))
    _ = walk(later.engine, List[JobRecord](), open, booked, NOW_MS)
    var held = charge(later.engine, HOST).value().copy()
    var own = UInt64(OWN_MIB) * MIB
    assert_equal(held.peak().total, UInt64(QUEUED) * own)
    var placed = placed_on(decided)
    assert_equal(len(placed), QUEUED)
    for n in range(QUEUED):
        assert_equal(placed[n], _id_of(n) + "@" + String(HOST))
    assert_false(Bool(refused))


def _expect(got: List[Optional[UInt64]], expected: List[Optional[UInt64]], label: String) raises:
    assert_equal(len(got), len(expected), label)
    for n in range(len(got)):
        assert_equal(Bool(got[n]), Bool(expected[n]), label + " " + String(n))
        if got[n]:
            assert_equal(got[n].value(), expected[n].value(), label + " " + String(n))


def _some(v: UInt64) -> Optional[UInt64]:
    return Optional[UInt64](v)


# Asserts a compile of the action is charged its own class's runs to their end, 2,048 MiB to its
# 80th second and 0 after, read by the walk that places it; one 60 s old, still within them, the
# same for the 20 s left; and one 200 s old, past them, its flat 2,048 MiB for as long as it runs.
# Catches a charge past the action's runs that is its kind's 13,202 MiB, and an outlived compile
# charged nothing.
def test_a_compile_is_charged_its_actions_runs_and_then_its_flat_figure_once_it_outlives_them() raises:
    var farm = _Farm()
    var compile = _queued(farm.tables, "readme_00")
    var job = JobId.parse("readme_00")
    var open = open_of(_offer(Optional[UInt64](ROOM)))
    var ages = _ages()
    var own = UInt64(OWN_MIB) * MIB
    var queue = List[JobRecord]()
    queue.append(compile.copy())
    var decided = walk(farm.engine, queue, open, List[Tuple[String, Booked]](), NOW_MS)
    var held = charge(farm.engine, HOST).value().copy()
    var placed = List[Optional[UInt64]]()
    for age in ages:
        placed.append(_some(held.job_at(job, age).value()))
    var want = List[Optional[UInt64]]()
    want.append(_some(own))
    want.append(_some(own))
    want.append(_some(0))
    want.append(_some(0))
    want.append(_some(0))
    _expect(placed, want, "placed")
    var flat = memory_of(decided[0].booked)
    for pass_ in range(2):
        var age_ms = UInt64(60_000) if pass_ == 0 else UInt64(200_000)
        var expected = List[Optional[UInt64]]()
        if pass_ == 0:
            expected.append(Optional[UInt64]())
            expected.append(_some(own))
            expected.append(_some(0))
            expected.append(_some(0))
            expected.append(_some(0))
        else:
            expected.append(Optional[UInt64]())
            expected.append(Optional[UInt64]())
            expected.append(Optional[UInt64]())
            expected.append(_some(own))
            expected.append(_some(own))
        var booked = running(
            farm.engine, HOST, "readme_00", Optional[JobRecord](compile.copy()), flat, Optional[UInt64](age_ms)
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
        _expect(now, expected, String(age_ms) + " ms old")


def main() raises:
    test_a_host_takes_all_the_compiles_of_a_short_action_that_its_own_runs_say_fit()
    test_a_compile_is_charged_its_actions_runs_and_then_its_flat_figure_once_it_outlives_them()
    print("test_memory_own_short: PASS")
