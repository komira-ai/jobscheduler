# =============================================================================
# test_reported_capacity.mojo: a host's capacity is what it reports: a hello is
# never refused for reporting less or more CPU, memory, disk or GPUs than the
# pool's `[shape]`, and the host is booked on each at what it reports (GPUs only
# where the host can serve them). Only its capabilities (and the class of the
# GPUs it is booked) are held to the pool's.
#
# The port of crates/js-registry/tests/reported_capacity.rs: every test. The
# placer that writes down each shape is `TestPlacer`, whose `ups` and
# `up_shapes` list the hosts and shapes it was told, in order.
#
# Catches: a floor that refuses a node for a lost DIMM, a host admitted but
# booked at the pool's numbers, a booking clamped on one dimension, a pool shape
# kept as a ceiling, GPUs booked on a host whose containers cannot reach them, a
# GPU count held as a floor, a booking kept from the first hello, a row path that
# places at the pool's numbers, and a restored host never rebooked.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_registry import Adopted, Binding, ConfigError, NodeSession, PoolConfig, Refusal, ShapeFault
from js_registry.testing import (
    ARCH,
    Fixture,
    class_,
    cred,
    fixture_of,
    hello,
    host,
    map,
    provider_id,
    taint_of,
)
from js_types import ExecMode, Resources, Shape
from js_wire import Hello, Phase, Taint

comptime GIB: UInt64 = UInt64(1) << 30

# The memory the pool's `[shape]` lists: 250 GiB, as `memory_bytes = 268435456000`.
comptime POOL_MEMORY: UInt64 = 250 * GIB

# The memory a host reports once it has lost a DIMM: 240 GiB.
comptime REPORTED_MEMORY: UInt64 = 240 * GIB


def os_arch() -> List[Tuple[String, String]]:
    var pairs = List[Tuple[String, String]]()
    pairs.append(("os", "macos"))
    pairs.append(("arch", String(ARCH)))
    return pairs^


def big_pool() raises -> PoolConfig:
    """A macOS pool on `ARCH` of 64 cores, `POOL_MEMORY`, 4 GPUs of class
    `nvidia-a100` and 500 GiB of disk."""
    var resources = Resources.new(64_000, POOL_MEMORY, 4, Optional[String]("nvidia-a100")).with_disk_bytes(500 * GIB)
    var shape = Shape.new(resources^, map(os_arch()))
    return PoolConfig.new(provider_id("builders"), class_(), shape^, 8)


def reporting(name: String, cpu_millis: UInt64, memory_bytes: UInt64, gpus: UInt64, disk_bytes: UInt64) -> Hello:
    """A hello for `name` reporting the counts given, GPUs of class
    `nvidia-a100`, with the pool's capabilities."""
    var claim = hello(name)
    claim.shape.cpu_millis = cpu_millis
    claim.shape.memory_bytes = memory_bytes
    claim.shape.gpus = gpus
    claim.shape.gpu_class = Optional[String]("nvidia-a100") if gpus > 0 else Optional[String]()
    claim.shape.disk_bytes = disk_bytes
    return claim^


def listed(fx: Fixture, name: String) raises -> Resources:
    """The resources `fx` lists `name` at (`HostView.shape`)."""
    var hosts = fx.registry.hosts()
    for view in hosts:
        if view.id == host(name):
            return view.shape.resources().copy()
    raise Error("no such host " + name)


def memory_told(fx: Fixture) -> List[UInt64]:
    """The memory of every shape the placer was told, in order."""
    var out = List[UInt64]()
    for shape in fx.placer.up_shapes():
        out.append(shape.resources().memory_bytes())
    return out^


def last_told(fx: Fixture, name: String) raises -> Resources:
    """The last shape the placer was told for `name`."""
    var ups = fx.placer.ups()
    var shapes = fx.placer.up_shapes()
    var at = len(ups)
    while at > 0:
        at -= 1
        if ups[at] == host(name):
            return shapes[at].resources().copy()
    raise Error("the placer was told of no host " + name)


def counts_of(resources: Resources) -> Tuple[UInt64, UInt64, UInt64, UInt64]:
    return (resources.cpu_millis(), resources.memory_bytes(), resources.gpus(), resources.disk_bytes())


# (ported)
def test_a_host_reporting_240_gib_in_a_250_gib_pool_is_admitted_and_booked_at_240() raises:
    assert_equal(POOL_MEMORY, UInt64(268_435_456_000))
    var fx = fixture_of(big_pool())
    var node = reporting("node-01", 64_000, REPORTED_MEMORY, 4, 500 * GIB)
    _ = fx.hello(node, cred("t"))
    var told = memory_told(fx)
    assert_equal(len(told), 1)
    assert_equal(told[0], REPORTED_MEMORY)
    var hosts = fx.registry.hosts()
    ref view = hosts[0]
    assert_equal(view.shape.resources().memory_bytes(), REPORTED_MEMORY)
    assert_equal(view.memory.configured_bytes(), REPORTED_MEMORY)
    assert_equal(view.memory.bookable_bytes(), REPORTED_MEMORY)
    var placed = view.placement_shape()
    assert_equal(placed.resources().memory_bytes(), REPORTED_MEMORY)
    assert_equal(view.claim.value().resources().memory_bytes(), REPORTED_MEMORY)


# (ported)
def test_each_count_is_booked_at_what_the_host_reports() raises:
    var fx = fixture_of(big_pool())
    var names = List[String]()
    var reports = List[Tuple[UInt64, UInt64, UInt64, UInt64]]()
    names.append("cpu")
    reports.append((UInt64(48_000), POOL_MEMORY, UInt64(4), 500 * GIB))
    names.append("gpus")
    reports.append((UInt64(64_000), POOL_MEMORY, UInt64(2), 500 * GIB))
    names.append("disk")
    reports.append((UInt64(64_000), POOL_MEMORY, UInt64(4), 100 * GIB))
    names.append("all")
    reports.append((UInt64(8000), 16 * GIB, UInt64(1), GIB))
    names.append("more")
    reports.append((UInt64(128_000), 1024 * GIB, UInt64(8), 2000 * GIB))
    for i in range(len(names)):
        var name = names[i]
        var report = reports[i]
        _ = fx.hello(reporting(name, report[0], report[1], report[2], report[3]), cred("t"))
        var resources = listed(fx, name)
        var counts = counts_of(resources)
        assert_equal(counts[0], report[0], name)
        assert_equal(counts[1], report[1], name)
        assert_equal(counts[2], report[2], name)
        assert_equal(counts[3], report[3], name)
        assert_equal(resources.gpu_class().value(), "nvidia-a100", name)
        assert_true(last_told(fx, name) == resources, name)


# (ported)
def test_a_host_reporting_more_than_the_shape_is_booked_at_its_report() raises:
    var fx = fixture_of(big_pool())
    var node = reporting("big", 128_000, 2 * POOL_MEMORY, 8, 1000 * GIB)
    _ = fx.hello(node, cred("t"))
    var resources = listed(fx, "big")
    assert_equal(resources.cpu_millis(), UInt64(128_000))
    assert_equal(resources.memory_bytes(), 2 * POOL_MEMORY)
    assert_equal(resources.gpus(), UInt64(8))
    assert_equal(resources.gpu_class().value(), "nvidia-a100")
    assert_equal(resources.disk_bytes(), 1000 * GIB)
    assert_true(last_told(fx, "big") == resources)
    var hosts = fx.registry.hosts()
    assert_equal(hosts[0].memory.configured_bytes(), 2 * POOL_MEMORY)
    assert_equal(hosts[0].memory.bookable_bytes(), 2 * POOL_MEMORY)


# (ported)
def test_a_container_host_is_booked_its_gpus_only_with_the_gpu_toolkit() raises:
    var resources = Resources.new(64_000, POOL_MEMORY, 0, Optional[String]())
    var shape = Shape.new(resources^, map(os_arch()))
    var pool = PoolConfig.new(provider_id("builders"), class_(), shape^, 8).with_exec(ExecMode.Container)
    var fx = fixture_of(pool^)
    var bare = reporting("bare", 64_000, POOL_MEMORY, 2, 0)
    _ = bare.capabilities.insert("runtime", "container")
    _ = fx.hello(bare, cred("t"))
    var booked = listed(fx, "bare")
    assert_equal(booked.gpus(), UInt64(0))
    assert_false(Bool(booked.gpu_class()))
    var toolkit = reporting("toolkit", 64_000, POOL_MEMORY, 2, 0)
    _ = toolkit.capabilities.insert("runtime", "container")
    _ = toolkit.capabilities.insert("gpu-toolkit", "true")
    _ = fx.hello(toolkit, cred("t"))
    var served = listed(fx, "toolkit")
    assert_equal(served.gpus(), UInt64(2))
    assert_equal(served.gpu_class().value(), "nvidia-a100")


# (ported)
def test_fewer_gpus_join_and_another_gpu_class_is_refused() raises:
    var fx = fixture_of(big_pool())
    _ = fx.hello(reporting("cpu-only", 64_000, POOL_MEMORY, 0, 500 * GIB), cred("t"))
    var resources = listed(fx, "cpu-only")
    assert_equal(resources.gpus(), UInt64(0))
    assert_false(Bool(resources.gpu_class()))
    var other = reporting("h100", 64_000, POOL_MEMORY, 4, 500 * GIB)
    other.shape.gpu_class = Optional[String]("nvidia-h100")
    var refused = fx.refused_hello(other, cred("t"))
    assert_true(refused == Refusal.ShapeNotAccepted(ShapeFault.BelowFloor))
    assert_equal(refused.reason().value(), "below-floor")
    var hosts = fx.registry.hosts()
    assert_equal(len(hosts), 1)
    assert_true(hosts[0].id == host("cpu-only"))


# (ported)
def test_a_host_whose_report_shrinks_is_booked_at_the_new_report() raises:
    var fx = fixture_of(big_pool())
    _ = fx.hello(reporting("node-01", 64_000, POOL_MEMORY, 4, 500 * GIB), cred("t"))
    fx.pass_grace()
    _ = fx.hello(reporting("node-01", 64_000, REPORTED_MEMORY, 4, 500 * GIB), cred("t"))
    assert_equal(listed(fx, "node-01").memory_bytes(), REPORTED_MEMORY)
    fx.pass_grace()
    _ = fx.hello(reporting("node-01", 64_000, POOL_MEMORY, 4, 500 * GIB), cred("t"))
    assert_equal(listed(fx, "node-01").memory_bytes(), POOL_MEMORY)
    var told = memory_told(fx)
    assert_equal(len(told), 3)
    assert_equal(told[0], POOL_MEMORY)
    assert_equal(told[1], REPORTED_MEMORY)
    assert_equal(told[2], POOL_MEMORY)


# (ported)
def test_a_row_booked_at_the_pool_shape_is_placed_at_its_claim() raises:
    var fx = fixture_of(big_pool())
    var booked = big_pool().shape().copy()
    var claim = reporting("node-01", 64_000, REPORTED_MEMORY, 4, 500 * GIB).to_shape()
    var placed = fx.registry.placement_shape_in("builders", booked, Optional[Shape](claim^)).value().copy()
    assert_equal(placed.resources().memory_bytes(), REPORTED_MEMORY)
    var larger = reporting("node-02", 96_000, 500 * GIB, 4, 500 * GIB).to_shape()
    var bigger = fx.registry.placement_shape_in("builders", booked, Optional[Shape](larger^)).value().copy()
    assert_equal(bigger.resources().memory_bytes(), 500 * GIB)
    assert_equal(bigger.resources().cpu_millis(), UInt64(96_000))
    var unclaimed = fx.registry.placement_shape_in("builders", booked, Optional[Shape]())
    assert_true(unclaimed.value().resources() == booked.resources())
    assert_false(Bool(fx.registry.placement_shape_in("other", booked, Optional[Shape]())))


def session_of(claim: Optional[Shape]) raises -> NodeSession:
    return NodeSession(
        epoch=1,
        session=Optional[List[UInt8]](),
        pool="builders",
        claim=claim.copy(),
        labels=map(List[Tuple[String, String]]()),
        phase=Phase.Serving,
        agent_process=Optional[String](),
        agent_version=Optional[String](),
        swap_bytes=Optional[UInt64](),
        agent_start_secs=Optional[UInt64](),
        silent_for=0,
        binding=Optional[Binding](Binding(cred("t"), None)),
    )


# (ported)
def test_an_adopted_session_is_booked_at_the_claim_its_row_keeps() raises:
    var fx = fixture_of(big_pool())
    var claim = reporting("node-01", 64_000, REPORTED_MEMORY, 4, 500 * GIB).to_shape()
    var adopted = fx.registry.adopt(host("node-01"), session_of(Optional[Shape](claim^)))
    assert_true(adopted == Adopted.Installed)
    assert_equal(listed(fx, "node-01").memory_bytes(), REPORTED_MEMORY)
    assert_equal(last_told(fx, "node-01").memory_bytes(), REPORTED_MEMORY)
    var larger = reporting("node-02", 96_000, 500 * GIB, 4, 500 * GIB).to_shape()
    adopted = fx.registry.adopt(host("node-02"), session_of(Optional[Shape](larger^)))
    assert_true(adopted == Adopted.Installed)
    assert_equal(listed(fx, "node-02").memory_bytes(), 500 * GIB)
    assert_equal(last_told(fx, "node-02").cpu_millis(), UInt64(96_000))
    adopted = fx.registry.adopt(host("unclaimed"), session_of(Optional[Shape]()))
    assert_true(adopted == Adopted.Installed)
    assert_true(listed(fx, "unclaimed") == big_pool().shape().resources())


# (ported)
def test_a_restored_host_is_booked_at_what_its_first_hello_reports() raises:
    var fx = fixture_of(big_pool())
    var binding = Binding(cred("t"), None).with_taint(Optional[Taint](taint_of("restored")))
    fx.registry.restore_tainted(host("node-01"), binding^)
    assert_equal(listed(fx, "node-01").memory_bytes(), POOL_MEMORY)
    var node = reporting("node-01", 64_000, REPORTED_MEMORY, 4, 500 * GIB)
    _ = fx.hello(node, cred("t"))
    assert_equal(listed(fx, "node-01").memory_bytes(), REPORTED_MEMORY)


def main() raises:
    test_a_host_reporting_240_gib_in_a_250_gib_pool_is_admitted_and_booked_at_240()
    test_each_count_is_booked_at_what_the_host_reports()
    test_a_host_reporting_more_than_the_shape_is_booked_at_its_report()
    test_a_container_host_is_booked_its_gpus_only_with_the_gpu_toolkit()
    test_fewer_gpus_join_and_another_gpu_class_is_refused()
    test_a_host_whose_report_shrinks_is_booked_at_the_new_report()
    test_a_row_booked_at_the_pool_shape_is_placed_at_its_claim()
    test_an_adopted_session_is_booked_at_the_claim_its_row_keeps()
    test_a_restored_host_is_booked_at_what_its_first_hello_reports()
    print("test_reported_capacity: PASS")
