# Ported from crates/js-registry/tests/load_seconds.rs.

from std.testing import assert_equal, assert_false, assert_true

from js_registry import HostView, LoadSeconds
from js_registry.testing import Fixture, cred, fixture
from js_wire import NodeLoad as Wire
from js_wire.limits import MAX_MEMORY_BYTES


def wire(seq: UInt64, millis: List[UInt32], pressure: List[UInt16]) -> Wire:
    var out = Wire(seq, 1_000_000 + seq, 0, UInt64(1) << 20)
    out.second_cpu_millis = millis.copy()
    out.second_cpu_pressure_some_permille = pressure.copy()
    return out^


def beat_with(fx: Fixture, epoch: UInt64, load: Optional[Wire]) raises:
    var beat = fx.heartbeat("a", epoch)
    beat.load = load.copy()
    _ = fx.registry.heartbeat(beat, cred("t"))


def view(fx: Fixture) -> HostView:
    return fx.registry.hosts()[0].copy()


def m(*values: UInt32) -> List[UInt32]:
    var out = List[UInt32]()
    for v in values:
        out.append(v)
    return out^


def p(*values: UInt16) -> List[UInt16]:
    var out = List[UInt16]()
    for v in values:
        out.append(v)
    return out^


def seconds(millis: List[UInt32], pressure: List[UInt16]) -> LoadSeconds:
    return LoadSeconds(cpu_millis=millis.copy(), cpu_pressure_some_permille=pressure.copy())


def with_oom(seq: UInt64, oom: Optional[UInt64]) -> Wire:
    var out = wire(seq, m(), p())
    out.actions_oom_events = oom
    return out^


# (ported)
def test_the_seconds_follow_the_latest_reading() raises:
    var fx = fixture(1)
    var a = fx.join("a", "t")
    assert_true(view(fx).load_seconds == LoadSeconds())
    beat_with(fx, a, Optional[Wire](wire(5, m(1500, 0), p(10, 1000))))
    assert_true(view(fx).load_seconds == seconds(m(1500, 0), p(10, 1000)))
    beat_with(fx, a, Optional[Wire](wire(4, m(9), p(9))))
    assert_true(view(fx).load_seconds == seconds(m(1500, 0), p(10, 1000)))
    beat_with(fx, a, Optional[Wire](wire(6, m(250), p())))
    assert_true(view(fx).load_seconds == seconds(m(250), p()))
    beat_with(fx, a, Optional[Wire](wire(7, m(), p())))
    assert_true(view(fx).load_seconds == LoadSeconds())
    beat_with(fx, a, Optional[Wire](wire(8, m(3), p(4))))
    beat_with(fx, a, Optional[Wire]())
    assert_false(Bool(view(fx).load))
    assert_true(view(fx).load_seconds == LoadSeconds())


# (ported)
def test_a_bad_pressure_list_or_a_dropped_load_leaves_no_seconds() raises:
    var fx = fixture(1)
    var a = fx.join("a", "t")
    beat_with(fx, a, Optional[Wire](wire(1, m(7), p(5, 1001))))
    assert_equal(view(fx).load.value().seq, UInt64(1))
    assert_true(view(fx).load_seconds == seconds(m(7), p()))
    var huge = wire(2, m(8), p(8))
    huge.working_set_bytes = MAX_MEMORY_BYTES + 1
    beat_with(fx, a, Optional[Wire](huge^))
    assert_false(Bool(view(fx).load))
    assert_true(view(fx).load_seconds == LoadSeconds())


# (ported)
def test_a_lost_host_lists_no_seconds() raises:
    var fx = fixture(1)
    var a = fx.join("a", "t")
    beat_with(fx, a, Optional[Wire](wire(3, m(11), p(12))))
    fx.pass_grace()
    var lost = view(fx)
    assert_false(Bool(lost.load))
    assert_true(lost.load_seconds == LoadSeconds())
    beat_with(fx, a, Optional[Wire](wire(3, m(11), p(12))))
    assert_true(view(fx).load_seconds == seconds(m(11), p(12)))


# (ported)
def test_the_oom_count_follows_the_latest_reading() raises:
    var fx = fixture(1)
    var a = fx.join("a", "t")
    assert_false(Bool(view(fx).actions_oom_events))
    beat_with(fx, a, Optional[Wire](with_oom(5, Optional[UInt64](3))))
    assert_equal(view(fx).actions_oom_events.value(), UInt64(3))
    beat_with(fx, a, Optional[Wire](with_oom(4, Optional[UInt64](9))))
    assert_equal(view(fx).actions_oom_events.value(), UInt64(3))
    beat_with(fx, a, Optional[Wire](with_oom(6, Optional[UInt64](0))))
    assert_equal(view(fx).actions_oom_events.value(), UInt64(0))
    beat_with(fx, a, Optional[Wire](with_oom(7, Optional[UInt64]())))
    assert_equal(view(fx).load.value().seq, UInt64(7))
    assert_false(Bool(view(fx).actions_oom_events))
    beat_with(fx, a, Optional[Wire](with_oom(8, Optional[UInt64](4))))
    beat_with(fx, a, Optional[Wire]())
    assert_false(Bool(view(fx).load))
    assert_false(Bool(view(fx).actions_oom_events))
    var huge = with_oom(9, Optional[UInt64](5))
    huge.working_set_bytes = MAX_MEMORY_BYTES + 1
    beat_with(fx, a, Optional[Wire](with_oom(9, Optional[UInt64](5))))
    assert_equal(view(fx).actions_oom_events.value(), UInt64(5))
    huge.seq = 10
    beat_with(fx, a, Optional[Wire](huge^))
    assert_false(Bool(view(fx).load))
    assert_false(Bool(view(fx).actions_oom_events))


# (ported)
def test_a_lost_host_lists_no_oom_count() raises:
    var fx = fixture(1)
    var a = fx.join("a", "t")
    beat_with(fx, a, Optional[Wire](with_oom(3, Optional[UInt64](2))))
    fx.pass_grace()
    assert_false(Bool(view(fx).actions_oom_events))
    beat_with(fx, a, Optional[Wire](with_oom(3, Optional[UInt64](2))))
    assert_equal(view(fx).actions_oom_events.value(), UInt64(2))


def main() raises:
    test_the_seconds_follow_the_latest_reading()
    test_a_bad_pressure_list_or_a_dropped_load_leaves_no_seconds()
    test_a_lost_host_lists_no_seconds()
    test_the_oom_count_follows_the_latest_reading()
    test_a_lost_host_lists_no_oom_count()
    print("test_load_seconds: PASS")
