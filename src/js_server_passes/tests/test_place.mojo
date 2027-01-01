# =============================================================================
# test_place.mojo: the server's pass over the queued jobs (`place.mojo`): what
# a pass places and tells of itself, the pass the poller runs for a poke, a
# server that drains, the taint put on a host that takes a host job, and the
# job a submit records told to the placer.
#
# Tests of the public items of place.mojo that the port of sched/jobs_tests.rs
# does not reach by name (the Rust tests of it are in test_jobs_place*.mojo).
#
# Catches: a pass that places nothing or tells the wrong counts, a poked pass
# that walks again when nothing changed, a draining server that still places, a
# host job whose host takes no taint or takes it twice, and a recorded job the
# placer is told of that its next pass does not place.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import HOST_JOB_TAINT, JobId, JobState, NewJob
from js_server_passes.place import (
    PassJobs,
    PlacementPass,
    Tainted,
    note_inserted,
    pass_over_queue,
    place_jobs,
    place_jobs_if_changed,
    whole_rules,
)
from js_server_passes.testing import spec
from js_server_passes.testing_engine import Rig
from js_server_passes.testing_place import host, queue, served, state
from js_types import HostId, HostState
from js_whole import WholeNodeConfig


def test_a_pass_places_the_queued_jobs_and_tells_how_many_it_examined() raises:
    var r = served()
    _ = queue(r.jobs[], "job-a", 2, 0)
    _ = queue(r.jobs[], "job-b", 2, 0)
    assert_equal(r.agents.last_pass.examined, 0)
    var placed = place_jobs(r.agents)
    assert_equal(len(placed), 0)
    assert_true(state(r.jobs[], "job-a") == JobState.Placed)
    assert_true(state(r.jobs[], "job-b") == JobState.Placed)
    assert_true(r.agents.last_pass == PassJobs(2, 2))
    _ = pass_over_queue(r.agents, PlacementPass.Always)
    assert_true(r.agents.last_pass == PassJobs(0, 0))


def test_a_poked_pass_with_nothing_changed_walks_nothing() raises:
    var r = served()
    _ = queue(r.jobs[], "job-a", 2, 0)
    _ = place_jobs_if_changed(r.agents)
    assert_true(state(r.jobs[], "job-a") == JobState.Placed)
    assert_equal(r.agents.last_pass.placed, 1)
    _ = place_jobs_if_changed(r.agents)
    assert_true(r.agents.last_pass == PassJobs(0, 0))


def test_a_draining_server_places_nothing() raises:
    var r = served()
    _ = queue(r.jobs[], "job-a", 2, 0)
    r.agents.begin_drain()
    assert_equal(len(place_jobs(r.agents)), 0)
    assert_equal(len(place_jobs_if_changed(r.agents)), 0)
    assert_true(state(r.jobs[], "job-a") == JobState.Queued)
    assert_true(r.agents.last_pass == PassJobs(0, 0))


def test_a_placement_pass_is_written_by_its_name() raises:
    assert_equal(String(PlacementPass.Always), "always")
    assert_equal(String(PlacementPass.IfChanged), "if_changed")
    assert_true(PlacementPass.Always != PlacementPass.IfChanged)


def test_a_host_job_taints_its_host_once_and_the_pass_returns_it() raises:
    var r = served()
    var starts = Tainted(r.registry(), List[Tuple[HostId, JobId]]())
    var job = JobId.parse("job-h")
    starts.tainted(host("h1"), job)
    starts.tainted(host("h1"), JobId.parse("job-h2"))
    var tainted = starts.hosts()
    assert_equal(len(tainted), 1)
    assert_true(tainted[0][0] == host("h1"))
    assert_true(tainted[0][1] == job)
    var views = r.registry().hosts()
    assert_equal(len(views), 1)
    assert_true(views[0].state == HostState.Live)
    assert_equal(views[0].taint.value().reason, HOST_JOB_TAINT)


def test_the_whole_rules_of_a_pool_with_none_are_a_dedicated_pool_of_one_host() raises:
    var r = served()
    assert_true(whole_rules(r.agents) == WholeNodeConfig.dedicated(Optional[UInt64](UInt64(1))))


def test_a_job_a_submit_recorded_is_placed_by_the_next_pass() raises:
    var r = served()
    # A pass that reads the tables and writes nothing: no job is queued.
    _ = place_jobs_if_changed(r.agents)
    var inserted = r.jobs[].insert_queued(
        NewJob(id=Optional[JobId](JobId.parse("job-b")), spec=spec(None), priority=0, client=None)
    )
    assert_true(note_inserted(r.agents, inserted))
    _ = place_jobs_if_changed(r.agents)
    assert_true(state(r.jobs[], "job-b") == JobState.Placed)


def main() raises:
    test_a_pass_places_the_queued_jobs_and_tells_how_many_it_examined()
    test_a_poked_pass_with_nothing_changed_walks_nothing()
    test_a_draining_server_places_nothing()
    test_a_placement_pass_is_written_by_its_name()
    test_a_host_job_taints_its_host_once_and_the_pass_returns_it()
    test_the_whole_rules_of_a_pool_with_none_are_a_dedicated_pool_of_one_host()
    test_a_job_a_submit_recorded_is_placed_by_the_next_pass()
    print("test_place: PASS")
