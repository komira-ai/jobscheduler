# =============================================================================
# test_rows_more.mojo: what a read of the hosts offers by the bindings the
# store holds, by the providers a host reports down, and which hosts the
# registry leaves open to jobs.
#
# New tests, over the behaviour of crates/js-lease-server/src/sched/rows.rs
# (`Offerer::offered`, the stored bindings it reads, `providers_down`) and of
# `open_to_jobs` of crates/js-sched-placer/src/jobs.rs, as the Rust tests of
# jobs_rows_tests.rs and agents_taints_tests.rs assert them.
#
# Differences from the Rust tests: the offerer is over the registry of a
# `PassRig` (a second server is `PassRig.restarted`); the placer is told of
# nothing.
# =============================================================================

from clock import ManualClock
from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from js_config.numbers import CpuSlack
from js_jobs import HOST_JOB_TAINT
from js_registry import Binding, SequentialSessions
from js_registry.credential import Credential
from js_registry.ordered import OrderedMap as BindingMap
from js_registry.testing import TestPlacer
from js_types import HostId, HostState, ProviderId, Shape, Timestamp
from js_wire import Heartbeat, Phase, Taint

from js_server_passes.limits import JobLimits
from js_server_passes.rank import static_provider
from js_server_passes.rows import HostSeen, Offerer, open_to_jobs
from js_server_passes.testing import START_MS
from js_server_passes.testing_agent import FakeAgent
from js_server_passes.testing_rig import PassRig, who_of

comptime _Placed = Offerer[TestPlacer, SequentialSessions, ManualClock]


struct _Told(HostSeen, Copyable, Movable):
    """A placer that records the hosts it was told of."""

    var hosts: ArcPointer[List[String]]

    def __init__(out self):
        self.hosts = ArcPointer[List[String]](List[String]())

    def host_seen(self, host: HostId, shape: Shape):
        self.hosts[].append(String(host.as_str()))


def _offerer(r: PassRig) -> _Placed:
    """An offerer over the registry of `r`'s server."""
    var providers = List[ProviderId]()
    providers.append(static_provider())
    return _Placed(r.server.registry.copy(), providers^, CpuSlack.default())


def _now() -> Timestamp:
    return Timestamp.from_millis(START_MS)


def test_a_binding_the_store_holds_closes_a_host_only_a_row_knows() raises:
    """A host only another server's row knows is offered; given the binding the
    store holds for it, which carries a job's taint, it is told tainted and not
    offered."""
    var first = PassRig.clocked(JobLimits.default())
    first.register("host-a", True)
    var second = PassRig.restarted(first, JobLimits.default())
    var offerer = _offerer(second)
    var host = HostId.new("host-a")
    var plain = offerer.offered(second.jobs[], _Told(), _now(), None)
    assert_true(plain.open.contains(host), "offered with no stored binding")
    assert_true(not plain.tainted.contains(host))

    var stored = BindingMap[HostId, Binding]()
    var taint = Taint(String(HOST_JOB_TAINT), Optional[String](String("job-x")), None)
    _ = stored.insert(host.copy(), Binding(Credential.of_token("t"), None).with_taint(Optional[Taint](taint^)))
    var closed = offerer.offered(
        second.jobs[], _Told(), _now(), Optional[BindingMap[HostId, Binding]](stored^)
    )
    assert_true(closed.tainted.contains(host), "told tainted")
    assert_true(not closed.open.contains(host), "not offered")


def test_a_host_offered_carries_the_mount_providers_it_reports_down() raises:
    """The mount providers a host's heartbeat reports down are carried on the
    host the read offers."""
    var r = PassRig.clocked(JobLimits.default())
    r.register("host-a", True)
    var session = r.sessions.get("host-a").value().copy()
    var beat = Heartbeat(String("host-a"), session.epoch, session.secret, Phase.Serving)
    var down = List[String]()
    down.append("glacier")
    beat.providers_down = Optional[List[String]](down^)
    _ = r.server.registry.heartbeat(beat, who_of("host-a"))
    var offerer = _offerer(r)
    var offered = offerer.offered(r.jobs[], _Told(), _now(), None)
    var host = HostId.new("host-a")
    assert_true(offered.open.contains(host), "offered")
    var listed = offered.open.get(host).value().providers_down.copy()
    assert_equal(len(listed), 1)
    assert_equal(listed[0], "glacier")


def test_a_host_the_registry_does_not_hear_or_that_does_not_serve_is_not_open_to_jobs() raises:
    """A host the registry hears and that serves is open to jobs; one that is
    preparing, and one it has not heard from past its grace, are not."""
    var r = PassRig.clocked(JobLimits.default())
    r.register("host-a", True)
    var view = r.server.registry.hosts()[0].copy()
    assert_true(view.state == HostState.Live and view.phase == Phase.Serving)
    assert_true(open_to_jobs(view, _now()), "live and serving")

    var agent = FakeAgent("host-a")
    agent.phase = Phase.Preparing
    _ = r.beat(agent)
    var preparing = r.server.registry.hosts()[0].copy()
    assert_true(preparing.state == HostState.Live)
    assert_true(not open_to_jobs(preparing, _now()), "preparing")

    r.advance(r.server.registry.longest_grace() + 1_000_000_000)
    var lost = r.server.registry.hosts()[0].copy()
    assert_true(lost.state != HostState.Live)
    assert_true(not open_to_jobs(lost, _now()), "not heard")


def main() raises:
    test_a_binding_the_store_holds_closes_a_host_only_a_row_knows()
    test_a_host_offered_carries_the_mount_providers_it_reports_down()
    test_a_host_the_registry_does_not_hear_or_that_does_not_serve_is_not_open_to_jobs()
    print("test_rows_more: PASS")
