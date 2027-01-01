# =============================================================================
# test_curve_target.mojo: a build action whose own class has kept no CPU run, on
# a curve host: its term is read from its target class (its sibling actions, the
# class its `size-class` label names) before its kind (every target of its
# `size-fallback` label mixed), as its memory is.
#
# The rig is the farm's case on a host of 88 cores. Each Mojo compile sends a
# history key of its target, kind and output path, so each test binary's compile
# is a class seen once at most. The kind's runs are 20 library compiles of `json`
# (20 s at 3 cores), one compile of `komira`, the largest target (1,024 s at 64
# cores), and three earlier compiles of `wns`'s test binaries (320 s: 8 cores for
# 40 s, then 2 cores), each of a key of its own; those three are `wns`'s target
# class. A compile of a new `wns` test binary 100 s old is past every `json`
# compile, so read by the kind it is charged a weighted mean of `komira` and the
# `wns` compiles there, many times what it uses, which is what the `wns` compiles
# used, 2 cores.
#
# The port of crates/js-sched-placer/src/curve_target_tests.rs: the tests
# a_host_whose_new_actions_use_little_takes_another_by_their_targets_curve,
# the_sum_60_s_ahead_is_what_the_targets_recorded_runs_used_at_the_jobs_ages,
# the_view_adds_up_a_curve_hosts_cpu_terms_by_the_history_each_is_read_from and
# a_class_of_runs_that_end_inside_a_second_fills_its_host_no_longer_than_they_ran.
#
# Differences from the Rust tests: the placements of a walk are compared as the
# text `job@host`; the totals of a table are compared as text; the terms of the
# view are compared source by source.
#
# Catches a CPU term of a new action read from its kind while its target class
# has runs, a term that goes on past its target's runs, a term counted under
# another history than the one it is read from, a source left out of the view,
# and a class of short runs read by its kind's long run.
# =============================================================================

from js_jobs import JobRecord, JobSpec
from js_placer.curves import CurveSettings, TermSource
from js_placer.engine import Engine
from js_placer.engine_curve import table_of
from js_placer.engine_hosts import curve_view, heard
from js_placer.sizes_base import bounds_of
from js_placer.sizes_class import Curves
from js_placer.sizes_mean_on import set_bounds
from js_placer.sizes_observe_on import observe
from js_placer.testing import Tables, at, host
from js_placer.testing_curve_room import (
    LIMIT,
    NOW_MS,
    aged,
    assert_texts,
    engine_in,
    figures,
    jobs_of,
    live,
    mode,
    ms_list,
    names_of,
    no_class,
    no_jobs,
    of,
    reading,
    unstarted,
    walk,
)
from js_placer.testing_curves import queued_of, queued_spec, run_booking, series_run_of, spec_of_action
from js_types.sched.usage import NodeLoad
from std.testing import assert_equal, assert_true

comptime KIND: String = "mojo-compile.build.kind"
"""The `size-fallback` label of every Mojo compile: its kind."""
comptime WNS: String = "wns.mojo-compile.build"
"""The `size-class` label of `wns`'s test binaries' compiles: its target and kind."""
comptime JSON: String = "json.mojo-compile.build"
"""The `size-class` label of `json`'s library compiles."""
comptime KOMIRA: String = "komira.mojo-compile.build"
"""The `size-class` label of `komira`'s compile, the largest of the kind."""
comptime INDEX_KEY: String = "komira//src/json:json graph_index json.graph/files"
"""The history key of an index step, which ends in a second or two."""
comptime INDEX: String = "json.index.build"
"""The `size-class` label of an index step."""
comptime INDEX_KIND: String = "index.build.kind"
"""The `size-fallback` label of an index step."""
comptime KOMIRA_KEY: String = "komira//src/komira:komira mojo_compile komira.mojoc"
"""The history key of `komira`'s compile."""
comptime WNS_STEADY: UInt64 = 2_000
"""What a `wns` compile uses after its first 40 s, in millicores: 2 cores."""
comptime WNS_START: UInt64 = 8_000
"""What a `wns` compile uses in its first 40 s, in millicores: 8 cores."""
comptime AGED_MS: UInt64 = 100_000
"""The age of a running compile of a new `wns` test binary at `NOW_MS`: 100 s, past every `json` compile (20 s) and inside the `wns` compiles (320 s)."""
comptime RUNNING: Int = 5
"""How many compiles of new `wns` test binaries run on the host."""


def _wns_key(test: String) -> String:
    # The history key of the compile of `wns`'s test binary `test`.
    return "komira//src/wns:wns mojo_compile tests/readme/bin/" + test


def _wns(test: String) raises -> JobSpec:
    # The spec of the compile of `wns`'s test binary `test`.
    return spec_of_action(_wns_key(test), WNS, KIND)


def _flat(level: UInt16, points: Int) -> List[UInt16]:
    var out = List[UInt16]()
    for _ in range(points):
        out.append(level)
    return out^


def _wns_series() -> List[UInt16]:
    # A `wns` compile, 4 s a point over 320 s: 8 cores (128 sixteenths) for 40 s, then 2 cores.
    var out = _flat(128, 10)
    out.extend(_flat(32, 70))
    return out^


def _teach_run(mut engine: Engine, mut tables: Tables, id: String, var spec: JobSpec, points: List[UInt16], seconds: UInt32) raises:
    # Teaches `engine` the run `id` of `spec`, whose CPU series is `points` at `seconds` a point.
    var job = series_run_of(tables, id, spec^, points, seconds)
    assert_true(observe(engine.sizes, job, run_booking()), String(job.id.as_str()))


def _teach_kind(mut engine: Engine, mut tables: Tables) raises:
    # Teaches `engine` the kind's runs (the module docs): 20 compiles of `json`, one of `komira` and three of `wns`'s test
    # binaries, each of a key of its own.
    for n in range(20):
        var key = "komira//src/json:json mojo_compile lib" + String(n) + "/json.mojoc"
        _teach_run(engine, tables, "json-" + String(n), spec_of_action(key, JSON, KIND), _flat(48, 10), 2)
    _teach_run(engine, tables, "komira-0", spec_of_action(KOMIRA_KEY, KOMIRA, KIND), _flat(1_024, 128), 8)
    for n in range(3):
        var test = "old" + String(n)
        _teach_run(engine, tables, "wns-" + test, _wns(test), _wns_series(), 4)


def _new_wns(mut tables: Tables, id: String) raises -> JobRecord:
    # The record of the compile of a new `wns` test binary, `id`, whose key has never run.
    return queued_spec(tables, id, _wns(id))


def _farm(mut tables: Tables, ages: List[UInt64]) raises -> Engine:
    # An engine over host `a`, booked by curve, taught the kind's runs, with the compiles of new `wns` test binaries `ages`
    # running on it, each `age` old at `NOW_MS` and booked 2 cores.
    var engine = engine_in(mode(Curves.On), CurveSettings(), names_of("a"))
    _teach_kind(engine, tables)
    for n in range(len(ages)):
        var name = "running-" + String(n)
        var record = _new_wns(tables, name)
        live(engine, "a", name, 2_000, of(record), aged(ages[n]))
    set_bounds(engine.sizes, bounds_of(engine.capacities()))
    return engine^


def _totals(mut engine: Engine, offsets: List[UInt64]) raises -> List[String]:
    # The total of host `a`'s table at `offsets` (milliseconds from `NOW_MS`), its curves read afresh.
    engine.book.curves.clear()
    var table = table_of(engine, host("a"), at(NOW_MS))
    var out = List[String]()
    for offset in offsets:
        out.append(String(table.total_at(offset)))
    return out^


# Asserts the farm's case: a host whose five running compiles of new `wns` test binaries, 100 s old, use 2 cores each (its reading
# over the newest window is 10 cores) takes the compile of another new `wns` test binary. Each running compile is charged what its
# target's compiles used at its age, 2 cores, and the new one 8 cores for 40 s and 2 cores after: the sum is 18 cores at its
# fullest on a host of 88. Charged the kind's mean of the long runs at 100 s, where `komira`'s 64 cores weigh in, the five are
# charged far above the 10 cores the host reads, and once the reading's correction has faded the new compile is refused as
# `cpu-curve`.
def test_a_host_whose_new_actions_use_little_takes_another_by_their_targets_curve() raises:
    var tables = Tables()
    var ages = List[UInt64]()
    for _ in range(RUNNING):
        ages.append(AGED_MS)
    var engine = _farm(tables, ages)
    var used = WNS_STEADY * UInt64(RUNNING)
    heard(engine, host("a"), Optional[NodeLoad](reading(1, 0)), at(NOW_MS - 5_000))
    heard(engine, host("a"), Optional[NodeLoad](reading(2, used)), at(NOW_MS))
    var queued = _new_wns(tables, "queued")
    var walked = walk(engine, jobs_of(queued), names_of("a"), NOW_MS)
    assert_texts(walked.placed_text(), names_of("queued@a"))
    assert_texts(walked.waiting_text(), List[String]())
    var view = curve_view(engine)
    assert_true(Bool(view), "a curve view")
    var peak = view.value().host_peaks.get(host("a"))
    assert_true(Bool(peak), "a peak of host a")
    assert_equal(peak.value(), used + WNS_START, "within the " + String(LIMIT) + " m of the host")


# Asserts that the sum of a host's running compiles of new `wns` test binaries is, now and 60 s ahead, what their target's recorded
# compiles used at those ages, to the millicore (every point of those runs is a whole number of millicores): one compile 10 s old
# and four 100 s old are 8 + 4 x 2 = 16 cores now, and 5 x 2 = 10 cores 60 s ahead, when the young one is 70 s old; 290 s ahead the
# young one alone is running (300 s old) at 2 cores, and 310 s ahead none is. Read by the kind, the four aged compiles alone are
# about 70 cores at both offsets.
def test_the_sum_60_s_ahead_is_what_the_targets_recorded_runs_used_at_the_jobs_ages() raises:
    var tables = Tables()
    var ages = ms_list(10_000, Int(AGED_MS), Int(AGED_MS), Int(AGED_MS), Int(AGED_MS))
    var engine = _farm(tables, ages)
    var now = WNS_START + 4 * WNS_STEADY
    var ahead = 5 * WNS_STEADY
    assert_texts(
        _totals(engine, ms_list(0, 60_000, 290_000, 310_000)),
        figures(Int(now), Int(ahead), Int(WNS_STEADY), 0),
    )


def _term(engine: Engine, source: TermSource, expected: UInt64) raises:
    var view = curve_view(engine)
    assert_true(Bool(view), "a curve view")
    var terms = view.value().host_terms.get(host("a"))
    assert_true(Bool(terms), "terms of host a")
    var found = terms.value().get(source)
    assert_true(Bool(found), String(source) + ": a total")
    assert_equal(len(found.value()), 2)
    assert_equal(found.value()[0], expected, String(source) + " now")
    assert_equal(found.value()[1], expected, String(source) + " 60 s ahead")


# Asserts what the view says host `a`'s running jobs' CPU terms add up to, by the history each is read from, now and 60 s ahead: a
# compile of `komira` 100 s old is read by its own class (64 cores at both offsets); a compile of a new `wns` test binary 100 s
# old by its target (2 cores); a compile of a target that has never run, 400 s old, by the kind, past every `wns` compile, where
# `komira`'s alone runs (64 cores); a job of a class no run has taught, which names no target or kind, by its flat figure for 62 s
# (its client's median of the runs' means, 2,999 millicores: a `json` compile's 60 s of CPU over the wall the rig's record
# measures, a few milliseconds over its 20 s, at both offsets, 60 s being within the 62); and a job whose record is not read by its
# flat booking for its life (1.5 cores).
def test_the_view_adds_up_a_curve_hosts_cpu_terms_by_the_history_each_is_read_from() raises:
    var tables = Tables()
    var engine = _farm(tables, ms_list(Int(AGED_MS)))
    var own = queued_spec(tables, "own", spec_of_action(KOMIRA_KEY, KOMIRA, KIND))
    live(engine, "a", "own", 2_000, of(own), aged(AGED_MS))
    var key = "komira//src/new:new mojo_compile tests/first/first"
    var stranger = queued_spec(tables, "stranger", spec_of_action(key, "new.mojo-compile.build", KIND))
    live(engine, "a", "stranger", 2_000, of(stranger), aged(400_000))
    var cold = queued_of(tables, "cold", "cold")
    live(engine, "a", "cold", 2_000, of(cold), aged(AGED_MS))
    live(engine, "a", "unread", 1_500, no_class(), aged(AGED_MS))
    var walked = walk(engine, no_jobs(), names_of("a"), NOW_MS)
    assert_texts(walked.placed_text(), List[String]())
    assert_texts(walked.waiting_text(), List[String]())
    var view = curve_view(engine)
    assert_true(Bool(view), "a curve view")
    assert_equal(len(view.value().host_terms), 1)
    assert_equal(len(view.value().host_terms.get(host("a")).value()), 5)
    _term(engine, TermSource.Class, 64_000)
    _term(engine, TermSource.Target, WNS_STEADY)
    _term(engine, TermSource.Kind, 64_000)
    _term(engine, TermSource.Flat, 2_999)
    _term(engine, TermSource.Named, 1_500)


def _index_run(mut tables: Tables, id: String) raises -> JobRecord:
    # A run of an index step that ended inside a second: 1.3 s at one core, as its agent sends it (two points of one second, the
    # last the mean over the 0.3 s it covers) with its exact CPU time.
    var spec = spec_of_action(INDEX_KEY, INDEX, INDEX_KIND)
    var points = List[UInt16]()
    points.append(16)
    points.append(16)
    var job = series_run_of(tables, id, spec^, points, 1)
    job.result.value().cpu_series.value().run_usec = 1_300_000
    job.result.value().usage.value().cpu_time_ns = 1_300_000_000
    return job^


# Asserts that jobs of a class whose every run lasted 1.3 s are in their host's sum for as long as those runs lasted: twenty of
# them placed and not started are 20 cores now and nothing 10 s ahead, though the one other run of their kind used 4 cores for a
# minute. A class whose short runs are refused has no curve, and its jobs are read by that kind's long run: 80 cores of the host's
# 88, 10 s ahead of jobs that end in 1.3 s.
def test_a_class_of_runs_that_end_inside_a_second_fills_its_host_no_longer_than_they_ran() raises:
    var tables = Tables()
    var engine = engine_in(mode(Curves.On), CurveSettings(), names_of("a"))
    _teach_run(engine, tables, "long", spec_of_action("other index", "other.index.build", INDEX_KIND), _flat(64, 60), 1)
    for n in range(3):
        var job = _index_run(tables, "index-" + String(n))
        assert_true(observe(engine.sizes, job, run_booking()), String(job.id.as_str()))
    for n in range(20):
        var name = "placed-" + String(n)
        var record = queued_spec(tables, name, spec_of_action(INDEX_KEY, INDEX, INDEX_KIND))
        live(engine, "a", name, 1_000, of(record), unstarted())
    set_bounds(engine.sizes, bounds_of(engine.capacities()))
    assert_texts(_totals(engine, ms_list(0, 10_000)), figures(20_000, 0))


def main() raises:
    test_a_host_whose_new_actions_use_little_takes_another_by_their_targets_curve()
    test_the_sum_60_s_ahead_is_what_the_targets_recorded_runs_used_at_the_jobs_ages()
    test_the_view_adds_up_a_curve_hosts_cpu_terms_by_the_history_each_is_read_from()
    test_a_class_of_runs_that_end_inside_a_second_fills_its_host_no_longer_than_they_ran()
    print("test_curve_target: PASS")
