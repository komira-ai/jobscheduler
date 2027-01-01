# =============================================================================
# test_jobs_place_more.mojo: the queued jobs placed by the engine: the jobs a
# pass does not place, the engine's own events, and the server's pass.
#
# The port of the last seven tests of crates/js-lease-server/src/sched/
# jobs_tests.rs: a_whole_host_job_or_one_no_host_could_describe_holds_back_no_one,
# the_engine_keeps_a_jobs_booking_through_its_own_events,
# a_pass_that_cannot_read_the_tables_places_nothing,
# the_server_places_queued_jobs_on_the_hosts_the_registry_opens,
# a_pass_whose_job_tables_cannot_be_read_places_nothing_and_the_next_one_does,
# a_failed_placement_commit_leaves_the_pass_going and
# a_job_with_layers_is_placed_only_on_a_host_that_reports_layered_rootfs. The
# first nine are in test_jobs_place.mojo.
#
# Differences from the Rust tests: the engine is read through the guard of the
# placer's engine (`placer.engine()`), which is let go with `release`; the
# server of `the_server_places...` is `testing_place.served`, a `Rig` whose
# store is `rig.store`; the reads of the hosts a pass makes are counted with
# `Interfere.take_reads`.
#
# Catches: a pass that places a whole-host job as a share or under no
# settings, that stops at a job it cannot describe, or that offers the room of a
# host held whole; a heartbeat that gives the allocations up, and a forgotten
# host taking its bookings with it; a failed read taken as an empty table; a
# pass that offers a host the registry would not, or that is not run at all; a
# failed read of the tables taken for an empty queue, or that ends placement
# for good; a failed commit that ends the pass; a layered job sent to a host
# that cannot make its root, and one that holds the jobs behind it back while
# it waits.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Booked, JobId, JobState, Needs
from clock import ManualClock
from js_placer.engine import Settings
from js_placer.engine_hosts import heard, host_gone
from js_placer.engine_jobs import job_failed
from js_placer.engine_whole import feed
from js_placer.map import worker
from js_placer.pass_sinks import NoStarts
from js_placer.placer import SchedPlacer
from js_placer.placer_passes import place_jobs
from js_sched.input import Event
from js_sched.scheduler.view import booked as sched_booked
from js_sched.scheduler.view import capacity as sched_capacity
from js_sched.scheduler.view import leases_on as sched_leases_on
from js_types import ExecMode, Resources, Shape, TextMap, Timestamp
from js_types.cordon import Asker
from js_types.sched import FarmTime
from js_wire import Layer

from js_server_passes.place import PlacerSeen
from js_server_passes.place import place_jobs as server_place_jobs
from js_server_passes.testing import placed, spec, tables
from js_server_passes.testing_engine import GIB
from js_server_passes.testing_place import (
    NoMetrics,
    clock,
    host,
    open,
    pass_of,
    placer_on,
    queue,
    queue_spec,
    served,
    sized,
    state,
)

comptime _TEN_MINUTES: UInt64 = 600 * 1_000_000_000


def _one(a: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    return out^


def _two(a: String, b: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    out.append(b)
    return out^


def _is(got: List[String], want: List[String]) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def _ids(placed: List[JobId]) -> List[String]:
    var out = List[String]()
    for id in placed:
        out.append(String(id))
    return out^


def test_a_whole_host_job_or_one_no_host_could_describe_holds_back_no_one() raises:
    var placer = placer_on(clock(), _two("host-a", "host-b"))
    var t = tables()
    var whole = spec(None)
    whole.needs = Needs.whole_host()
    _ = queue_spec(t.jobs, "job-1-whole", whole^, 9)
    var odd = sized(2)
    _ = odd.constraints.capabilities.insert("flavour", "x")
    _ = queue_spec(t.jobs, "job-2-odd", odd^, 8)
    var pinned = sized(2)
    pinned.constraints.arch = Optional[String]("x86_64")
    _ = queue_spec(t.jobs, "job-3-arch", pinned^, 7)
    _is(pass_of(placer, t.jobs, _one("host-a")), _one("job-3-arch"))
    assert_true(state(t.jobs, "job-1-whole") == JobState.Queued)
    assert_true(state(t.jobs, "job-2-odd") == JobState.Queued)

    _ = placed(t.jobs, "job-4-held", "host-b", spec(None), Booked.whole_host())
    _ = queue(t.jobs, "job-5", 2, 0)
    _is(pass_of(placer, t.jobs, _one("host-b")), List[String]())
    assert_true(state(t.jobs, "job-5") == JobState.Queued)


def test_the_engine_keeps_a_jobs_booking_through_its_own_events() raises:
    var placer = placer_on(clock(), _one("host-a"))
    var t = tables()
    _ = queue(t.jobs, "job-a", 10, 0)
    _is(pass_of(placer, t.jobs, _one("host-a")), _one("job-a"))
    var a = host("host-a")
    var w = worker(a)
    var now = placer.now()
    var `guard` = placer.engine()
    assert_equal(sched_booked(`guard`.cell[].engine.sched, w).value().memory_bytes, 10 * GIB)
    var later = FarmTime.from_millis(now.as_millis() + 5_000)
    heard(`guard`.cell[].engine, a, None, later)
    _ = feed(`guard`.cell[].engine, later, Event.Tick())
    var held = `guard`.cell[].engine.job_leases_on(a)
    assert_equal(len(held), 1)
    var on = sched_leases_on(`guard`.cell[].engine.sched, w)
    assert_equal(len(on), len(held))
    for i in range(len(held)):
        assert_true(on[i] == held[i])
    host_gone(`guard`.cell[].engine, a)
    assert_equal(sched_booked(`guard`.cell[].engine.sched, w).value().memory_bytes, 10 * GIB)
    job_failed(`guard`.cell[].engine, JobId.parse("job-a"))
    assert_equal(sched_booked(`guard`.cell[].engine.sched, w).value().memory_bytes, UInt64(0))
    host_gone(`guard`.cell[].engine, a)
    assert_false(Bool(sched_capacity(`guard`.cell[].engine.sched, w)))
    `guard`.release()


def test_a_pass_that_cannot_read_the_tables_places_nothing() raises:
    var placer = placer_on(clock(), _one("host-a"))
    var t = tables()
    _ = queue(t.jobs, "job-a", 2, 0)
    for reads in range(2):
        t.store[].fail_read_after(reads)
        var failed = False
        try:
            _ = place_jobs(placer, t.jobs, open(_one("host-a")), NoStarts(), NoMetrics())
        except:
            failed = True
        assert_true(failed, "the read after " + String(reads))
        assert_true(state(t.jobs, "job-a") == JobState.Queued)


def test_the_server_places_queued_jobs_on_the_hosts_the_registry_opens() raises:
    var r = served()
    _ = queue(r.jobs[], "job-a", 2, 0)
    _ = server_place_jobs(r.agents)
    var a = JobId.parse("job-a")
    assert_true(state(r.jobs[], "job-a") == JobState.Placed)
    assert_true(r.jobs[].get_allocation(a).value().host == host("h1"))

    _ = r.registry().cordon(host("h1"), _TEN_MINUTES, Asker.Unnamed())
    _ = queue(r.jobs[], "job-b", 2, 0)
    _ = server_place_jobs(r.agents)
    assert_true(state(r.jobs[], "job-b") == JobState.Queued)
    _ = r.registry().uncordon(host("h1"), None)
    r.store[].fail_read_after(0)
    _ = server_place_jobs(r.agents)
    assert_true(state(r.jobs[], "job-b") == JobState.Queued)
    var lines = r.agents.log.lines()
    assert_true(len(lines) >= 1)
    _ = server_place_jobs(r.agents)
    assert_true(state(r.jobs[], "job-b") == JobState.Placed)


def test_a_pass_whose_job_tables_cannot_be_read_places_nothing_and_the_next_one_does() raises:
    var r = served()
    _ = queue(r.jobs[], "job-a", 2, 0)
    # The pass reads the hosts first, as many reads as a read of them makes once
    # the rows were read whole; the read after those, of the job tables, fails.
    var now = Timestamp.from_millis(r.clock.now_ns() // 1_000_000)
    _ = r.agents.offerer.offered(r.jobs[], PlacerSeen(r.agents.placer), now, None)
    _ = r.store[].take_reads()
    now = Timestamp.from_millis(r.clock.now_ns() // 1_000_000)
    _ = r.agents.offerer.offered(r.jobs[], PlacerSeen(r.agents.placer), now, None)
    var hosts = len(r.store[].take_reads())
    r.store[].fail_read_after(hosts)
    _ = server_place_jobs(r.agents)
    assert_true(state(r.jobs[], "job-a") == JobState.Queued)
    _ = server_place_jobs(r.agents)
    assert_true(state(r.jobs[], "job-a") == JobState.Placed)


def test_a_failed_placement_commit_leaves_the_pass_going() raises:
    var r = served()
    _ = queue(r.jobs[], "job-a", 2, 0)
    _ = queue(r.jobs[], "job-b", 2, 0)
    r.store[].fail_next()
    _ = server_place_jobs(r.agents)
    assert_true(state(r.jobs[], "job-a") == JobState.Queued)
    assert_true(state(r.jobs[], "job-b") == JobState.Placed)


def _placer_with_one_layered_host() raises -> SchedPlacer[ManualClock]:
    """A placer whose engine was told of `host-a`, which reports
    `exec=container` and `layered-rootfs=true`, and of `host-b`, which reports
    `exec=container` only."""
    var placer = SchedPlacer[ManualClock](Settings(), clock())
    for name in _two("host-a", "host-b"):
        var caps = TextMap()
        _ = caps.insert("arch", "x86_64")
        _ = caps.insert("exec", "container")
        if name == "host-a":
            _ = caps.insert("layered-rootfs", "true")
        var resources = Resources.new(8000, 16 * GIB, 0, Optional[String]())
        placer.host_up(host(name), Shape.new(resources^, caps^))
    return placer^


def test_a_job_with_layers_is_placed_only_on_a_host_that_reports_layered_rootfs() raises:
    var placer = _placer_with_one_layered_host()
    var t = tables()
    var layered = sized(2)
    layered.layers.append(Layer.from_host_path("/srv/layer"))
    layered.constraints.exec = Optional[ExecMode](ExecMode.Container)
    _ = layered.constraints.capabilities.insert("layered-rootfs", "true")
    _ = queue_spec(t.jobs, "job-l", layered^, 5)
    _ = queue(t.jobs, "job-p", 2, 0)
    var only_b = place_jobs(placer, t.jobs, open(_one("host-b")), NoStarts(), NoMetrics())
    _is(_ids(only_b), _one("job-p"))
    assert_true(state(t.jobs, "job-l") == JobState.Queued)

    var both = place_jobs(placer, t.jobs, open(_two("host-a", "host-b")), NoStarts(), NoMetrics())
    _is(_ids(both), _one("job-l"))
    assert_true(t.jobs.get_allocation(JobId.parse("job-l")).value().host == host("host-a"))


def main() raises:
    test_a_whole_host_job_or_one_no_host_could_describe_holds_back_no_one()
    test_the_engine_keeps_a_jobs_booking_through_its_own_events()
    test_a_pass_that_cannot_read_the_tables_places_nothing()
    test_the_server_places_queued_jobs_on_the_hosts_the_registry_opens()
    test_a_pass_whose_job_tables_cannot_be_read_places_nothing_and_the_next_one_does()
    test_a_failed_placement_commit_leaves_the_pass_going()
    test_a_job_with_layers_is_placed_only_on_a_host_that_reports_layered_rootfs()
    print("test_jobs_place_more: PASS")
