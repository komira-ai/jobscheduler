# =============================================================================
# test_pass_brake.mojo: the job pass over a store whose `node/` rows are gone.
#
# The port of the tests of crates/js-lease-server/src/job_pass_brake_tests.rs:
# `a_pass_over_a_store_without_its_node_rows_ends_no_job`,
# `rows_that_come_back_release_the_brake_for_the_host_still_absent` and
# `a_farm_of_one_host_is_never_held_and_of_two_only_both_are`.
#
# A server whose store lost its rows reads every host absent; the brake keeps
# the pass from ending the jobs of most hosts for it. The tests drive the
# server's own `job_pass`, reading the hosts from the rows, and read the brake
# counters the pass told and the error line it said.
#
# Differences from the Rust tests: the recorder's `absent_brakes()` pair is
# `PassMetrics.brake_passes()` and `brake_hosts()`; the `tracing` lines are the
# server's `LogSink`, whose lines begin with their level.
#
# Catches a pass over a store without its rows that ends the jobs of every host
# for it, one that is silent about it, one that counts it wrongly, a brake that
# does not release when rows come back, and a farm of one host or an even farm
# with one host absent held.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import AllocationStep, EndReason, JobId, JobState
from js_types import HostId

from js_server_passes.limits import JobLimits
from js_server_passes.testing_pass import SECOND, delete_row, grace_ns, never
from js_server_passes.testing_rig import PassRig


struct _Farm(Movable):
    """A rig with `count` hosts, each with a placed job of one attempt."""

    var rig: PassRig
    var hosts: List[HostId]
    var ids: List[JobId]

    def __init__(out self, var rig: PassRig):
        self.rig = rig^
        self.hosts = List[HostId]()
        self.ids = List[JobId]()


def _farm(count: Int) raises -> _Farm:
    var limits = JobLimits.default()
    limits.max_queue_wait_ns = never().max_queue_wait_ns
    limits.start_timeout_ns = never().start_timeout_ns
    var farm = _Farm(PassRig.clocked(limits))
    for at in range(count):
        var host = String("host-") + String(at)
        farm.rig.register(host, True)
        farm.ids.append(farm.rig.place_once(String("job-") + String(at), host))
        farm.hosts.append(HostId.new(host))
    return farm^


def _delete_rows(farm: _Farm, upto: Int) raises:
    for i in range(upto):
        delete_row(farm.rig, farm.hosts[i])


def _job_pass(farm: _Farm) raises:
    var seen = farm.rig.server.job_pass()
    assert_true(Bool(seen) and seen.value().did_run(), "the pass ran")


def _lost_of(farm: _Farm) raises -> List[JobId]:
    """The jobs lost for their host's absence; every other job is still placed,
    its allocation booked."""
    var lost = List[JobId]()
    for i in range(len(farm.ids)):
        var id = farm.ids[i].copy()
        var states = farm.rig.states(id)
        if states[0] == JobState.Lost and states[1] == AllocationStep.Freed:
            assert_true(
                farm.rig.allocation(id).end_reason.value() == EndReason.HostAbsent,
                "freed for the host's absence",
            )
            lost.append(id^)
        else:
            assert_true(states[0] == JobState.Placed, String(id.as_str()) + " is placed")
            assert_true(states[1] == AllocationStep.Booked, String(id.as_str()) + " is booked")
    return lost^


def _errors(farm: _Farm) -> List[String]:
    var errors = List[String]()
    var lines = farm.rig.server.log.lines()
    for i in range(len(lines)):
        if lines[i].startswith("ERROR"):
            errors.append(lines[i].copy())
    return errors^


def _same(got: List[JobId], want: List[JobId]) -> Bool:
    if len(got) != len(want):
        return False
    for i in range(len(got)):
        if got[i] != want[i]:
            return False
    return True


def test_a_pass_over_a_store_without_its_node_rows_ends_no_job() raises:
    """Every host's row deleted: the pass ends no job, counts the pass and sets
    the gauge to the four hosts it held, and says so once at error level naming
    them and the way to settle a host by hand; the next pass does the same."""
    var farm = _farm(4)
    _delete_rows(farm, 4)

    _job_pass(farm)
    assert_equal(len(_lost_of(farm)), 0)
    assert_equal(farm.rig.server.metrics.brake_passes(), 1)
    assert_equal(farm.rig.server.metrics.brake_hosts(), 4)
    var errors = _errors(farm)
    assert_equal(len(errors), 1)
    var names = String()
    for i in range(len(farm.hosts)):
        if i > 0:
            names += ", "
        names += '"' + String(farm.hosts[i].as_str()) + '"'
    var named = "absent=4 holding=4 hosts=[" + names + "]"
    assert_true(named in errors[0], errors[0])
    assert_true("POST /v1/hosts/{host}/absent/settle" in errors[0], errors[0])

    _job_pass(farm)
    assert_equal(len(_lost_of(farm)), 0)
    assert_equal(farm.rig.server.metrics.brake_passes(), 2)
    assert_equal(farm.rig.server.metrics.brake_hosts(), 4)


def test_rows_that_come_back_release_the_brake_for_the_host_still_absent() raises:
    """Three of four rows deleted: the pass is held (one pass, three hosts);
    two come back by their hellos, so one host of two is read absent, which is
    settled and no longer held, and a pass after it settles nothing again."""
    var farm = _farm(4)
    _delete_rows(farm, 3)
    _job_pass(farm)
    assert_equal(len(_lost_of(farm)), 0)
    assert_equal(farm.rig.server.metrics.brake_passes(), 1)
    assert_equal(farm.rig.server.metrics.brake_hosts(), 3)

    farm.rig.advance(grace_ns() + SECOND)
    for i in range(2):
        farm.rig.register(String(farm.hosts[i].as_str()), True)
    _job_pass(farm)
    var third = List[JobId]()
    third.append(farm.ids[2].copy())
    assert_true(_same(_lost_of(farm), third), "the one host still absent is settled")
    assert_equal(farm.rig.server.metrics.brake_passes(), 1)
    assert_equal(farm.rig.server.metrics.brake_hosts(), 0)
    _job_pass(farm)
    assert_true(_same(_lost_of(farm), third), "the host is settled once")


def test_a_farm_of_one_host_is_never_held_and_of_two_only_both_are() raises:
    """A farm of one host settles it though its row is gone; of two hosts,
    one absent is settled and both absent are held."""
    var one = _farm(1)
    _delete_rows(one, 1)
    _job_pass(one)
    assert_true(_same(_lost_of(one), one.ids), "the only host is settled")
    assert_equal(one.rig.server.metrics.brake_passes(), 0)
    assert_equal(one.rig.server.metrics.brake_hosts(), 0)

    var two_one = _farm(2)
    _delete_rows(two_one, 1)
    _job_pass(two_one)
    var first = List[JobId]()
    first.append(two_one.ids[0].copy())
    assert_true(_same(_lost_of(two_one), first), "one of two is settled")
    assert_equal(two_one.rig.server.metrics.brake_passes(), 0)
    assert_equal(two_one.rig.server.metrics.brake_hosts(), 0)

    var two_both = _farm(2)
    _delete_rows(two_both, 2)
    _job_pass(two_both)
    assert_equal(len(_lost_of(two_both)), 0)
    assert_equal(two_both.rig.server.metrics.brake_passes(), 1)
    assert_equal(two_both.rig.server.metrics.brake_hosts(), 2)


def main() raises:
    test_a_pass_over_a_store_without_its_node_rows_ends_no_job()
    test_rows_that_come_back_release_the_brake_for_the_host_still_absent()
    test_a_farm_of_one_host_is_never_held_and_of_two_only_both_are()
    print("test_pass_brake: ok")
