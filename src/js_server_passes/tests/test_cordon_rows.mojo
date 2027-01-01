# =============================================================================
# test_cordon_rows.mojo: what a request about a host's cordon reads of the job
# store's rows before it decides: a host another server serves is taken into
# the registry from its row, with its labels; a host no row knows stays unheld;
# a server without the job tables reads nothing; and a store that cannot be
# read answers the request as unsaved. The names a fault is written by.
# Every clock is manual; nothing sleeps.
#
# The port of the `take_from_rows` and `refresh` paths of crates/js-lease-server/
# src/agents_cordon.rs and crates/js-lease-server/src/agent_api/rows.rs that
# crates/js-lease-server/src/sched/cordon_tests.rs reaches with a host another
# server serves; the Rust test file has no test of its own for them.
#
# Differences from the Rust tests: a server is the `testing_engine.Rig` over the
# store the test gives it, and a `CordonDesk` over its tables and registry
# stands for `Agents`; the binding the Rust `refresh` reads beside the row is
# not read (see cordons.mojo).
#
# Catches a request about a host another server serves that is answered as not
# held, a host adopted without the labels its row holds, a request decided on
# less than the store holds, and a read that fails that is taken for a host no
# row knows.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_jobs import RandomIds
from js_jobs_suite.shared import Shared
from js_placer.placer import SchedPlacer
from js_registry import SequentialSessions
from js_registry.credential import Credential
from js_server_passes.beat import record_hello
from js_server_passes.cordons import CordonDesk, CordonFault, cordon, refresh
from js_server_passes.testing_engine import GIB, JOIN, T0, Rig, config_of, hello_of, pool, rig_over
from js_server_passes.testing_rig import Tables, Under
from js_state import Flaw
from js_state_conformance import FakeBackend
from js_types import HostId, ProviderId
from js_types.cordon import Asker

comptime _SECOND: UInt64 = 1_000_000_000

comptime Desk = CordonDesk[Under, RandomIds, SchedPlacer[ManualClock], SequentialSessions, ManualClock]


def _h1() raises -> HostId:
    return HostId.new("h1")


def _server(store: ArcPointer[Under], clock: ManualClock) raises -> Rig:
    """The agent side of a server over `store`, with no host registered."""
    var flags = List[String]()
    flags.append("--placement")
    flags.append("js-sched")
    var config = config_of(pool(1, 8000, ""), flags)
    var jobs = ArcPointer[Tables](Tables.new(store.copy(), RandomIds()))
    return rig_over(config, Optional[List[ProviderId]](), ManualClock(T0 * 1_000_000), store.copy(), clock.copy(), jobs^)


def _desk(r: Rig, with_jobs: Bool) -> Desk:
    var jobs = Optional[ArcPointer[Tables]]()
    if with_jobs:
        jobs = Optional[ArcPointer[Tables]](r.jobs.copy())
    return Desk(jobs, r.agents.server.registry.copy(), r.agents.server.log)


def _store(clock: ManualClock) raises -> ArcPointer[Under]:
    return ArcPointer[Under](Under(Shared[FakeBackend.S](FakeBackend(Flaw.NONE).open(clock))))


def _served_by_a(a: Rig) raises:
    """`h1` says hello to `a`, which writes its row, with a label."""
    var said = hello_of("h1", 16_000, 32 * GIB)
    _ = said.labels.insert("zone", "east")
    var welcome = a.agents.server.registry.hello(said, Credential.of_token(JOIN))
    record_hello(a.agents.server, _h1(), said, welcome)


def test_a_fault_is_written_by_its_name() raises:
    """`NotHeld` and `Unsaved` are written by the names the status routes use."""
    assert_equal(String(CordonFault.NotHeld), "NotHeld")
    assert_equal(String(CordonFault.Unsaved), "Unsaved")
    assert_true(CordonFault.NotHeld != CordonFault.Unsaved, "the faults differ")


def test_a_host_another_server_serves_is_taken_from_its_row_with_its_labels() raises:
    """A request about a host this server's registry does not hold, made over
    the job tables, takes the host from the row the server that serves it
    wrote, with its labels, and is then decided: the cordon is placed."""
    var clock = ManualClock()
    var store = _store(clock)
    var a = _server(store, clock)
    var b = _server(store, clock)
    _served_by_a(a)
    var desk_b = _desk(b, True)
    assert_false(Bool(b.agents.server.registry.own_host(_h1())), "B does not hold the host")
    var placed = cordon(desk_b, _h1(), 600 * _SECOND, Asker.Unnamed())
    assert_true(placed.placed, "the cordon is placed")
    var own = b.agents.server.registry.own_host(_h1()).value().copy()
    assert_true(Bool(own.cordon_until), "B's registry holds the cordon")
    var views = b.agents.server.registry.hosts()
    assert_equal(len(views), 1)
    assert_equal(views[0].labels.get("zone").value(), "east")


def test_a_host_no_row_knows_stays_unheld() raises:
    """A refresh of a host with no row puts nothing in the registry, and a
    request about it is refused as not held; without the job tables a refresh
    reads nothing."""
    var clock = ManualClock()
    var store = _store(clock)
    var b = _server(store, clock)
    var desk_b = _desk(b, True)
    var stranger = HostId.new("h9")
    refresh(desk_b, stranger)
    assert_false(Bool(b.agents.server.registry.own_host(stranger)), "no row, no host")
    var fault = CordonFault.Unsaved
    try:
        _ = cordon(desk_b, stranger, 60 * _SECOND, Asker.Unnamed())
    except e:
        fault = e
    assert_true(fault == CordonFault.NotHeld, "the host is not held")

    var a = _server(store, clock)
    _served_by_a(a)
    var plain = _desk(b, False)
    refresh(plain, _h1())
    assert_false(Bool(b.agents.server.registry.own_host(_h1())), "a server with no tables reads no row")


def test_a_request_is_unsaved_when_the_rows_cannot_be_read() raises:
    """A request about a host this registry does not hold, whose row cannot be
    read, is answered as unsaved and decides nothing."""
    var clock = ManualClock()
    var store = _store(clock)
    var a = _server(store, clock)
    var b = _server(store, clock)
    _served_by_a(a)
    var desk_b = _desk(b, True)
    store[].fail_read_after(0)
    var fault = CordonFault.NotHeld
    var host = _h1()
    try:
        _ = cordon(desk_b, host, 60 * _SECOND, Asker.Unnamed())
    except e:
        fault = e
    assert_true(fault == CordonFault.Unsaved, "the read failed")
    assert_false(Bool(b.agents.server.registry.own_host(_h1())), "nothing was adopted")


def main() raises:
    test_a_fault_is_written_by_its_name()
    test_a_host_another_server_serves_is_taken_from_its_row_with_its_labels()
    test_a_host_no_row_knows_stays_unheld()
    test_a_request_is_unsaved_when_the_rows_cannot_be_read()
    print("test_cordon_rows: PASS")
