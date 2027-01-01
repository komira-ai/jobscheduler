# =============================================================================
# test_curve_held.mojo: a job behind the one a host is held for, on that host
# (`jobs_backfill`): the held job's CPU curve is in the host's sum from the start
# it holds, and a job behind it takes the host when it fits that sum, whatever
# the walk can tell of its end, the held start told or 0; and a walk resumed from
# where the last one ended holds the host again from the start its own sums tell.
#
# Host `a`, of 88 cores, runs jobs of `fill` (4000 m each) that end 10 s from now
# (10.5 s in the resumed walk's test); the job at the front of the queue, of
# `huge`, uses 60 cores for 60 s, so it fits `a` only once they have ended, and
# holds it from then. Beside the classes the scene teaches, these are taught 24
# runs each:
#   - `huge` uses 60 cores for 60 s, with no memory run;
#   - `brief` uses a core for 6 s, with no memory run, so the walk cannot tell
#     its end;
#   - `spike` uses a core for 8 s and 50 cores for the 2 s after, and 64 MiB for
#     its 10 s, so the walk can tell its end (10 s).
#
# The port of crates/js-sched-placer/src/curve_held_tests.rs: the five tests
# a_job_whose_end_the_walk_cannot_tell_takes_the_held_host_when_it_fits_beside_the_held_job,
# a_job_whose_curve_meets_the_held_jobs_over_the_cores_is_refused_on_the_held_host,
# a_job_that_ends_before_the_held_start_takes_the_held_host_its_end_told_or_not,
# a_job_held_at_start_0_takes_behind_it_what_fits_the_sum_with_its_term_from_0 and
# a_resumed_walk_holds_the_host_again_from_the_start_its_own_sums_tell.
#
# Differences from the Rust tests: a placement is the text `job@host`; the
# refusal is a `Said`; the queue a resumed walk walks is a list the test extends.
# =============================================================================

from js_jobs import Capacity, JobRecord
from js_placer.engine_hosts import heard
from js_placer.engine_walk import walk_from
from js_placer.walk_end import WalkEnd
from js_placer.walker import Walker
from js_placer.sizes_class import Curves
from js_placer.testing import Tables, at, host
from js_placer.testing_curve_room import (
    GIB,
    NOW_MS,
    Said,
    aged,
    assert_said,
    assert_texts,
    busy_until,
    declaring,
    forwarding,
    live,
    mode,
    names_of,
    of,
    port_held,
    said,
    spec_of_class,
    teach_shaped,
)
from js_placer.testing_curve_scene import CORES, FILL_MILLIS, Fill, Scene
from js_placer.testing_curves import queued_of, queued_spec, teach
from js_placer.engine_predict import take_refused
from js_sched.ordered import OrderedMap
from js_types import HostId
from js_placer.room import OpenHost
from js_types.sched.usage import NodeLoad
from std.testing import assert_equal, assert_true


def _fills(on: String, count: Int, age_s: UInt64) -> List[Fill]:
    var out = List[Fill]()
    out.append(Fill(on, count, age_s))
    return out^


def _spike() -> List[UInt16]:
    var points = List[UInt16]()
    for _ in range(4):
        points.append(16)
    points.append(800)
    return points^


def _scene() raises -> Scene:
    # Host `a` with ten jobs of `fill` (40 000 m) 30 s old, so they end 10 s from now, and `huge`, `brief` and `spike` taught.
    var scene = Scene(mode(Curves.On), _fills("a", 10, 30))
    teach(scene.engine.sizes, scene.tables, "huge", 24, busy_until(60, 960, 60))
    teach(scene.engine.sizes, scene.tables, "brief", 24, busy_until(6, 16, 6))
    teach_shaped(scene.engine.sizes, scene.tables, "spike", 24, _spike(), 64)
    return scene^


# Behaviour: a job behind the held one whose end the walk cannot tell takes the held host when it fits beside the held job: `huge`
# (60 000 m) fits `a` only once its 40 000 m of `fill` end, so it holds `a` from 10 s; a job of a class never taught is its cold 22 000 m
# for 62 s, which `a` holds beside the fills now (62 000 m) and beside `huge` from 10 s (82 000 m), so it is placed on `a`, and so is a
# job that named 4000 m, for its life, beside both (86 000 m from 10 s). Before, neither had an end the walk could tell, and a held host
# took only what ended by its start. Catches a held host closed to a job that fits the sum with the held job in it.
def test_a_job_whose_end_the_walk_cannot_tell_takes_the_held_host_when_it_fits_beside_the_held_job() raises:
    var scene = _scene()
    var queue = scene.queue("huge", 1, "huge")
    queue.append(queued_of(scene.tables, "fresh-00", "fresh"))
    queue.append(queued_spec(scene.tables, "named-00", spec_of_class("named", 4_000, GIB)))
    var walked = scene.pass_(queue, NOW_MS, Optional[OrderedMap[HostId, OpenHost]]())
    assert_texts(walked.placed_text(), names_of("fresh-00@a", "named-00@a"))
    assert_texts(walked.waiting_text(), names_of("huge-00"))


# Behaviour: a job behind the held one whose curve meets the held job's over the host's cores is refused there, with the held job counted
# where it starts: beside `huge`, held on `a` from 10 s, a job that named 30 000 m fits the fills now (70 000 m) and not `huge` (90 000 m),
# so it is refused as `cpu-curve` with 60 000 m counted at 10 s, 30 000 m new and the 88 000 m of the cores; a job that named 4000 m
# behind it is placed on `a` (64 000 m from 10 s). Catches a held host judged without the held job's curve, and one where the held job
# counts from now.
def test_a_job_whose_curve_meets_the_held_jobs_over_the_cores_is_refused_on_the_held_host() raises:
    var scene = _scene()
    var queue = scene.queue("huge", 1, "huge")
    queue.append(queued_spec(scene.tables, "named-00", spec_of_class("named-00", 30_000, GIB)))
    queue.append(queued_spec(scene.tables, "small-00", spec_of_class("small-00", 4_000, GIB)))
    _ = take_refused(scene.engine)
    var walked = scene.pass_(queue, NOW_MS, Optional[OrderedMap[HostId, OpenHost]]())
    assert_texts(walked.placed_text(), names_of("small-00@a"))
    assert_texts(walked.waiting_text(), names_of("huge-00", "named-00"))
    assert_said(said(scene.engine, "a"), Optional[Said](Said("named-00", 60_000, 30_000, CORES, 10_000, 0)))


# Behaviour: a job behind the held one that ends before the held start takes the held host, its end told or not: a job of `brief` (a core
# for 6 s, no memory run, so no end the walk can tell) and a job of `pin` (a core for 6 s, its end told) are both placed on `a`, held for
# `huge` from 10 s. Catches a fit with the held job in it that refuses what overlaps nothing of it.
def test_a_job_that_ends_before_the_held_start_takes_the_held_host_its_end_told_or_not() raises:
    var scene = _scene()
    var queue = scene.queue("huge", 1, "huge")
    queue.extend(scene.queue("brief", 1, "brief"))
    queue.extend(scene.queue("pin", 1, "pin"))
    var walked = scene.pass_(queue, NOW_MS, Optional[OrderedMap[HostId, OpenHost]]())
    assert_texts(walked.placed_text(), names_of("brief-00@a", "pin-00@a"))
    assert_texts(walked.waiting_text(), names_of("huge-00"))


comptime PORT: UInt16 = 9_000
"""The host port the job at the front of the queue declares in the test of a hold at start 0."""


# Behaviour: a job held at start 0 on a curve host takes behind it every job that fits the host's sum with the held job's curve in it from
# 0, and refuses the rest as `cpu-curve`: `a` runs five jobs of `fill` (20 000 m, ending 10 s from now) and a job that holds host port
# 9000, which the job of `huge` at the front of the queue, `port-huge-00`, declares, so it (60 000 m for 60 s), whose CPU fits `a` now
# (80 000 m), has no start the walk can tell there, and holds `a`, the one curve host it could run on, at start 0. A job that named
# 10 000 m behind it, which fits the fills alone (30 000 m) and fits `huge` from any start of 10 s or later (70 000 m), is refused as
# `cpu-curve` with 80 000 m counted at offset 0, 10 000 m new and the 88 000 m of the cores; a job that named 4000 m, whose end the walk
# cannot tell, is placed on `a` (84 000 m). Catches a hold at start 0 that closes the host to every job behind it, one that leaves the
# held job's curve out of the sum, and one that counts it from a later start.
def test_a_job_held_at_start_0_takes_behind_it_what_fits_the_sum_with_its_term_from_0() raises:
    var scene = Scene(mode(Curves.On), _fills("a", 5, 30))
    teach(scene.engine.sizes, scene.tables, "huge", 24, busy_until(60, 960, 60))
    port_held(scene.engine, "a", PORT)
    var model = queued_of(scene.tables, "huge-model", "huge")
    var huge = declaring(model.spec.copy(), PORT)
    var queue = List[JobRecord]()
    queue.append(queued_spec(scene.tables, "port-huge-00", huge^))
    queue.append(queued_spec(scene.tables, "named-00", spec_of_class("named-00", 10_000, GIB)))
    queue.append(queued_spec(scene.tables, "small-00", spec_of_class("small-00", 4_000, GIB)))
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("a"), forwarding(PORT, Optional[Capacity]()))
    _ = take_refused(scene.engine)
    var walked = scene.pass_(queue, NOW_MS, Optional[OrderedMap[HostId, OpenHost]](open^))
    assert_texts(walked.placed_text(), names_of("small-00@a"))
    assert_texts(walked.waiting_text(), names_of("port-huge-00", "named-00"))
    assert_said(said(scene.engine, "a"), Optional[Said](Said("named-00", 80_000, 10_000, CORES, 0, 0)))


def _half_second_scene() raises -> Scene:
    # Host `a` with eight jobs of `fill` (32 000 m) 29.5 s old, so they end 10.5 s after `NOW_MS`.
    var scene = Scene(mode(Curves.On), _fills("a", 0, 0))
    teach(scene.engine.sizes, scene.tables, "huge", 24, busy_until(60, 960, 60))
    teach_shaped(scene.engine.sizes, scene.tables, "spike", 24, _spike(), 64)
    var model = queued_of(scene.tables, "fill-model-a", "fill")
    for n in range(8):
        live(scene.engine, "a", "fill-a-0" + String(n), FILL_MILLIS, of(model), aged(29_500))
    return scene^


# Behaviour: a walk resumed 1 s after the last one holds the host again from the start its own sums tell, and judges the job behind
# beside the held job there: at `NOW_MS` `huge` holds `a` from 10.5 s, where the fills (32 000 m) end; 1 s later they end 9.5 s ahead, and
# `huge` starts there. A job of `spike` queued since, whose 50 000 m of its 9th and 10th seconds fit beside the fills (82 000 m) and
# beside `huge` from 10.5 s, does not fit beside `huge` from 9.5 s (110 000 m): the resumed walk refuses it as `cpu-curve`, 60 000 m
# counted at 9.5 s, as a walk of the whole queue at that time does, and places nothing. Before, the resumed walk kept the start of 10.5
# s, counted from the later walk, and placed it on `a`, its end (10 s) being by then. Catches a held start kept from an earlier walk's
# sums while the sums it is judged against are built again.
def test_a_resumed_walk_holds_the_host_again_from_the_start_its_own_sums_tell() raises:
    var later = NOW_MS + 1_000
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("a"), OpenHost())
    var whole = _half_second_scene()
    var queue = whole.queue("huge", 1, "huge")
    queue.extend(whole.queue("spike", 1, "spike"))
    _ = take_refused(whole.engine)
    var walked = whole.walk(queue, later, Optional[OrderedMap[HostId, OpenHost]](open.copy()))
    assert_equal(len(walked.placed), 0)
    assert_texts(walked.waiting_text(), names_of("huge-00", "spike-00"))
    var expected = Optional[Said](Said("spike-00", 60_000, 50_000, CORES, 9_500, 0))
    assert_said(said(whole.engine, "a"), expected.copy())

    var resumed = _half_second_scene()
    var resumed_queue = resumed.queue("huge", 1, "huge")
    heard(resumed.engine, host("a"), Optional[NodeLoad](), at(NOW_MS))
    var first = walk_from(resumed.engine, resumed_queue, 0, Optional[WalkEnd[Walker]](), open.copy(), at(NOW_MS), True)
    assert_equal(len(first[0]), 0)
    var end = first[2].copy()
    resumed_queue.extend(resumed.queue("spike", 1, "spike"))
    heard(resumed.engine, host("a"), Optional[NodeLoad](), at(later))
    _ = take_refused(resumed.engine)
    var second = walk_from(resumed.engine, resumed_queue, 1, Optional[WalkEnd[Walker]](end^), open.copy(), at(later), True)
    assert_equal(len(second[0]), 0)
    assert_equal(len(second[1]), 1)
    assert_equal(String(second[1][0].job.as_str()), "spike-00")
    assert_true(second[1][0].capable, "some host could run it")
    assert_said(said(resumed.engine, "a"), expected^)


def main() raises:
    test_a_job_whose_end_the_walk_cannot_tell_takes_the_held_host_when_it_fits_beside_the_held_job()
    test_a_job_whose_curve_meets_the_held_jobs_over_the_cores_is_refused_on_the_held_host()
    test_a_job_that_ends_before_the_held_start_takes_the_held_host_its_end_told_or_not()
    test_a_job_held_at_start_0_takes_behind_it_what_fits_the_sum_with_its_term_from_0()
    test_a_resumed_walk_holds_the_host_again_from_the_start_its_own_sums_tell()
    print("test_curve_held: PASS")
