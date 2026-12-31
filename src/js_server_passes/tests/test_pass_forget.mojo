# =============================================================================
# test_pass_forget.mojo: the rows of silent hosts the job pass forgets.
#
# The port of the tests of crates/js-lease-server/src/job_pass_forget_tests.rs:
# `silent_hosts_rows_are_forgotten_and_the_pool_has_room_again`,
# `a_silent_host_holding_a_live_allocation_keeps_its_row`,
# `a_host_heard_within_the_time_keeps_its_row`,
# `a_forget_that_fails_is_logged_and_the_next_period_forgets_it` and
# `a_pass_in_a_period_another_server_claimed_forgets_no_row`.
#
# After a pass that succeeded, the server forgets the `node/` row of each host
# silent for longer than its registry's `forget_after` that holds nothing, so a
# pool's cap counts only rows not forgotten: a full pool has room again. The
# tests run a server of the pool `burst` (up to four hosts) and a second server
# over its tables, as another process.
#
# Differences from the Rust tests: the pool is not a whole-node pool with a
# 60 s grace; the lines are the server's `LogSink`; a `Duration` is a number
# of nanoseconds.
#
# Catches a row forgotten under a live allocation, one forgotten while its host
# was heard within the time, one never forgotten, a pool that stays full, a
# failed forget that goes unsaid or is never tried again, and a pass in a period
# another server claimed that forgets rows.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_types import HostId

from js_server_passes.beat import Refused
from js_server_passes.limits import JobLimits
from js_server_passes.testing_agent import FakeAgent
from js_server_passes.testing_pass import SECOND
from js_server_passes.testing_rig import PassRig, hello_of


struct _Servers(Movable):
    """A server of a four-host pool, and a second server over its tables, as
    another process."""

    var first: PassRig
    var second: PassRig

    def __init__(out self) raises:
        self.first = PassRig.clocked(JobLimits.default())
        self.second = PassRig.restarted(self.first, JobLimits.default())


def _past_forgetting(rig: PassRig) -> UInt64:
    return rig.server.registry.forget_after() + SECOND


def _rowed(rig: PassRig) raises -> List[String]:
    var hosts = List[String]()
    var rows = rig.jobs[].nodes().rows.copy()
    for i in range(len(rows)):
        hosts.append(String(rows[i].record.host.as_str()))
    return hosts^


def _refused(rig: PassRig, name: String) raises -> Optional[Refused]:
    """The refusal of the hello of `name` through the route of `rig`'s server;
    none when it was admitted."""
    try:
        _ = rig.hello(hello_of(name))
    except e:
        return Optional[Refused](e^)
    return None


def test_silent_hosts_rows_are_forgotten_and_the_pool_has_room_again() raises:
    """With four rows a fifth host is refused `pool-full`; once every host has
    been silent past the time the pass forgets the rows, says which, and the
    hello of the fifth is admitted as a first."""
    var servers = _Servers()
    ref first = servers.first
    ref second = servers.second
    var names: List[String] = ["host-1", "host-2", "host-3", "host-4"]
    for name in names:
        first.join(name)
    var full = _refused(second, "host-5")
    assert_true(Bool(full), "the fifth host is refused")
    assert_equal(full.value().status, 403)
    assert_equal(full.value().code, "pool-full")

    first.advance(_past_forgetting(first))
    first.tick()

    assert_equal(len(_rowed(first)), 0)
    var text = first.server.log.text()
    assert_true("the rows of silent hosts were forgotten" in text, text)
    assert_true("host-1" in text and "host-4" in text, text)
    var admitted = second.hello(hello_of("host-5"))
    assert_equal(Int(admitted.epoch), 1)


def test_a_silent_host_holding_a_live_allocation_keeps_its_row() raises:
    """A host that holds a live allocation keeps its row however long it is
    silent."""
    var servers = _Servers()
    ref first = servers.first
    first.join("host-1")
    first.join("host-2")
    _ = first.place("job-a", "host-1")

    first.advance(_past_forgetting(first))
    first.tick()

    var rowed = _rowed(first)
    assert_equal(len(rowed), 1)
    assert_equal(rowed[0], "host-1")


def test_a_host_heard_within_the_time_keeps_its_row() raises:
    """A host heard within the time keeps its row while a silent one's goes."""
    var servers = _Servers()
    ref first = servers.first
    first.join("host-1")
    first.join("host-2")
    var limit = first.server.registry.forget_after()
    first.advance(limit - 30 * SECOND)
    _ = first.beat(FakeAgent("host-1"))
    first.advance(31 * SECOND)

    first.tick()

    var rowed = _rowed(first)
    assert_equal(len(rowed), 1)
    assert_equal(rowed[0], "host-1")


def test_a_forget_that_fails_is_logged_and_the_next_period_forgets_it() raises:
    """A store that fails the forget leaves the row and says so; the next tick
    forgets it."""
    var servers = _Servers()
    ref first = servers.first
    first.join("host-1")
    first.advance(_past_forgetting(first))

    first.store[].fail_read_after(0)
    first.server.forget_silent_rows()
    var text = first.server.log.text()
    assert_true(
        "silent hosts' rows could not be forgotten; the next period tries again" in text,
        text,
    )
    var rowed = _rowed(first)
    assert_equal(len(rowed), 1)
    assert_equal(rowed[0], "host-1")

    first.tick()
    assert_equal(len(_rowed(first)), 0)


def test_a_pass_in_a_period_another_server_claimed_forgets_no_row() raises:
    """A pass the period of which another server claimed forgets nothing; the
    one after the period does."""
    var servers = _Servers()
    ref first = servers.first
    first.set_duty_period(SECOND)
    first.join("host-1")
    first.advance(_past_forgetting(first))
    first.server.registry.advance()
    assert_true(not first.server.registry.own_host(HostId.new("host-1")), "the registry dropped the host")

    assert_true(first.jobs[].claim_duty("job-pass", SECOND), "another server claims the period")
    assert_true(not first.server.job_pass(), "the pass was left to it")
    var rowed = _rowed(first)
    assert_equal(len(rowed), 1)
    assert_equal(rowed[0], "host-1")

    first.advance(SECOND)
    _ = first.server.job_pass()
    assert_equal(len(_rowed(first)), 0)


def main() raises:
    test_silent_hosts_rows_are_forgotten_and_the_pool_has_room_again()
    test_a_silent_host_holding_a_live_allocation_keeps_its_row()
    test_a_host_heard_within_the_time_keeps_its_row()
    test_a_forget_that_fails_is_logged_and_the_next_period_forgets_it()
    test_a_pass_in_a_period_another_server_claimed_forgets_no_row()
    print("test_pass_forget: ok")
