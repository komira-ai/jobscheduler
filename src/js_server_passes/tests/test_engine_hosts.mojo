# =============================================================================
# test_engine_hosts.mojo: what the placement engine keeps of the hosts the
# registry hears and forgets: a reading that stops coming goes stale while the
# host stays, a host that says hello again starts its readings again, and
# hosts the registry forgets leave the engine. Everything runs in process on a
# manual clock, with jobs placed through the pass over the queue; no listener
# is bound.
#
# The port of crates/js-lease-server/src/sched/engine_hosts_tests.rs: the tests
# a_reading_that_stops_coming_goes_stale_and_the_host_stays,
# a_returning_host_starts_its_readings_again and
# hosts_the_registry_forgets_leave_the_engine.
#
# Differences from the Rust tests: the rig is `testing_engine.rig`; the beats
# of the first test are a list of optional readings told in turn.
#
# Catches: a beat that refreshes an old reading, one that ends the host, and
# staleness spilling from one host to another; readings of a new session
# refused as going back; an engine that keeps every host it ever heard of.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import HostState
from js_wire import NodeLoad as Wire
from js_wire.limits import MAX_MEMORY_BYTES

from js_server_passes.testing_engine import GIB, Rig, hello_of, pool, reading, rig


def _hosts() -> List[String]:
    var hosts = List[String]()
    hosts.append("h1")
    hosts.append("h2")
    return hosts^


def test_a_reading_that_stops_coming_goes_stale_and_the_host_stays() raises:
    var r = rig(pool(2, 8000, ""), _hosts(), List[String]())
    for seq in range(1, 3):
        r.advance(5_000)
        r.beat("h1", Optional[Wire](reading(UInt64(seq), 8_000, GIB)))
        r.beat("h2", Optional[Wire](reading(UInt64(seq), 0, GIB)))
    assert_false(r.placer().load_of("h1").value().fallback)
    assert_true(r.placer().load_of("h1").value().left_cpu_millis >= 8_000)
    var bad = reading(3, 8_000, GIB)
    bad.active_file_bytes = MAX_MEMORY_BYTES + 1
    var beats = List[Optional[Wire]]()
    beats.append(Optional[Wire]())
    beats.append(Optional[Wire](bad^))
    beats.append(Optional[Wire](reading(2, 8_000, GIB)))
    var n = UInt64(3)
    for beat in beats:
        r.advance(5_000)
        r.beat("h1", beat)
        r.beat("h2", Optional[Wire](reading(n, 0, GIB)))
        n += 1
    # 15 s after the last reading of h1 came: not yet past three windows.
    assert_false(r.placer().load_of("h1").value().fallback)
    r.advance(5_000)
    r.beat("h1", Optional[Wire]())
    r.beat("h2", Optional[Wire](reading(6, 0, GIB)))
    var stale = r.placer().load_of("h1").value().copy()
    assert_true(stale.fallback)
    assert_equal(stale.left_cpu_millis, UInt64(0))
    assert_false(r.placer().load_of("h2").value().fallback)
    for view in r.registry().hosts():
        assert_true(view.state == HostState.Live)
    assert_true(Bool(r.place("job-1", 1_000, 1 << 20)))


def test_a_returning_host_starts_its_readings_again() raises:
    var r = rig(pool(2, 8000, ""), _hosts(), List[String]())
    for seq in range(1, 3):
        r.advance(5_000)
        r.beat("h1", Optional[Wire](reading(UInt64(seq), 8_000, GIB)))
    assert_true(r.placer().load_of("h1").value().left_cpu_millis >= 8_000)
    # Silent past the registry's grace, the host is lost and may say hello again.
    r.advance(20_000)
    r.hello(hello_of("h1", 16_000, 32 * GIB))
    for seq in range(1, 3):
        r.advance(5_000)
        r.beat("h1", Optional[Wire](reading(UInt64(seq), 0, GIB)))
    var back = r.placer().load_of("h1").value().copy()
    assert_false(back.fallback)
    assert_equal(back.measured_cpu_millis.value(), UInt32(0))
    assert_true(Bool(r.place("job-1", 1_000, 1 << 20)))


def test_hosts_the_registry_forgets_leave_the_engine() raises:
    var text = pool(2, 8000, 'lost_retention = "1m"')
    var r = rig(text, List[String](), List[String]())
    for round in range(10):
        var name = "h" + String(round)
        r.hello(hello_of(name, 16_000, 32 * GIB))
        assert_true(Bool(r.placer().load_of(name)), "round " + String(round))
        assert_true(r.placer().hosts_kept() <= 2, "round " + String(round))
        r.advance(15_000 + 60_000 + 1_000)
        _ = r.registry().hosts()
        assert_false(Bool(r.placer().load_of(name)), "round " + String(round))
    assert_equal(r.placer().hosts_kept(), 0)


def main() raises:
    test_a_reading_that_stops_coming_goes_stale_and_the_host_stays()
    test_a_returning_host_starts_its_readings_again()
    test_hosts_the_registry_forgets_leave_the_engine()
    print("test_engine_hosts: PASS")
