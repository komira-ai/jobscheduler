# =============================================================================
# test_engine_held.mojo: the registry's calls the server makes on its async
# workers while a pass over the queued jobs holds the placement engine: a
# heartbeat, the check of one, the silence a read call shows, the hosts
# admission reads and the tick's housekeeping all return without waiting for
# the pass, and the heartbeat reaches the engine once the pass lets go. The
# test holds the engine as a pass does, and makes the calls on the same thread:
# a call that waited for the engine would never return. Everything runs in
# process on a manual clock; no listener is bound.
#
# The port of crates/js-lease-server/src/sched/engine_held_tests.rs: the test
# the_registry_answers_while_a_pass_holds_the_engine.
#
# Differences from the Rust test: the engine is held through an `EngineGuard`
# that is let go with `release` (there is no drop at the end of a statement).
#
# Catches: the registry holding its lock while it waits for the engine, which
# parks every worker that serves a read call or a heartbeat for as long as the
# pass decides.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_registry.credential import Credential
from js_types import HostState
from js_wire import NodeLoad as Wire

from js_server_passes.testing_engine import GIB, JOIN, pool, reading, rig
from js_types import HostId


def test_the_registry_answers_while_a_pass_holds_the_engine() raises:
    var hosts = List[String]()
    hosts.append("h1")
    var r = rig(pool(1, 8000, ""), hosts, List[String]())
    var h1 = HostId.new("h1")
    r.beat("h1", Optional[Wire](reading(1, 4_000, GIB)))
    assert_true(r.placer().load_of("h1").value().fallback)
    r.advance(5_000)
    var beat = r.heartbeat("h1", Optional[Wire](reading(2, 4_000, GIB)))
    var credential = Credential.of_token(JOIN)
    var pass_ = r.placer().engine()
    var registry = r.registry()
    _ = registry.heartbeat(beat, credential)
    _ = registry.check_heartbeat(beat, credential)
    assert_false(Bool(registry.silent_since(h1)))
    var listed = registry.hosts()
    assert_equal(len(listed), 1)
    assert_true(listed[0].state == HostState.Live)
    registry.advance()
    pass_.release()
    var charged = r.placer().load_of("h1").value().copy()
    assert_false(charged.fallback)


def main() raises:
    test_the_registry_answers_while_a_pass_holds_the_engine()
    print("test_engine_held: PASS")
