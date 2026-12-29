# Ported from crates/js-registry/tests/placed_by_hello.rs: the tests that follow a host's latest hello (its memory
# cap, its swap facts) and the keys the agent of a joined pool's Mac reported, as the placer is told them. The tests
# that ask the engine of the placer where a request is placed (`placed_on`, `js_sched_placer::map`) wait for the
# placer step (J13).

from std.testing import assert_equal, assert_true

from js_caps import FLAG_SET, LOCAL_MOUNTS, UNIX_SOCKETS
from js_registry import PoolConfig
from js_registry.testing import Told, check_lines, class_, config, cred, fixture_of, hello, provider_id, resources
from js_types import ExecMode, Shape, TextMap
from js_wire import Hello


def plain() -> PoolConfig:
    """A pool of up to four hosts of 4 cores and 8 GiB, no capability, that places each host on its own shape."""
    var floor = Shape.new(resources(4000, UInt64(8) << 30, 0, Optional[String]()), TextMap())
    return PoolConfig.new(provider_id("builders"), class_(), floor^, 4)


def same(a: Optional[String], b: Optional[String]) -> Bool:
    """Whether the two options are both empty or hold the same text."""
    if a and b:
        return a.value() == b.value()
    return not a and not b


# (ported)
def test_a_host_is_placed_by_the_memory_cap_its_latest_hello_reports_in_every_pool() raises:
    var fx = fixture_of(plain())
    var told = Told(fx.placer)
    var cap = String(UInt64(16) << 30)
    var capped = hello("a")
    _ = capped.capabilities.insert("memory-cap-bytes", cap)
    var hellos = List[Hello]()
    hellos.append(hello("a"))
    hellos.append(capped^)
    hellos.append(hello("a"))
    for i in range(3):
        fx.pass_grace()
        _ = fx.hello(hellos[i], cred("t"))
        var expected = Optional[String]()
        var line = String("up a 8000 ")
        if i == 1:
            expected = Optional[String](cap)
            line = "up a 8000 memory-cap-bytes=" + cap
        var said = told.said()
        assert_equal(len(said), 1)
        assert_equal(said[0], line)
        var placed = fx.registry.hosts()[0].placement_shape()
        assert_true(same(placed.capabilities().get("memory-cap-bytes"), expected))


def with_swap(swap: UInt64, zswap: Bool) -> Hello:
    """A hello of `a` that reports `swap` bytes of swap and whether zswap is on."""
    var said = hello("a")
    said.swap_bytes = Optional[UInt64](swap)
    said.zswap = Optional[Bool](zswap)
    return said^


# (ported)
def test_a_host_is_placed_by_the_swap_facts_its_latest_hello_reports_in_every_pool() raises:
    var fx = fixture_of(plain())
    var told = Told(fx.placer)
    var swap = "68719476736"
    var hellos = List[Hello]()
    hellos.append(hello("a"))
    hellos.append(with_swap(UInt64(64) << 30, True))
    hellos.append(with_swap(UInt64(64) << 30, False))
    hellos.append(hello("a"))
    var lines_told = List[String]()
    lines_told.append("up a 8000 ")
    lines_told.append("up a 8000 swap-bytes=" + swap + ",zswap=true")
    lines_told.append("up a 8000 swap-bytes=" + swap)
    lines_told.append("up a 8000 ")
    var swaps = List[Optional[String]]()
    swaps.append(Optional[String]())
    swaps.append(Optional[String](swap))
    swaps.append(Optional[String](swap))
    swaps.append(Optional[String]())
    var zswaps = List[Optional[String]]()
    zswaps.append(Optional[String]())
    zswaps.append(Optional[String]("true"))
    zswaps.append(Optional[String]())
    zswaps.append(Optional[String]())
    for i in range(4):
        fx.pass_grace()
        _ = fx.hello(hellos[i], cred("t"))
        var said = told.said()
        assert_equal(len(said), 1)
        assert_equal(said[0], lines_told[i])
        var placed = fx.registry.hosts()[0].placement_shape()
        assert_true(same(placed.capabilities().get("swap-bytes"), swaps[i]))
        assert_true(same(placed.capabilities().get("zswap"), zswaps[i]))


def mac(host: String, keys: List[String]) -> Hello:
    """The hello of a Mac whose agent runs native jobs and reports `keys` beside, each `true`."""
    var said = hello(host)
    _ = said.capabilities.insert("runtime", "sandbox-exec")
    _ = said.capabilities.insert("exec", "sandbox-exec")
    for key in keys:
        _ = said.capabilities.insert(key, String(FLAG_SET))
    return said^


# (ported)
def test_the_placer_of_a_joined_pool_is_told_the_keys_each_mac_reported() raises:
    var fx = fixture_of(config(4).with_exec(ExecMode.SandboxExec))
    var told = Told(fx.placer)
    var both = List[String]()
    both.append(String(UNIX_SOCKETS))
    both.append(String(LOCAL_MOUNTS))
    var mounts = List[String]()
    mounts.append(String(LOCAL_MOUNTS))
    _ = fx.hello(mac("a", both), cred("t"))
    _ = fx.hello(mac("b", mounts), cred("t"))
    _ = fx.hello(mac("c", List[String]()), cred("t"))
    var pool = "arch=arm64,exec=sandbox-exec"
    var want = List[String]()
    want.append("up a 8000 " + pool + ",local-mounts=true,os=macos,unix-sockets=true")
    want.append("up b 8000 " + pool + ",local-mounts=true,os=macos")
    want.append("up c 8000 " + pool + ",os=macos")
    check_lines(told.said(), want)


def main() raises:
    test_a_host_is_placed_by_the_memory_cap_its_latest_hello_reports_in_every_pool()
    print("test_a_host_is_placed_by_the_memory_cap_its_latest_hello_reports_in_every_pool: PASS")
    test_a_host_is_placed_by_the_swap_facts_its_latest_hello_reports_in_every_pool()
    print("test_a_host_is_placed_by_the_swap_facts_its_latest_hello_reports_in_every_pool: PASS")
    test_the_placer_of_a_joined_pool_is_told_the_keys_each_mac_reported()
    print("test_the_placer_of_a_joined_pool_is_told_the_keys_each_mac_reported: PASS")
