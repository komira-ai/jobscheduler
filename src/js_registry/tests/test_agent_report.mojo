# Ported from crates/js-registry/tests/agent_report.rs.

from std.testing import assert_equal, assert_false, assert_true

from js_registry.testing import Fixture, cred, fixture, hello
from js_types import Timestamp
from js_wire import Heartbeat, Hello
from js_wire import NodeLoad as Wire
from js_wire.limits import MAX_MEMORY_BYTES


def wire(seq: UInt64, resident: Optional[UInt64]) -> Wire:
    var out = Wire(seq, 1_000_000 + seq, 0, UInt64(1) << 20)
    out.agent_rss_bytes = resident
    return out^


def beat_with(fx: Fixture, epoch: UInt64, load: Optional[Wire]) raises:
    var beat = fx.heartbeat("a", epoch)
    beat.load = load.copy()
    _ = fx.registry.heartbeat(beat, cred("t"))


def view_start(fx: Fixture) -> Optional[UInt64]:
    return fx.registry.hosts()[0].agent_start_secs


def view_rss(fx: Fixture) -> Optional[UInt64]:
    return fx.registry.hosts()[0].agent_rss_bytes


def _said(start: Optional[UInt64]) -> Hello:
    var out = hello("a")
    out.agent_start_secs = start
    return out^


# (ported)
def test_the_agent_start_time_is_the_last_hellos() raises:
    var fx = fixture(1)
    _ = fx.hello(_said(Optional[UInt64](1_700_000_000)), cred("t"))
    assert_equal(view_start(fx).value(), UInt64(1_700_000_000))
    fx.pass_grace()
    assert_equal(view_start(fx).value(), UInt64(1_700_000_000))  # a lost host
    _ = fx.hello(_said(Optional[UInt64](0)), cred("t"))
    assert_equal(view_start(fx).value(), UInt64(0))
    fx.pass_grace()
    _ = fx.hello(_said(Optional[UInt64]()), cred("t"))
    assert_false(Bool(view_start(fx)))


# (ported)
def test_the_agent_memory_follows_the_latest_reading() raises:
    var fx = fixture(1)
    var a = fx.join("a", "t")
    assert_false(Bool(view_rss(fx)))
    beat_with(fx, a, Optional[Wire](wire(5, Optional[UInt64](50 << 20))))
    assert_equal(view_rss(fx).value(), UInt64(50 << 20))
    beat_with(fx, a, Optional[Wire](wire(4, Optional[UInt64](9))))
    assert_equal(view_rss(fx).value(), UInt64(50 << 20))
    beat_with(fx, a, Optional[Wire](wire(6, Optional[UInt64](0))))
    assert_equal(view_rss(fx).value(), UInt64(0))
    beat_with(fx, a, Optional[Wire](wire(7, Optional[UInt64]())))
    assert_equal(fx.registry.hosts()[0].load.value().seq, UInt64(7))
    assert_false(Bool(view_rss(fx)))
    beat_with(fx, a, Optional[Wire](wire(8, Optional[UInt64](4))))
    beat_with(fx, a, Optional[Wire]())
    assert_false(Bool(fx.registry.hosts()[0].load))
    assert_false(Bool(view_rss(fx)))
    beat_with(fx, a, Optional[Wire](wire(9, Optional[UInt64](5))))
    assert_equal(view_rss(fx).value(), UInt64(5))
    var over = MAX_MEMORY_BYTES + 1
    beat_with(fx, a, Optional[Wire](wire(10, Optional[UInt64](over))))
    assert_false(Bool(fx.registry.hosts()[0].load))
    assert_false(Bool(view_rss(fx)))


# (ported)
def test_a_lost_host_lists_no_agent_memory() raises:
    var fx = fixture(1)
    var a = fx.join("a", "t")
    beat_with(fx, a, Optional[Wire](wire(3, Optional[UInt64](2))))
    fx.pass_grace()
    assert_false(Bool(view_rss(fx)))
    beat_with(fx, a, Optional[Wire](wire(3, Optional[UInt64](2))))
    assert_equal(view_rss(fx).value(), UInt64(2))


def main() raises:
    test_the_agent_start_time_is_the_last_hellos()
    test_the_agent_memory_follows_the_latest_reading()
    test_a_lost_host_lists_no_agent_memory()
    print("test_agent_report: PASS")
