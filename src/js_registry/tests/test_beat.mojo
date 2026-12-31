# Ported from the inline test of crates/js-registry/src/registry/beat.rs, with
# Mojo-only cases for the pieces of the heartbeat that `beat.mojo` splits out.
# Difference: the Rust test reads the raw state through the registry's private
# lock; here it reads `registry._shared[]`, the shared cell, and takes its lock
# by hand.

from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_registry import Credential, MIN_LOST_RETENTION_MS, NullPlacer, Refusal, Registry, SequentialSessions
from js_registry.beat import agent_made, answer, clears, jobs_memory, overtaken, taint_after
from js_registry.testing import config, cred, fixture, fixture_of, hello, host
from js_types import HostId
from js_wire import DEFAULT_GRACE_MS, Heartbeat, HeldJob, HeldState, Phase, Taint
from js_wire import refusal as wire_refusal


def raw(registry: Registry[NullPlacer, SequentialSessions, ManualClock], id: HostId) -> Tuple[Int, Bool]:
    ref cell = registry._shared[]
    cell.mutex.lock()
    var held = len(cell.state.records.ids)
    var listed = cell.state.book.contains(id)
    cell.mutex.unlock()
    return (held, listed)


# (ported)
def test_a_check_with_housekeeping_due_leaves_the_raw_state_as_it_was() raises:
    var clock = ManualClock(UInt64(1_000_000) * 1_000_000)
    var registry = Registry[NullPlacer, SequentialSessions, ManualClock](
        config(2).with_lost_retention(MIN_LOST_RETENTION_MS), clock.copy(), SequentialSessions(), NullPlacer()
    )
    var credential = Credential.of_token("t")
    var welcome = registry.hello(hello("a"), credential)
    var beat = Heartbeat("a", 1, welcome.session.copy(), Phase.Serving)
    var id = host("a")
    clock.advance_ns((DEFAULT_GRACE_MS + MIN_LOST_RETENTION_MS + 1) * 1_000_000)
    var before = raw(registry, id)
    assert_true(before[0] == 1 and before[1])

    var _checked_try = Optional[Refusal]()
    try:
        _ = registry.check_heartbeat(beat, credential)
    except e:
        _checked_try = Optional[Refusal](e^)
    if not _checked_try:
        raise Error("the check took the heartbeat")
    var checked = _checked_try.value().copy()
    assert_true(checked == Refusal.UnknownHost())
    var after = raw(registry, id)
    assert_true(after[0] == before[0] and after[1] == before[1])

    var _beaten_try = Optional[Refusal]()
    try:
        _ = registry.heartbeat(beat, credential)
    except e:
        _beaten_try = Optional[Refusal](e^)
    if not _beaten_try:
        raise Error("the heartbeat was taken")
    var beaten = _beaten_try.value().copy()
    assert_true(beaten == Refusal.UnknownHost())
    var gone = raw(registry, id)
    assert_true(gone[0] == 0 and not gone[1])


def _taint(reason: String) -> Taint:
    return Taint(reason.copy(), Optional[String](), Optional[String]())


def test_a_server_made_taint_is_not_agent_made() raises:
    assert_true(agent_made(_taint("residue")))
    assert_false(agent_made(_taint("host-job")))
    assert_false(agent_made(_taint("host-unsafe")))


def test_the_jobs_memory_lists_running_jobs_with_a_figure() raises:
    var beat = Heartbeat("a", 1, "s", Phase.Serving)
    var running = HeldJob("j1", HeldState.Running, None, None)
    running.memory_bytes = Optional[UInt64](5)
    var no_figure = HeldJob("j2", HeldState.Running, None, None)
    var exited = HeldJob("j3", HeldState.ExitedUnacked, None, None)
    exited.memory_bytes = Optional[UInt64](7)
    beat.jobs.append(running^)
    beat.jobs.append(no_figure^)
    beat.jobs.append(exited^)
    var memory = jobs_memory(beat)
    assert_equal(len(memory), 1)
    assert_equal(memory.get("j1").value(), UInt64(5))


def main() raises:
    test_a_check_with_housekeeping_due_leaves_the_raw_state_as_it_was()
    test_a_server_made_taint_is_not_agent_made()
    test_the_jobs_memory_lists_running_jobs_with_a_figure()
    print("test_beat: PASS")
