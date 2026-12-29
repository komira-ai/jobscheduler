# Ported from crates/js-registry/tests/isa_level.rs: the ISA level a hello must report to be admitted to a pool that
# names it. The test that asks the engine of the placer where a request for the architecture is placed
# (`a_pool_configured_aarch64_admits_and_serves_an_arm64_agent`, `placed_on`) waits for the placer step (J13).

from std.testing import assert_equal, assert_true

from js_registry import PoolConfig, Refusal, ShapeFault
from js_registry.testing import ARCH, Fixture, class_, cred, fixture_of, hello, pool_shape, provider_id
from js_types import Shape
from js_wire import Hello


def pool_naming(key: String, value: String) -> Fixture:
    """A pool whose shape names `key` besides `os` and the architecture of `ARCH`, which `key` may replace."""
    var capabilities = pool_shape().capabilities()
    _ = capabilities.insert(key, value)
    var shape = Shape.new(pool_shape().resources(), capabilities^)
    return fixture_of(PoolConfig.new(provider_id("builders"), class_(), shape^, 4))


def reporting(host: String, level: Optional[String]) -> Hello:
    """A hello that reports `isa_level` as `level` besides `os`."""
    var said = hello(host)
    if level:
        _ = said.capabilities.insert("isa_level", level.value())
    return said^


# (ported)
def test_a_floor_that_lists_levels_admits_the_hosts_it_admitted_before() raises:
    var list = String("x86-64-v1,x86-64-v2")
    var fx = pool_naming("isa_level", list)
    _ = fx.hello(reporting("same", Optional[String](list)), cred("t"))
    _ = fx.hello(reporting("v3", Optional[String]("x86-64-v3")), cred("t"))
    var hosts = List[String]()
    hosts.append("v1")
    hosts.append("arm")
    hosts.append("bare")
    var levels = List[Optional[String]]()
    levels.append(Optional[String]("x86-64-v1"))
    levels.append(Optional[String]("armv8.4-a"))
    levels.append(Optional[String]())
    for i in range(3):
        var refused = fx.refused_hello(reporting(hosts[i], levels[i]), cred("t"))
        assert_true(refused == Refusal.ShapeNotAccepted(ShapeFault.BelowFloor), hosts[i])
    assert_equal(len(fx.registry.hosts()), 2)


def main() raises:
    test_a_floor_that_lists_levels_admits_the_hosts_it_admitted_before()
    print("test_a_floor_that_lists_levels_admits_the_hosts_it_admitted_before: PASS")
