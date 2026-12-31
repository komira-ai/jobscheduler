# =============================================================================
# test_curve_reserve.mojo: the start a waiting job holds a host for and the end
# it is told to have, read to the millisecond from the sums and curves the fit
# test reads (`jobs_backfill`). The rig is that of the backfill scene: hosts of
# 88 cores busy with jobs of `fill` (4 cores for 40 s) and, for the start past
# 128 s, with jobs of `ward` (4 cores for 200 s), and a `compile` (22 cores for 60
# s) that fits no host now. Every pass is at a farm time the test sets, half a
# second after `NOW_MS`, so that no start or end is a whole second.
#
# The port of crates/js-sched-placer/src/curve_reserve_tests.rs: the four tests
# a_waiting_jobs_start_is_the_first_moment_the_fit_test_accepts_it_to_the_millisecond,
# a_reservation_is_told_beyond_128_seconds_to_the_millisecond,
# a_job_ends_where_the_later_of_its_cpu_and_memory_curves_ends_whatever_their_length and
# a_job_behind_one_that_holds_searches_no_host_for_its_start.
#
# Differences from the Rust tests: the starts a scene tells are a list of host
# and start, compared as text; the end of a job is the pair of its end and the
# ends of its two curves.
# =============================================================================

from js_jobs import JobId, JobRecord, NewJob
from js_jobs import ClientName
from js_placer.engine_curve import shaped
from js_placer.engine_curve_walk import begin_curve_walk
from js_placer.job_walk import job_end, reservation
from js_placer.sizes_base import bounds_of
from js_placer.sizes_class import Curves
from js_placer.sizes_mean_on import set_bounds
from js_placer.testing import at, host
from js_placer.testing_curve_room import MIB, NOW_MS, assert_texts, busy_until, mode, names_of, spec_of_class, teach_ends
from js_placer.testing_curve_scene import Fill, Scene, measured
from js_placer.testing_curves import queued_of, teach
from js_placer.walker import walker as walker_of
from js_sched.ordered import OrderedMap
from js_types import HostId
from js_placer.room import OpenHost
from std.testing import assert_equal, assert_false, assert_true

comptime WALK_MS: UInt64 = NOW_MS + 500
"""The farm time of the walks, in milliseconds: not a whole second after `NOW_MS`."""


def _fills(on: String, count: Int, age_s: UInt64) -> List[Fill]:
    var out = List[Fill]()
    out.append(Fill(on, count, age_s))
    return out^


def _starts(mut scene: Scene, mut queue: List[JobRecord]) raises -> List[String]:
    # What `scene` holds for the first job of `queue`, which waits when walked at `WALK_MS`, on each of its hosts alone: the start the walk
    # tells for it there, in milliseconds from then, as `host=start`.
    var walked = scene.pass_(queue, WALK_MS, Optional[OrderedMap[HostId, OpenHost]]())
    assert_equal(len(walked.placed), 0)
    assert_equal(len(walked.waiting), 1)
    var now = at(WALK_MS)
    var record = queue[0].copy()
    var held = shaped(scene.engine, walker_of(record, now, scene.engine.sizes.log).value(), record, now)
    var out = List[String]()
    for on in scene.names:
        var hosts = List[HostId]()
        hosts.append(host(on))
        for entry in reservation(scene.engine, held, hosts, False):
            out.append(String(entry[0].as_str()) + "=" + String(entry[1]))
    return out^


def _placed_at(on_count: Int, class_: String, age_s: UInt64, count: Int, offset_ms: UInt64) raises -> Bool:
    # Whether the compile of a scene of one host `a` holding `count` jobs of `class_` started `age_s` seconds ago, passed at `offset_ms`
    # after `WALK_MS`, is placed on it.
    var scene = Scene(mode(Curves.On), _fills("a", 0, 0))
    scene.hold("a", class_, count, age_s)
    var queue = scene.queue("compile", 1, "compile")
    var walked = scene.pass_(queue, WALK_MS + offset_ms, Optional[OrderedMap[HostId, OpenHost]]())
    var placed = walked.placed_text()
    return len(placed) == 1 and placed[0] == "compile-00@a"


# Behaviour: the start a waiting job holds a host for is the first moment the fit test accepts it, to the millisecond: 19 jobs of `fill`
# (76 000 m of the 88 000) of 30 s, 20 s and 39 s of their 40 s leave room for a compile of 22 000 m from 9.5 s, 19.5 s and 0.5 s after a
# walk half a second into a second, and a pass at that moment places the compile on the host while a pass a millisecond before does not.
# On the three hosts of the measured shape, which free 10 s, 20 s and 30 s after `NOW_MS`, the starts are 9.5 s, 19.5 s and 29.5 s, and
# the walk holds the first host at the first. Catches a start rounded to a slot, one that is not the first moment the fit test accepts, and
# a start read from other curves than the fit's.
def test_a_waiting_jobs_start_is_the_first_moment_the_fit_test_accepts_it_to_the_millisecond() raises:
    _start_of_fills(30, 9_500)
    _start_of_fills(20, 19_500)
    _start_of_fills(39, 500)
    var scene = Scene(mode(Curves.On), measured())
    var queue = scene.queue("compile", 1, "compile")
    var told = _starts(scene, queue)
    assert_texts(told, names_of("a=9500", "b=19500", "c=29500"))
    var hosts = List[HostId]()
    for on in scene.names:
        hosts.append(host(on))
    var now = at(WALK_MS)
    var record = queue[0].copy()
    var held = shaped(scene.engine, walker_of(record, now, scene.engine.sizes.log).value(), record, now)
    var holds = reservation(scene.engine, held, hosts, False)
    assert_equal(len(holds), 1)
    assert_equal(String(holds[0][0].as_str()), "a")
    assert_equal(holds[0][1], UInt64(9_500))


def _start_of_fills(age_s: UInt64, start: UInt64) raises:
    var label = "fills " + String(age_s) + " s old"
    var scene = Scene(mode(Curves.On), _fills("a", 19, age_s))
    var queue = scene.queue("compile", 1, "compile")
    assert_texts(_starts(scene, queue), names_of("a=" + String(start)), label)
    assert_false(_placed_at(0, "fill", age_s, 19, start - 1), label + ", 1 ms before " + String(start) + " ms")
    assert_true(_placed_at(0, "fill", age_s, 19, start), label + ", at " + String(start) + " ms")


# Behaviour: a start is not held to 128 s: a host whose 22 cores of 4 are held by jobs of `ward`, 20 s into their 200 s, leaves a compile no
# room for 179.5 s after a walk half a second into a second, when they end, and it holds the host at that start; a pass at that moment
# places it and one a millisecond before does not. Catches a start capped at the end of a horizon of 128 s, where the curves say the job
# fits from no earlier start.
def test_a_reservation_is_told_beyond_128_seconds_to_the_millisecond() raises:
    var scene = Scene(mode(Curves.On), _fills("a", 0, 0))
    scene.hold("a", "ward", 22, 20)
    var queue = scene.queue("compile", 1, "compile")
    assert_texts(_starts(scene, queue), names_of("a=179500"))
    assert_false(_placed_at(0, "ward", 20, 22, 179_499))
    assert_true(_placed_at(0, "ward", 20, 22, 179_500))


@fieldwise_init
struct _Ended(Movable):
    # The end the walk tells of a job, and the ends of its CPU and memory curves.
    var end: Optional[UInt64]
    var cpu_ends: UInt64
    var memory_ends: UInt64


def _ended(mut scene: Scene, record: JobRecord) raises -> _Ended:
    # The end the walk tells of `record` at `NOW_MS`, with the ends of its CPU and memory curves.
    var now = at(NOW_MS)
    var held = shaped(scene.engine, walker_of(record, now, scene.engine.sizes.log).value(), record, now)
    var cpu = held.cpu_term().end_ms()
    var memory = held.memory.end_ms()
    return _Ended(job_end(scene.engine, held, now), cpu, memory)


def _begin(mut scene: Scene, queued: List[JobRecord]) raises:
    # Begins a walk at `NOW_MS` of `queued` over the hosts of `scene`, as a pass does before it reads the ends of its jobs.
    var hosts = List[HostId]()
    for on in scene.names:
        hosts.append(host(on))
    begin_curve_walk(scene.engine, hosts, queued, at(NOW_MS))
    set_bounds(scene.engine.sizes, bounds_of(scene.engine.capacities()))


def _assert_end(found: _Ended, end: UInt64, cpu: UInt64, memory: UInt64, label: String) raises:
    assert_true(Bool(found.end), label + ": an end")
    assert_equal(found.end.value(), end, label)
    assert_equal(found.cpu_ends, cpu, label)
    assert_equal(found.memory_ends, memory, label)


# Behaviour: a job ends where the later of its CPU curve and its memory curve ends, however long the runs of its class were, and where the
# walk reads its fit: a job of `pin` and one of `slow` (both curves end together) at 6 s and 30 s; one whose runs lasted 300 s and whose CPU
# curve ends at 300 s and memory at 200 s, ends at 300 s, and one whose memory ends at 300 s and CPU at 200 s, at 300 s too (each end is
# that of the curve the fit tests, 4 s a point). A job whose class has a CPU curve and no memory run, one of a class that has no run, and
# one that names its CPU have none, and under `--placement-curves off` no job has. Catches an end read from a curve other than the one the
# fit reads, one that stops at 128 s, and a job told an end by one of its two curves alone.
def test_a_job_ends_where_the_later_of_its_cpu_and_memory_curves_ends_whatever_their_length() raises:
    var scene = Scene(mode(Curves.On), _fills("a", 0, 0))
    teach_ends(scene.engine.sizes, scene.tables, "cpulast", 24, 300, 300, 200)
    teach_ends(scene.engine.sizes, scene.tables, "memlast", 24, 300, 200, 300)
    var classes = names_of("pin", "slow", "cpulast", "memlast", "compile", "unheard")
    var queued = List[JobRecord]()
    for class_ in classes:
        queued.append(queued_of(scene.tables, class_ + "-job", class_))
    var new = NewJob(
        id=Optional[JobId](JobId.parse("named-00")),
        spec=spec_of_class("named", 22_000, 1 << 30),
        priority=0,
        client=Optional[ClientName](),
    )
    var named = scene.tables.jobs.insert_queued(new).record.copy()
    var walked = queued.copy()
    walked.append(named.copy())
    _begin(scene, walked)
    _assert_end(_ended(scene, queued[0]), 6_000, 6_000, 6_000, "pin")
    _assert_end(_ended(scene, queued[1]), 30_000, 30_000, 30_000, "slow")
    _assert_end(_ended(scene, queued[2]), 300_000, 300_000, 200_000, "cpulast")
    _assert_end(_ended(scene, queued[3]), 300_000, 200_000, 300_000, "memlast")
    assert_false(Bool(_ended(scene, queued[4]).end), "a CPU curve and no memory run")
    assert_false(Bool(_ended(scene, queued[5]).end), "no run at all")
    assert_false(Bool(_ended(scene, named).end), "it names its CPU")

    var off = Scene(mode(Curves.Off), _fills("a", 0, 0))
    var pin = queued_of(off.tables, "pin-job", "pin")
    var only = List[JobRecord]()
    only.append(pin.copy())
    _begin(off, only)
    assert_false(Bool(_ended(off, pin).end), "no curves")


# Behaviour: a job that waits behind one that holds a curve host holds none itself, and no host is searched for its start: over the three
# hosts of the measured shape, a compile that fits no host now searches the three and holds `a`, and each large job behind it, of a class of
# its own so that none waits as the size of another, searches none and holds none, whether 1 or 30 wait behind it. Catches a walk that
# searches the hosts' sums for each job that waits and then drops what it found, and one that holds a second host for a job behind the
# first.
def test_a_job_behind_one_that_holds_searches_no_host_for_its_start() raises:
    _behind(1)
    _behind(30)


def _behind(behind: Int) raises:
    var label = String(behind)
    var scene = Scene(mode(Curves.On), measured())
    var queue = scene.queue("compile", 1, "compile")
    for n in range(behind):
        var class_ = "large-" + ("0" if n < 10 else "") + String(n)
        # Each class runs one point (2 s) longer than the one before: no two are the same size.
        teach(scene.engine.sizes, scene.tables, class_, 2, busy_until(60, 352, 142 + 2 * n))
        queue.append(queued_of(scene.tables, "behind-" + ("0" if n < 10 else "") + String(n), class_))
    var walked = scene.pass_(queue, NOW_MS, Optional[OrderedMap[HostId, OpenHost]]())
    assert_equal(len(walked.placed), 0, label)
    assert_equal(len(walked.waiting), behind + 1, label)
    var held = scene.engine.book.held.copy()
    assert_equal(len(held), 1, label)
    assert_true(held.key_at(0) == host("a"), label)
    assert_equal(scene.engine.start_searches, UInt64(3), label)


def main() raises:
    test_a_waiting_jobs_start_is_the_first_moment_the_fit_test_accepts_it_to_the_millisecond()
    test_a_reservation_is_told_beyond_128_seconds_to_the_millisecond()
    test_a_job_ends_where_the_later_of_its_cpu_and_memory_curves_ends_whatever_their_length()
    test_a_job_behind_one_that_holds_searches_no_host_for_its_start()
    print("test_curve_reserve: PASS")
