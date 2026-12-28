# Ported from crates/js-registry/tests/job_requirements.rs: what a pool admits by the mode and the disk its hosts
# report. The checks of where a request is placed (`placed_on`) wait for the placer step (J13): the mode test and the
# no-mode test are not ported here, and the disk test is ported for its admission half only.

from std.testing import assert_equal, assert_true

from js_registry import PoolConfig, Refusal, ShapeFault
from js_registry.testing import ARCH, Fixture, class_, config, cred, fixture_of, hello, kv, pool_shape, provider_id
from js_types import ExecMode, Shape, TextMap
from js_wire import Hello


def disk_pool(disk: String) -> Fixture:
    """A pool whose shape promises at least `disk` GiB free on every host."""
    var caps = kv("os", "macos", "arch", String(ARCH), "disk-gib", disk)
    var shape = Shape.new(pool_shape().resources(), caps^)
    return fixture_of(PoolConfig.new(provider_id("builders"), class_(), shape^, 4))


def reporting(host: String, key: String, value: String) -> Hello:
    """A hello that reports the capability `key` as `value` besides `os` (none when `key` is empty)."""
    var said = hello(host)
    if key != "":
        _ = said.capabilities.insert(key, value)
    return said^


# (ported)
def test_the_booked_mode_is_held_to_what_the_host_reports() raises:
    var mac = fixture_of(config(4).with_exec(ExecMode.SandboxExec))
    var liar = reporting("x", "runtime", "container")
    _ = liar.capabilities.insert("exec", "container")
    var refused = mac.refused_hello(liar, cred("t"))
    assert_true(refused == Refusal.ExecutionMismatch("exec"))
    assert_equal(len(mac.registry.hosts()), 0)


# (ported, the admission half: the two refusals and the host admitted; the `placed_on` checks wait for J13)
def test_a_job_requiring_disk_is_placed_by_the_promise_hosts_were_held_to() raises:
    var fx = disk_pool("100")
    var small = fx.refused_hello(reporting("s", "disk-gib", "99"), cred("t"))
    assert_true(small == Refusal.ShapeNotAccepted(ShapeFault.BelowFloor))
    var bare = fx.refused_hello(reporting("b", "", ""), cred("t"))
    assert_true(bare == Refusal.ShapeNotAccepted(ShapeFault.BelowFloor))
    _ = fx.hello(reporting("big", "disk-gib", "250"), cred("t"))
    assert_equal(len(fx.registry.hosts()), 1)


def main() raises:
    test_the_booked_mode_is_held_to_what_the_host_reports()
    print("test_the_booked_mode_is_held_to_what_the_host_reports: PASS")
    test_a_job_requiring_disk_is_placed_by_the_promise_hosts_were_held_to()
    print("test_a_job_requiring_disk_is_placed_by_the_promise_hosts_were_held_to: PASS")
