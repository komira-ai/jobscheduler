# =============================================================================
# test_poller_lane.mojo: the pass on the Pass lane.
#
# Tests of `PassWork` and `place_on_lane` (js_server.poller), the part of
# crates/js-lease-server/src/poller.rs that runs the pass one at a time (Rust:
# `Agents::placing`, a mutex held from the host read to the last taint; here the
# Pass lane's one thread): the pass runs on the lane, the taints it returns are
# kept after it, outside the lane, and a pass that finds the lane's queue full
# is put back as a poke. Nothing here reads real time: the lane's waits end
# when the work ran.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from async_rt.runtime.fixed_lane import FixedLane
from async_rt.runtime.wake_primitives import cpu_pause
from clock import MonotonicClock
from js_server.lanes import PASS_LANE
from js_server.poller import PassWork, Poller, place_on_lane, run
from js_server.testing_poller import FakePlacing
from js_types import HostId, JobId


def test_a_pass_on_the_lane_places_the_queued_job_and_keeps_its_taints() raises:
    var lane = FixedLane[PassWork[FakePlacing]](PASS_LANE, 1, 2)
    assert_equal(lane.thread_count(), 1)
    var agents = FakePlacing()
    var poller = Poller()
    agents.host_came()
    agents.queue("job-a")
    agents.taint_next(HostId.new("host-a"), JobId.parse("job-a"))
    assert_true(place_on_lane(lane, poller, agents, MonotonicClock()))
    assert_equal(agents.state_of("job-a"), "placed")
    assert_equal(agents.passes(), 1)
    assert_equal(agents.keeps(), 1)
    var kept = agents.kept()
    assert_equal(len(kept), 1)
    assert_equal(kept[0].host.as_str(), "host-a")


def test_a_pass_on_the_lane_answers_the_pass_put_off_before_it() raises:
    var lane = FixedLane[PassWork[FakePlacing]](PASS_LANE, 1, 2)
    var agents = FakePlacing()
    var poller = Poller()
    agents.queue("job-a")
    assert_false(Bool(run(poller, agents)))
    poller.poke_after_beat()
    # The first pass began now: a heartbeat's poke after it is put off.
    assert_true(poller.take_poke())
    assert_true(Bool(run(poller, agents)))
    assert_true(poller.is_owed())
    assert_true(place_on_lane(lane, poller, agents, MonotonicClock()))
    assert_false(poller.is_owed())


def test_a_pass_that_finds_the_lane_full_is_put_back_as_a_poke() raises:
    var lane = FixedLane[PassWork[FakePlacing]](PASS_LANE, 1, 2)
    var agents = FakePlacing()
    var poller = Poller()
    agents.host_came()
    agents.queue("job-a")
    agents.hold()
    # The lane's thread holds one pass and its queue two: fill it.
    var first = lane.submit(PassWork[FakePlacing](poller, agents), UInt64.MAX)
    assert_true(first.accepted())
    # The queue is full only once the lane's thread has taken the first pass
    # and is held in it.
    while agents.entered() < 1:
        cpu_pause()
    var refused = False
    var queued = 0
    while not refused and queued < 8:
        var sent = lane.submit(PassWork[FakePlacing](poller, agents), UInt64.MAX)
        if sent.accepted():
            queued += 1
        else:
            refused = True
    assert_true(refused)
    assert_false(poller.take_poke())
    assert_false(place_on_lane(lane, poller, agents, MonotonicClock()))
    assert_true(poller.take_poke())
    assert_equal(agents.state_of("job-a"), "queued")
    agents.release()
    # Once the lane has begun every pass it held, its queue has room again.
    while agents.entered() < 1 + queued:
        cpu_pause()
    assert_true(place_on_lane(lane, poller, agents, MonotonicClock()))
    assert_equal(agents.state_of("job-a"), "placed")


def main() raises:
    test_a_pass_on_the_lane_places_the_queued_job_and_keeps_its_taints()
    test_a_pass_on_the_lane_answers_the_pass_put_off_before_it()
    test_a_pass_that_finds_the_lane_full_is_put_back_as_a_poke()
    print("test_poller_lane: PASS")
