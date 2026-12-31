# =============================================================================
# test_curve_oldest.mojo: whether the oldest queued job's CPU has room on the
# curve hosts (`OldestRoom`): hosts of 88 cores with three running jobs of
# 20 000 m with no class and a job of `early` a second old (a quarter core,
# bursting to 22 000 m from its 20th second). The oldest job is tested against
# each host's table as the walk built it, before the walk placed anything, as a
# placement is tested.
#
# The port of crates/js-sched-placer/src/curve_oldest_tests.rs: the three tests
# the_oldest_job_has_room_when_its_curve_fits_the_hosts_sum_and_not_by_the_flat_bookings,
# the_oldest_job_has_room_when_any_curve_hosts_table_fits_it and
# nothing_is_found_of_a_job_that_is_not_watched_queued_a_job_of_shares_or_under_on.
#
# Differences from the Rust tests: the room found is compared by its `fits` and
# the names of its hosts.
# =============================================================================

from js_jobs import JobId, JobRecord
from js_placer.curves import CurveSettings
from js_placer.engine import Engine
from js_placer.engine_curve import take_oldest_room, watch_oldest
from js_placer.engine_hosts import host_up
from js_placer.oldest import OldestRoom
from js_placer.sizes_class import Curves
from js_placer.testing import Tables, at, host
from js_placer.testing_curve_room import NOW_MS, bursts, jobs_of, mode, names_of, shape, walk
from js_placer.testing_curves import queued_of
from js_placer.testing_engine import whole
from std.testing import assert_equal, assert_false, assert_true


struct _Found(Movable):
    # The room found for the job of the walk, and the jobs the walk placed.
    var room: Optional[OldestRoom]
    var placed: Int

    def __init__(out self, var room: Optional[OldestRoom], placed: Int):
        self.room = room^
        self.placed = placed


def _found(mut engine: Engine, queued: JobRecord, watched: Optional[String], names: List[String]) raises -> _Found:
    # The room found for the job of the walk that tested `queued` over `names` at `NOW_MS`, with `watched` watched, and the jobs the walk placed.
    var job = Optional[JobId]()
    if watched:
        job = Optional[JobId](JobId.parse(watched.value()))
    watch_oldest(engine, job^)
    var done = walk(engine, jobs_of(queued), names, NOW_MS)
    return _Found(take_oldest_room(engine), len(done.placed))


def _names(room: OldestRoom) -> List[String]:
    var out = List[String]()
    for on in room.hosts:
        out.append(String(on.as_str()))
    return out^


def _assert_room(found: _Found, fits: Bool, hosts: List[String], placed: Int, label: String = "") raises:
    assert_true(Bool(found.room), label + ": a room")
    assert_equal(found.room.value().fits, fits, label)
    var names = _names(found.room.value())
    assert_equal(String(" ").join(names), String(" ").join(hosts), label)
    assert_equal(found.placed, placed, label)


# Behaviour: the room is the job's curve fitting a host's table, not the host's flat bookings: on a host booked 62 000 m flat of 88 000 m, a
# job of `early` that is flat 1000 m has room by the flat numbers, but its burst of 22 000 m at 20 s meets the running job's and the host's
# sum (82 000 m) does not fit it, so the walk finds none and places nothing; a job of `late`, whose burst comes at 60 s, fits. The room is
# taken once, and a walk of a job that is not the one watched finds none. Catches a room read from the flat bookings on a curve host, a job
# tested against the wrong host's table, and a room kept from an earlier walk.
def test_the_oldest_job_has_room_when_its_curve_fits_the_hosts_sum_and_not_by_the_flat_bookings() raises:
    var tables = Tables()
    var engine = bursts(tables, mode(Curves.On), CurveSettings(), names_of("a"))
    var early = queued_of(tables, "new-early", "early")
    var first = _found(engine, early, Optional[String]("new-early"), names_of("a"))
    _assert_room(first, False, names_of("a"), 0)
    assert_false(Bool(take_oldest_room(engine)), "taken once")

    var late = queued_of(tables, "new-late", "late")
    var second = _found(engine, late, Optional[String]("new-late"), names_of("a"))
    _assert_room(second, True, names_of("a"), 1)


# Behaviour: the job fits when any curve host's table has room: with a second host that has no jobs, the job of `early` that the first
# host's sum refuses fits the second's, and both are the hosts judged by their tables. Catches a room that needs every host, and one that
# stops at the first.
def test_the_oldest_job_has_room_when_any_curve_hosts_table_fits_it() raises:
    var tables = Tables()
    var engine = bursts(tables, mode(Curves.On), CurveSettings(), names_of("a"))
    host_up(engine, host("b"), shape(), at(0))
    var early = queued_of(tables, "new-early", "early")
    var found = _found(engine, early, Optional[String]("new-early"), names_of("a", "b"))
    assert_true(Bool(found.room), "a room")
    assert_equal(found.room.value().fits, True)
    assert_equal(String(" ").join(_names(found.room.value())), "a b")


# Behaviour: nothing is found of a job the walk does not test: a watch of no job, of a job that is not among those queued, and of a job of
# the whole host (which the walk queues apart) find no room; nor does a walk under `shadow`, which books nothing by curve, or `off`; and a
# room found is forgotten by watching again. Catches a room found for a job that was not the oldest, one found where no host is judged by
# its table, and a room that outlives its pass.
def test_nothing_is_found_of_a_job_that_is_not_watched_queued_a_job_of_shares_or_under_on() raises:
    var tables = Tables()
    var engine = bursts(tables, mode(Curves.On), CurveSettings(), names_of("a"), )
    var late = queued_of(tables, "new-late", "late")
    assert_false(Bool(_found(engine, late, Optional[String](), names_of("a")).room))
    assert_false(Bool(_found(engine, late, Optional[String]("other"), names_of("a")).room))
    var whole_job = whole(tables, "whole")
    assert_false(Bool(_found(engine, whole_job, Optional[String]("whole"), names_of("a")).room))
    var found = _found(engine, late, Optional[String]("new-late"), names_of("a"))
    assert_true(Bool(found.room), "a room")
    watch_oldest(engine, Optional[JobId](JobId.parse("new-late")))
    assert_false(Bool(take_oldest_room(engine)), "watching again forgets it")
    _nothing_under(Curves.Shadow)
    _nothing_under(Curves.Off)


def _nothing_under(curves: Curves) raises:
    var tables = Tables()
    var engine = bursts(tables, mode(curves), CurveSettings(), names_of("a"))
    var late = queued_of(tables, "new-late", "late")
    assert_false(Bool(_found(engine, late, Optional[String]("new-late"), names_of("a")).room), String(curves))


def main() raises:
    test_the_oldest_job_has_room_when_its_curve_fits_the_hosts_sum_and_not_by_the_flat_bookings()
    test_the_oldest_job_has_room_when_any_curve_hosts_table_fits_it()
    test_nothing_is_found_of_a_job_that_is_not_watched_queued_a_job_of_shares_or_under_on()
    print("test_curve_oldest: PASS")
