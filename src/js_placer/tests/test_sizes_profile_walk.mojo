# =============================================================================
# test_sizes_profile_walk.mojo: the profiles of the classes a queued job names, kept when the bound on the profiles is passed, on an engine under `--placement-curves on` that has walked the queue.
#
# Also the engine's history by the curves setting (`Engine.build`), from sizes_profile_tests.rs.
#
# Covers js_placer/engine_walk.mojo (`walk_jobs`), sizes_profile_bound.mojo (the classes a job names) and engine.mojo (`Engine.build`); the port of the two tests of crates/js-sched-placer/src/sizes_profile_use_tests.rs that walk jobs through an engine. The farm-day test of that file is in test_sizes_profile_use.mojo.
#
# Differences from Rust:
#
#   - `walked` answers a `Walked` (the engine, the tables and the queued jobs' keys), which is a tuple in Rust.
#   - `engine.sizes.profiles` is the engine's `Optional[Profiles]`; `bound_below_every_class` sets the bound of its classes to one byte.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import JobRecord
from js_placer import Curves
from js_placer.sizes_base import key_of
from js_placer.curves import CurveSettings
from js_placer.engine import Engine, Settings
from js_placer.engine_hosts import heard, host_up
from js_placer.engine_walk import walk_jobs
from js_placer.room import OpenHost
from js_placer.testing import Tables, at, host
from js_placer.testing_curves import burst_at, queued_of, teach
from js_placer.testing_engine import capped_shape
from js_sched.ordered import OrderedMap
from js_sizing import Key
from js_types import HostId
from js_types.sched.usage import NodeLoad


struct Walked(Movable):
    """What `walked` answers: the engine, the tables and the queued jobs' keys."""

    var engine: Engine
    var tables: Tables
    var queued: List[Key]

    def __init__(out self, var engine: Engine, var tables: Tables, var queued: List[Key]):
        self.engine = engine^
        self.tables = tables^
        self.queued = queued^


def walked(classes: List[String], named: List[String]) raises -> Walked:
    """An engine under `--placement-curves on` over one host, taught each of `classes` 24 runs, and a job of each of `named` queued and walked once: the placer has seen, when the walk ends, the classes of the queued jobs."""
    var tables = Tables()
    var settings = Settings()
    settings.curves = Curves.On
    var engine = Engine.build(settings^, at(0)).with_curve_settings(CurveSettings())
    host_up(engine, host("m"), capped_shape(88_000, UInt64(256) << 30), at(0))
    for class_ in classes:
        teach(engine.sizes, tables, class_, 24, burst_at(20, 352, 140))
    var jobs = List[JobRecord]()
    var keys = List[Key]()
    for class_ in named:
        var job = queued_of(tables, "waiting-" + class_, class_)
        keys.append(key_of(job))
        jobs.append(job^)
    heard(engine, host("m"), Optional[NodeLoad](), at(5_000_000))
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("m"), OpenHost())
    _ = walk_jobs(engine, jobs, open, at(5_000_000))
    return Walked(engine^, tables^, keys^)


def bound_below_every_class(mut engine: Engine):
    """Sets the bound of the engine's profiles to one byte, so that any class held is over it."""
    engine.sizes.profiles.value().classes.set_bound(1)


def _names(*names: String) -> List[String]:
    var out = List[String]()
    for name in names:
        out.append(name)
    return out^


# Behaviour: the profiles of a class a queued job names are kept when another class is taught
# a run and the bound is passed, while a class no job names goes: the classes `queued` and
# `idle` are taught, a job of `queued` is queued and walked, the bound is set below any one
# class, and a run of the class `other` is taught. Catches an eviction that drops the class of a
# queued job because its last run ended earliest.
def test_the_class_a_queued_job_names_keeps_its_profiles_when_the_bound_is_passed() raises:
    var run = walked(_names("queued", "idle"), _names("queued"))
    bound_below_every_class(run.engine)
    teach(run.engine.sizes, run.tables, "other", 1, burst_at(20, 352, 140))
    var idle = key_of(queued_of(run.tables, "unused", "idle"))
    ref profiles = run.engine.sizes.profiles.value()
    var class_ = profiles.classes.get(run.queued[0])
    assert_true(Bool(class_), "the class a queued job names keeps its profiles")
    assert_true(class_.value().cpu.runs() > 0)
    assert_true(not Bool(profiles.classes.get(idle)), "no job names idle")


# Behaviour: when every class held has a job queued, none is let go, whatever the bound: the
# classes `a`, `b` and `c` each have a job queued and walked, `a` and `b` are taught, the bound
# is set below any one class, and a run of `c` is taught. All three keep their profiles. Catches
# an eviction that empties the profiles of classes the farm is waiting to run.
def test_when_every_class_has_a_job_queued_none_is_let_go_below_the_smallest_bound() raises:
    var run = walked(_names("a", "b"), _names("a", "b", "c"))
    bound_below_every_class(run.engine)
    teach(run.engine.sizes, run.tables, "c", 1, burst_at(20, 352, 140))
    ref profiles = run.engine.sizes.profiles.value()
    var names = _names("a", "b", "c")
    for i in range(3):
        var class_ = profiles.classes.get(run.queued[i])
        assert_true(Bool(class_) and class_.value().cpu.runs() > 0, names[i])


# Behaviour: the engine keeps profiles only for the setting that asks for them (shadow and on).
# Catches a setting that never reaches the history.
def test_the_engine_builds_its_history_with_the_curves_setting() raises:
    var modes = List[Curves]()
    modes.append(Curves.Off)
    modes.append(Curves.Shadow)
    modes.append(Curves.On)
    var kept = [False, True, True]
    for i in range(3):
        var settings = Settings()
        settings.curves = modes[i]
        var engine = Engine.build(settings^, at(0))
        assert_equal(Bool(engine.sizes.profiles), kept[i], "mode " + String(i))


def main() raises:
    test_the_engine_builds_its_history_with_the_curves_setting()
    test_the_class_a_queued_job_names_keeps_its_profiles_when_the_bound_is_passed()
    test_when_every_class_has_a_job_queued_none_is_let_go_below_the_smallest_bound()
    print("test_sizes_profile_walk: PASS")
