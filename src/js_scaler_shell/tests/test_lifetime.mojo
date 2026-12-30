# =============================================================================
# test_lifetime.mojo: the host lifetime through the scaler's shell, over a fake
# world: a launch carries the cloud lifetime to the provider, a busy host is
# retired at `max_age` with its job left alone, nothing is released until the job
# is over, and a restarted shell retires again what a crash left half done.
#
# The port of crates/js-lease-server/tests/scaler/lifetime.rs (three tests) over the
# recording fake of `js_scaler_shell.testing`. Time is a `ManualClock`; nothing
# sleeps.
#
# Catches: a lifetime lost between the step and the provider's request, a retire
# that waits for quiet, one that cuts the job, a release of a busy host, and a
# shell that takes the records' draining phase for a retire done (which leaves a
# busy host to run on past its age after a crash).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_scaler import Phase, Records, Settings
from js_scaler_shell.testing import (
    allocation,
    count_prefix,
    has,
    job,
    joined,
    live,
    mins,
    rig,
    secs,
    view,
)
from js_types import HostMark


def _bounded() -> Settings:
    """A live pool with an hour of `max_age` and a lease ceiling of half an
    hour."""
    var made = live()
    made.max_age = Optional[UInt64](mins(60))
    made.max_lease_wall = Optional[UInt64](mins(30))
    return made^


def test_a_launch_hands_the_provider_the_cloud_lifetime() raises:
    """(ported) A launch reaches the provider with `max_age` plus the ceiling plus
    the prepare timeout, `unknown_hold` and margin, 140 minutes here, and a pool
    with no `max_age` launches with none."""
    var bound = rig(Records(), _bounded())
    bound.world[].queued = [job("r1")]
    bound.tick()
    assert_equal(len(bound.world[].lifetimes), 1)
    assert_true(Bool(bound.world[].lifetimes[0]))
    assert_equal(bound.world[].lifetimes[0].value(), mins(140))

    var plain = rig(Records(), live())
    plain.world[].queued = [job("r1")]
    plain.tick()
    assert_equal(len(plain.world[].lifetimes), 1)
    assert_false(Bool(plain.world[].lifetimes[0]))


def test_a_busy_host_is_retired_at_max_age_and_released_only_when_its_job_ends() raises:
    """(ported) The way down for a host that holds a job for good: at `max_age` the
    shell retires it (the registry marks it draining and the job's allocation stays
    live), nothing is released or asked to be released while the allocation is live
    however many ticks pass, and when it is freed the host is marked for release and
    the machine released; the fake provider logs any release of a host that could
    still take work, and there is none."""
    var r = rig(Records(), _bounded())
    r.world[].queued = [job("r1")]
    r.tick()
    r.tick()
    var name = r.scaler.state().records.instances[0].name.copy()
    r.world[].queued.clear()
    r.world[].hosts = [view(name)]
    r.world[].live = [allocation("j-busy", name)]
    r.tick()
    assert_true(r.scaler.state().records.instances[0].phase == Phase.Registered)

    r.advance(mins(60) - secs(1))
    r.tick()
    assert_equal(count_prefix(r.log(), "Retire"), 0)
    r.advance(secs(1))
    r.tick()
    assert_true(has(r.log(), "Retire:" + name))
    assert_true(r.world[].hosts[0].mark.value() == HostMark.Draining)
    assert_equal(len(r.world[].live), 1)
    assert_true(r.scaler.state().records.instances[0].phase == Phase.Draining)

    var before = len(r.log())
    for _ in range(10):
        r.advance(mins(5))
        r.tick()
    assert_equal(len(r.log()), before, joined(r.log()))
    assert_equal(len(r.world[].live), 1)

    r.world[].live.clear()
    for _ in range(8):
        r.tick()
        r.advance(secs(5))
    var log = r.log()
    assert_true(has(log, "ReleaseHost:" + name), joined(log))
    assert_true(has(log, "release:" + name), joined(log))
    assert_equal(count_prefix(log, "UNSAFE"), 0)
    assert_true(r.scaler.state().records.instances[0].phase == Phase.Gone)


def test_a_restarted_shell_retires_again_what_a_crash_left_half_done() raises:
    """(ported) A retire lost in a crash is made again by the shell of a restarted
    server: the first shell wrote its records with the host draining, its retire
    never reached a registry that kept no mark, and a second shell started on those
    records, with the clock moved past the age as time passes while a server is
    down, retires the busy host at its first tick."""
    var first = rig(Records(), _bounded())
    first.world[].queued = [job("r1")]
    first.tick()
    first.tick()
    var name = first.scaler.state().records.instances[0].name.copy()
    first.world[].queued.clear()
    var host = view(name)
    first.world[].hosts = [host.copy()]
    first.world[].live = [allocation("j-busy", name)]
    first.tick()
    first.advance(mins(60))
    first.tick()
    assert_true(has(first.log(), "Retire:" + name))
    var written = first.world[].saved.value().copy()
    assert_true(written.instances[0].phase == Phase.Draining)

    var second = rig(written^, _bounded())
    second.world[].hosts = [host^]
    second.advance(mins(60))
    second.tick()
    assert_true(has(second.log(), "Retire:" + name), joined(second.log()))
    assert_true(second.world[].hosts[0].mark.value() == HostMark.Draining)


def main() raises:
    test_a_launch_hands_the_provider_the_cloud_lifetime()
    print("test_a_launch_hands_the_provider_the_cloud_lifetime: PASS")
    test_a_busy_host_is_retired_at_max_age_and_released_only_when_its_job_ends()
    print("test_a_busy_host_is_retired_at_max_age_and_released_only_when_its_job_ends: PASS")
    test_a_restarted_shell_retires_again_what_a_crash_left_half_done()
    print("test_a_restarted_shell_retires_again_what_a_crash_left_half_done: PASS")
