# =============================================================================
# test_memory_backfill.mojo: a job placed behind a held job on a host whose memory
# the walk judges by its sum, when the job behind runs past every kept run of its
# own class. Host `a` books 12 GiB, a job of `compile` holds 10 GiB for 20 s and
# 1 GiB to its 60th second, a job of `short` 2 GiB for 20 s, and a job that has
# outlived every run of its class is charged its class's flat figure (2 GiB for
# `short`) for as long as it runs.
#
# The port of crates/js-sched-placer/src/memory_backfill_tests.rs. A compile runs
# on `a` from now. A second compile waits: it fits only once the first has dropped
# to 1 GiB, 20 s on, so the walk holds `a` for it from 20 s. A job of `short`
# behind it fits beside both, as its class's runs end by 20 s: it is placed on `a`.
# When that job runs on past 20 s, the held compile does not fit at its start: the
# backfilled job is charged its flat 2 GiB, and the two compiles' 1 GiB and 10 GiB
# with it are 13 GiB of 12. The compile waits until the first compile ends or the
# backfilled job does.
#
# Differences from Rust:
#
#   - The scene is a `_Scene` struct; `LastWalk` is built field by field.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import Booked, JobId, JobRecord
from js_placer.engine import Engine
from js_placer.engine_predict import last_walk
from js_placer.room import OpenHost
from js_placer.sizes_class import Curves
from js_placer.testing import Tables, host
from js_placer.testing_curves import queued_of
from js_placer.testing_memory import (
    MemoryRefusal,
    assert_refusal,
    charged,
    memory_refusal,
    naming,
    names_of,
    offer_a,
    open_of,
    placed_on,
    running,
    walk,
    world,
)
from js_placer.walk_notes import Backfilled, Hold, LastWalk
from js_sched.ordered import OrderedMap
from js_sizing import GIB
from js_types import HostId

comptime NOW_MS: UInt64 = 5_000_000
"""The farm time of the walks, in milliseconds."""
comptime ROOM: UInt64 = 12 * GIB
"""What host `a` books."""


struct _Scene(Movable):
    var engine: Engine
    var tables: Tables
    var open: OrderedMap[HostId, OpenHost]
    var booked: List[Tuple[String, Booked]]

    def __init__(out self, compile_age_ms: UInt64, short_age_ms: Optional[UInt64]) raises:
        # An engine over `a`, taught the rig's classes, its room holding it to `ROOM`, with a job of `compile` running there `compile_age_ms` old and, when `short_age_ms` says, the job of `short` placed behind the held compile, that old.
        var w = world(Curves.On, naming(names_of("a")), names_of("a"), 256 * GIB)
        self.open = open_of(offer_a(Optional[UInt64](ROOM)))
        self.booked = List[Tuple[String, Booked]]()
        var record = queued_of(w.tables, "compile_running", "compile")
        var first = running(
            w.engine, "a", "compile_running", Optional[JobRecord](record^), 10 * GIB, Optional[UInt64](compile_age_ms)
        )
        self.booked.append(Tuple[String, Booked](String("a"), first))
        if short_age_ms:
            var behind = queued_of(w.tables, "short_behind", "short")
            var second = running(
                w.engine, "a", "short_behind", Optional[JobRecord](behind^), 2 * GIB, Optional[UInt64](short_age_ms.value())
            )
            self.booked.append(Tuple[String, Booked](String("a"), second))
        self.tables = Tables()
        self.engine = w^.split(self.tables)


def _job(name: String) raises -> JobId:
    return JobId.parse(name)


def _held_for_compile(start_ms: UInt64) raises -> LastWalk:
    # The walk's notes holding `a` for `compile_held` from `start_ms`, backfilling nothing.
    var out = LastWalk()
    out.held.insert(host("a"), Hold(_job("compile_held"), start_ms))
    return out^


# Asserts the walk holds `a` for the compile that waits, from 20 s, and places the job of `short`
# behind it there, as its class's runs end by then: the walk's notes name the hold and the job
# placed behind it.
def test_a_short_job_is_placed_behind_a_compile_held_on_its_host_from_20_s() raises:
    var scene = _Scene(0, Optional[UInt64]())
    var held = queued_of(scene.tables, "compile_held", "compile")
    var behind = queued_of(scene.tables, "short_behind", "short")
    var queued = List[JobRecord]()
    queued.append(held^)
    queued.append(behind^)
    var decided = walk(scene.engine, queued, scene.open, scene.booked, NOW_MS)
    var names = placed_on(decided)
    assert_equal(len(names), 1)
    assert_equal(names[0], "short_behind@a")
    var expected = _held_for_compile(20_000)
    expected.backfilled.append(Backfilled(_job("short_behind"), host("a"), _job("compile_held")))
    assert_true(last_walk(scene.engine) == expected)
    var on_a = charged(scene.engine, "a")
    var short = _job("short_behind")
    assert_equal(on_a.job_at(short, 0).value(), 2 * GIB)
    assert_equal(on_a.job_at(short, 19_999).value(), 2 * GIB)
    assert_equal(on_a.job_at(short, 20_000).value(), UInt64(0))


# Asserts the held compile does not start at 20 s while the job placed behind it runs on, 25 s
# old, past every run of `short`: it is refused as `memory-curve` (3 GiB of the first compile and
# the job behind, its own 10 GiB, of 12) and held again from 35 s, when the first compile ends and
# the job behind's flat 2 GiB and its 10 GiB fit. This is the delay a job backfilled behind a held
# job gives it when it over-runs its class's runs, which the walk accepts; a change that kept the
# held compile's start would fail here.
def test_a_held_compile_waits_past_its_start_while_the_job_behind_it_outlives_its_classs_runs() raises:
    var scene = _Scene(25_000, Optional[UInt64](25_000))
    var queued = List[JobRecord]()
    queued.append(queued_of(scene.tables, "compile_held", "compile"))
    var decided = walk(scene.engine, queued, scene.open, scene.booked, NOW_MS)
    assert_equal(len(placed_on(decided)), 0)
    var refused = memory_refusal(scene.engine, "a")
    assert_refusal(refused, Optional[MemoryRefusal](MemoryRefusal("compile_held", 3 * GIB, 10 * GIB, ROOM, 0, 0)))
    var notes = last_walk(scene.engine)
    assert_true(notes == _held_for_compile(35_000))
    assert_equal(len(notes.backfilled), 0)


# Asserts the held compile is placed once the job behind it has ended, 40 s on, beside the first
# compile's 1 GiB.
def test_a_held_compile_is_placed_once_the_job_behind_it_ends() raises:
    var scene = _Scene(40_000, Optional[UInt64]())
    var queued = List[JobRecord]()
    queued.append(queued_of(scene.tables, "compile_held", "compile"))
    var decided = walk(scene.engine, queued, scene.open, scene.booked, NOW_MS)
    var names = placed_on(decided)
    assert_equal(len(names), 1)
    assert_equal(names[0], "compile_held@a")
    assert_true(last_walk(scene.engine) == LastWalk())


def main() raises:
    test_a_short_job_is_placed_behind_a_compile_held_on_its_host_from_20_s()
    test_a_held_compile_waits_past_its_start_while_the_job_behind_it_outlives_its_classs_runs()
    test_a_held_compile_is_placed_once_the_job_behind_it_ends()
    print("test_memory_backfill: PASS")
