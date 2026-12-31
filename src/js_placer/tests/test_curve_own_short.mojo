# =============================================================================
# test_curve_own_short.mojo: many compiles of one build action whose own kept CPU
# runs are short, beside a kind whose runs are long, on a curve host
# (`docs/design/curve-sum.md`, section 3): a compile is read by its own action's
# curve alone, to where its runs end and 0 past that, and once older than every
# one of them it is charged its action's flat figure for 62 s; the kind's long
# runs are never read for it, as the target's and the kind's are not read for
# memory past a job's own class's runs.
#
# The action's own three runs used 4 cores for 80 s, and the six other runs its
# kind kept (nine with the action's) 16 cores for 1,408 s. The host has 88 cores
# and runs nothing else. The runs are taught flat, the action's at 8 s a point and
# the kind's at 16 s.
#
# The port of crates/js-sched-placer/src/curve_own_short_tests.rs: the tests
# a_host_takes_every_compile_of_a_short_action_that_its_own_runs_say_fit and
# a_compile_is_charged_its_actions_runs_and_then_its_flat_figure_once_it_outlives_them.
#
# Differences from the Rust tests: the ages of the second test are `UInt64`
# milliseconds with 0 for a job not started yet, which the Rust test spells
# `None`; what the walk placed is compared as the text `job@host`.
#
# Catches a compile read past its own action's runs by its kind's curve: then the
# walk takes five (5 x 16 = 80 cores) and refuses the rest, as the kind's long
# compiles would book every young compile on the build hosts; and, in the second
# test, 16 cores from age 80 s to 1,408 s.
# =============================================================================

from js_jobs import JobRecord, JobSpec
from js_placer.curves import CurveSettings, TermSource
from js_placer.engine import Engine
from js_placer.engine_curve import table_of
from js_placer.sizes_base import bounds_of
from js_placer.sizes_class import Curves
from js_placer.sizes_mean import mean_keys_of
from js_placer.sizes_mean_on import set_bounds
from js_placer.sizes_observe_on import observe
from js_placer.sizes_profile_ahead import FLAT_TERM_MS, CurveCache, Resource
from js_placer.sizes_profile_ahead_on import ahead_of
from js_placer.testing import Tables, at, host
from js_placer.testing_curve_room import (
    NOW_MS,
    Said,
    aged,
    assert_said,
    assert_texts,
    engine_in,
    figures,
    live,
    mode,
    ms_list,
    names_of,
    of,
    refusal,
    totals,
    unstarted,
    walk,
)
from js_placer.testing_curves import queued_spec, run_booking, series_run_of, spec_of_action
from js_sched.refusal import RefusalKind
from std.testing import assert_equal, assert_true

comptime OWN: UInt64 = 4_000
"""What the action's own runs used, in millicores, for 80 s: 4 cores (64 sixteenths)."""
comptime OWN_ENDS_MS: UInt64 = 80_000
"""Where the action's own runs end, in milliseconds: 10 points of 8 s."""
comptime KIND_ENDS_MS: UInt64 = 1_408_000
"""Where the kind's long runs end, in milliseconds: 88 points of 16 s."""
comptime README: String = "readme.mojo-compile.build"
"""The `size-class` label of the action's target."""
comptime LONG_TARGET: String = "long.mojo-compile.build"
"""The `size-class` label of the target whose compiles run long."""
comptime KIND: String = "mojo-compile.build.kind"
"""The `size-fallback` label of every Mojo compile: its kind."""
comptime ACTION: String = "komira//src/readme:readme mojo_compile build/tests/readme/bin/readme"
"""The history key of the action every queued compile is a job of."""
comptime QUEUED: Int = 20
"""How many of its compiles are queued at once: 20 x 4 cores fit the host's 88, and 20 x 16 cores of the kind's long runs would not."""


def _flat(level: UInt16, points: Int) -> List[UInt16]:
    var out = List[UInt16]()
    for _ in range(points):
        out.append(level)
    return out^


def _teach_run(mut engine: Engine, mut tables: Tables, id: String, var spec: JobSpec, points: List[UInt16], seconds: UInt32) raises:
    # Teaches `engine` the run `id` of `spec`, whose CPU series is `points` at `seconds` a point.
    var job = series_run_of(tables, id, spec^, points, seconds)
    assert_true(observe(engine.sizes, job, run_booking()), String(job.id.as_str()))


def _farm(mut tables: Tables) raises -> Engine:
    # An engine over host `a`, booked by curve, taught the kind's six long runs and then the action's three short ones, its bounds
    # known.
    var engine = engine_in(mode(Curves.On), CurveSettings(), names_of("a"))
    for n in range(6):
        var key = "komira//src/long:long mojo_compile build/t" + String(n)
        _teach_run(engine, tables, "long-" + String(n), spec_of_action(key, LONG_TARGET, KIND), _flat(256, 88), 16)
    for n in range(3):
        _teach_run(engine, tables, "readme-run-" + String(n), spec_of_action(ACTION, README, KIND), _flat(64, 10), 8)
    set_bounds(engine.sizes, bounds_of(engine.capacities()))
    return engine^


def _queued(mut tables: Tables, id: String) raises -> JobRecord:
    # The queued compile `id` of `ACTION`.
    return queued_spec(tables, id, spec_of_action(ACTION, README, KIND))


# Asserts that the walk that offers host `a` twenty compiles of one action whose own runs used 4 cores for 80 s places all twenty
# (80 cores of its 88) and refuses none as `cpu-curve`, though the action's kind kept six other runs of 16 cores for 1,408 s.
def test_a_host_takes_every_compile_of_a_short_action_that_its_own_runs_say_fit() raises:
    var tables = Tables()
    var engine = _farm(tables)
    var queue = List[JobRecord]()
    var all = List[String]()
    for n in range(QUEUED):
        var id = "readme_" + ("0" if n < 10 else "") + String(n)
        queue.append(_queued(tables, id))
        all.append(id + "@a")
    var walked = walk(engine, queue, names_of("a"), NOW_MS)
    assert_texts(walked.placed_text(), all)
    assert_said(refusal(engine, "a", RefusalKind.CpuCurve), Optional[Said]())


# Asserts what host `a`'s table charges a compile of the action alone on it, to the millicore, at the moments its own runs and its
# kind's end and either side of them: placed and not started, or 60 s old (within its own runs), 4 cores to its age 80 s and 0 from
# there (the kind's 16 cores to 1,408 s are never counted); 200 s old (past every one of its own runs), no curve and its flat
# figure (here the median of its own runs' mean CPU, as the history gives it) for 62 s from now and 0 after.
def test_a_compile_is_charged_its_actions_runs_and_then_its_flat_figure_once_it_outlives_them() raises:
    var ages = ms_list(0, 60_000, 200_000)
    for n in range(3):
        var age = ages[n]
        var label = String(age) + " ms old"
        var offsets: List[UInt64]
        if age < OWN_ENDS_MS:
            offsets = ms_list(0, 1, Int(OWN_ENDS_MS - age - 1), Int(OWN_ENDS_MS - age), Int(300_000 - age), Int(KIND_ENDS_MS - age - 1))
        else:
            offsets = ms_list(0, 1, Int(FLAT_TERM_MS - 1), Int(FLAT_TERM_MS), 300_000, Int(KIND_ENDS_MS - age - 1))
        var tables = Tables()
        var engine = _farm(tables)
        var compile = _queued(tables, "readme_00")
        live(engine, "a", "readme_00", OWN, of(compile), aged(age) if n > 0 else unstarted())
        engine.book.curves.clear()
        var table = table_of(engine, host("a"), at(NOW_MS))
        var keys = mean_keys_of(compile)
        var cache = CurveCache()
        var read = ahead_of(engine.sizes, keys, Resource.Cpu, age, at(NOW_MS), cache)
        assert_true(Bool(read), "bounds are known")
        var held = OWN
        var source = TermSource.Class
        if age >= OWN_ENDS_MS:
            held = read.value().flat
            source = TermSource.Flat
        assert_equal(Bool(read.value().curve), age < OWN_ENDS_MS, label)
        assert_true(read.value().source == source, label + ": the source of the term")
        assert_texts(totals(table, offsets), figures(Int(held), Int(held), Int(held), 0, 0, 0), label)


def main() raises:
    test_a_host_takes_every_compile_of_a_short_action_that_its_own_runs_say_fit()
    test_a_compile_is_charged_its_actions_runs_and_then_its_flat_figure_once_it_outlives_them()
    print("test_curve_own_short: PASS")
