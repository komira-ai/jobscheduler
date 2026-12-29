# Ported from crates/js-registry/tests/placed_by_hello.rs: the tests that read what the placer is told and what the
# listing places a host on. The tests that ask the engine of the placer where a request is placed (`placed_on`,
# `js_sched_placer::map`) wait for the placer step (J13).

from std.testing import assert_equal, assert_false, assert_true

from js_caps import FLAG_SET, VM_MOUNTS
from js_registry import HostView, PoolConfig
from js_registry.testing import Fixture, Told, caps_line, check_lines, class_, cred, fixture_of, hello, kv, lines, provider_id, resources
from js_types import Shape, TextMap
from js_wire import GpuDevice, Hello


def floor() -> Shape:
    """A pool whose hosts are launched from offers: 4 cores and 8 GiB, no capability."""
    return Shape.new(resources(4000, UInt64(8) << 30, 0, Optional[String]()), TextMap())


def claimed() -> Shape:
    """The shape `hello` claims: 8 cores and 16 GiB, more than the floor, no capability."""
    return Shape.new(resources(8000, UInt64(16) << 30, 0, Optional[String]()), TextMap())


def by_hello() -> PoolConfig:
    """A pool of up to four hosts of `floor` that places each host by its hello."""
    return PoolConfig.new(provider_id("builders"), class_(), floor(), 4).placing_by_hello()


def plain() -> PoolConfig:
    """The same pool without the setting."""
    return PoolConfig.new(provider_id("builders"), class_(), floor(), 4)


def hello_of(host: String, arch: String) -> Hello:
    """`hello` of `host` reporting `arch`."""
    var said = hello(host)
    _ = said.capabilities.insert("arch", arch)
    return said^


def said_up(config: PoolConfig, said: Hello) raises -> List[String]:
    """What the placer of a fixture over `config` is told when `said` says hello."""
    var fx = fixture_of(config.copy())
    var told = Told(fx.placer)
    _ = fx.hello(said, cred("t"))
    return told.said()


def listed(config: PoolConfig, said: Hello) raises -> HostView:
    """The listing's one host after `said` said hello to a fixture over `config`."""
    var fx = fixture_of(config.copy())
    _ = fx.hello(said, cred("t"))
    return fx.registry.hosts()[0].copy()


# (ported)
def test_the_placer_is_told_the_capabilities_the_hello_reported_only_when_the_pool_places_by_them() raises:
    var said = hello_of("a", "arm64")
    _ = said.capabilities.insert("runtime", "container")
    check_lines(said_up(by_hello(), said), lines("up a 8000 arch=arm64,os=macos,runtime=container"))
    check_lines(said_up(plain(), said), lines("up a 8000 "))


# (ported)
def test_the_vm_slots_and_image_a_hello_reported_reach_the_placer_in_a_pool_that_does_not_place_by_hello() raises:
    var image = "base@sha256:" + String("ab") * 32
    var said = hello("a")
    _ = said.capabilities.insert("vm.slots", "2")
    _ = said.capabilities.insert("vm.image", image)
    check_lines(said_up(plain(), said), lines("up a 8000 vm.image=" + image + ",vm.slots=2"))
    var got = said_up(by_hello(), said)
    assert_equal(len(got), 1)
    assert_true(got[0].endswith("vm.image=" + image + ",vm.slots=2"), got[0])


# (ported)
def test_the_vm_mounts_a_hello_reported_reach_the_placer_in_a_pool_that_does_not_place_by_hello() raises:
    var image = "base@sha256:" + String("ab") * 32
    var said = hello("a")
    _ = said.capabilities.insert("vm.slots", "2")
    _ = said.capabilities.insert("vm.image", image)
    _ = said.capabilities.insert(String(VM_MOUNTS), String(FLAG_SET))
    var reported = "vm-mounts=true,vm.image=" + image + ",vm.slots=2"
    check_lines(said_up(plain(), said), lines("up a 8000 " + reported))
    var got = said_up(by_hello(), said)
    assert_equal(len(got), 1)
    assert_true(got[0].endswith(reported), got[0])


# (ported)
def test_the_pools_value_stays_where_the_pool_and_the_hello_both_name_a_key() raises:
    var shape = Shape.new(
        floor().resources(),
        kv("os", "macos", "isa_level", "x86-64-v2"),
    )
    var config = PoolConfig.new(provider_id("builders"), class_(), shape^, 4).placing_by_hello()
    var said = hello_of("a", "x86_64")
    _ = said.capabilities.insert("isa_level", "x86-64-v3")
    check_lines(said_up(config, said), lines("up a 8000 arch=x86_64,isa_level=x86-64-v2,os=macos"))
    var placed = listed(config, said).placement_shape()
    var want = kv("arch", "x86_64", "isa_level", "x86-64-v2", "os", "macos")
    assert_true(placed.capabilities() == want)


# (ported)
def test_a_host_that_says_hello_again_is_placed_by_its_latest_hello() raises:
    var fx = fixture_of(by_hello())
    var told = Told(fx.placer)
    _ = fx.hello(hello_of("a", "arm64"), cred("t"))
    _ = told.said()
    fx.pass_grace()
    _ = fx.hello(hello_of("a", "x86_64"), cred("t"))
    check_lines(told.said(), lines("up a 8000 arch=x86_64,os=macos"))
    var placed = fx.registry.hosts()[0].placement_shape()
    var want = kv("arch", "x86_64", "os", "macos")
    assert_true(placed.capabilities() == want)


# (ported: the placement shape has no `arch`; the scheduler form of it,
# `js_sched_placer::map::host`, waits for J13)
def test_a_host_that_reports_no_arch_is_no_node_of_the_scheduler() raises:
    var said = hello("a")
    _ = said.capabilities.remove("arch")
    var placed = listed(by_hello(), said).placement_shape()
    assert_false(placed.capabilities().contains("arch"))


# (ported)
def test_the_listing_places_a_host_by_its_hello_only_in_a_pool_that_places_by_it() raises:
    var said = hello_of("a", "arm64")
    var shown = listed(by_hello(), said)
    assert_true(shown.shape == claimed())
    assert_true(shown.by_hello)
    var caps = kv("arch", "arm64", "os", "macos")
    assert_true(shown.placement_shape() == Shape.new(claimed().resources(), caps^))
    var bare = listed(plain(), said)
    assert_true(bare.shape == claimed())
    assert_false(bare.by_hello)
    assert_true(bare.placement_shape() == claimed())


# (ported)
def test_the_placer_is_told_the_hosts_accelerator_facts_in_any_pool() raises:
    var gpu = resources(4000, UInt64(8) << 30, 1, Optional[String]("nvidia-a100"))
    var shape = Shape.new(gpu^, kv("os", "macos"))
    var config = PoolConfig.new(provider_id("builders"), class_(), shape^, 4)
    var fx = fixture_of(config^)
    var told = Told(fx.placer)
    var a100_80 = "nvidia-a100-sxm4-80gb"
    var said = hello("gpu-1")
    said.shape.gpus = 1
    said.shape.gpu_class = Optional[String](a100_80)
    said.gpu_devices.append(GpuDevice(0, "GPU-1", a100_80, UInt64(80) << 30))
    _ = fx.hello(said, cred("t"))
    var caps = caps_line(fx.registry.hosts()[0].placement_shape())
    assert_true(String("accelerator.memory-gib=80") in caps, caps)
    check_lines(told.said(), lines("up gpu-1 8000 " + caps))


# (ported)
def test_a_host_is_placed_by_the_os_version_it_reports_in_every_pool() raises:
    var floored = Shape.new(
        floor().resources(),
        kv("os", "macos", "os_version", "26"),
    )
    var said = hello("a")
    _ = said.capabilities.insert("os_version", "27")
    var fx = fixture_of(PoolConfig.new(provider_id("builders"), class_(), floored^, 4))
    var told = Told(fx.placer)
    _ = fx.hello(said, cred("t"))
    check_lines(told.said(), lines("up a 8000 os=macos,os_version=27"))

    var older = hello("b")
    _ = older.capabilities.insert("os_version", "15")
    _ = fx.refused_hello(older, cred("t"))
    _ = fx.refused_hello(hello("c"), cred("t"))
    assert_equal(len(told.said()), 0)

    check_lines(said_up(plain(), said), lines("up a 8000 os_version=27"))


def main() raises:
    test_the_placer_is_told_the_capabilities_the_hello_reported_only_when_the_pool_places_by_them()
    print("test_the_placer_is_told_the_capabilities_the_hello_reported_only_when_the_pool_places_by_them: PASS")
    test_the_vm_slots_and_image_a_hello_reported_reach_the_placer_in_a_pool_that_does_not_place_by_hello()
    print("test_the_vm_slots_and_image_a_hello_reported_reach_the_placer_in_a_pool_that_does_not_place_by_hello: PASS")
    test_the_vm_mounts_a_hello_reported_reach_the_placer_in_a_pool_that_does_not_place_by_hello()
    print("test_the_vm_mounts_a_hello_reported_reach_the_placer_in_a_pool_that_does_not_place_by_hello: PASS")
    test_the_pools_value_stays_where_the_pool_and_the_hello_both_name_a_key()
    print("test_the_pools_value_stays_where_the_pool_and_the_hello_both_name_a_key: PASS")
    test_a_host_that_says_hello_again_is_placed_by_its_latest_hello()
    print("test_a_host_that_says_hello_again_is_placed_by_its_latest_hello: PASS")
    test_a_host_that_reports_no_arch_is_no_node_of_the_scheduler()
    print("test_a_host_that_reports_no_arch_is_no_node_of_the_scheduler: PASS")
    test_the_listing_places_a_host_by_its_hello_only_in_a_pool_that_places_by_it()
    print("test_the_listing_places_a_host_by_its_hello_only_in_a_pool_that_places_by_it: PASS")
    test_the_placer_is_told_the_hosts_accelerator_facts_in_any_pool()
    print("test_the_placer_is_told_the_hosts_accelerator_facts_in_any_pool: PASS")
    test_a_host_is_placed_by_the_os_version_it_reports_in_every_pool()
    print("test_a_host_is_placed_by_the_os_version_it_reports_in_every_pool: PASS")
