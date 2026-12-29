# =============================================================================
# test_host_swap.mojo: the host's swap as the registry lists it: the size its
# hello gave, kept for the session until a heartbeat reports another, and the
# swap in use of its latest reading, kept beside the scheduler's load with that
# reading. The swap facts a heartbeat reports after the hello
# (`Heartbeat.swap_bytes`, `Heartbeat.zswap`): a beat that changes them gives
# the host a new claim, the listing shows it, and the placer is told the host's
# new shape (`Placer.host_reshaped`) before it hears the beat; a beat that
# changes nothing, and a late beat, tell it nothing.
#
# The port of crates/js-registry/tests/host_swap.rs: every test. Difference:
# the placer is `TestPlacer`, whose `said()` lists `reshaped <host> <swap>
# <zswap> <memory>GiB` and `heard <host> <seq>` lines (`heard a -` for a beat
# with no load), and the "default reshape" test uses the same placer, as a
# Mojo placer has no default to leave in place (the trait's own default is
# covered by test_placer).
#
# Catches: a size dropped between the hello and the listing, a figure that
# outlives its reading, a reshape told on every beat or not at all, a late beat
# that takes a host back to an older reading's facts, and a beat with one fact
# that drops the other.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_registry import HostView
from js_registry.testing import Fixture, cred, fixture, hello, host_view
from js_wire import Hello
from js_wire import NodeLoad as Wire
from js_wire.limits import MAX_MEMORY_BYTES

comptime GIB: UInt64 = UInt64(1) << 30


def wire(seq: UInt64, swapped: Optional[UInt64]) -> Wire:
    var out = Wire(seq, 1_000_000 + seq, 0, UInt64(1) << 20)
    out.host_swap_used_bytes = swapped
    return out^


def beat_with(fx: Fixture, epoch: UInt64, load: Optional[Wire]) raises:
    var beat = fx.heartbeat("a", epoch)
    beat.load = load.copy()
    _ = fx.registry.heartbeat(beat, cred("t"))


def view(fx: Fixture) raises -> HostView:
    return host_view(fx, "a")


def said(swap: Optional[UInt64]) -> Hello:
    var out = hello("a")
    out.swap_bytes = swap
    return out^


def same(a: Optional[UInt64], b: Optional[UInt64]) -> Bool:
    if a and b:
        return a.value() == b.value()
    return not a and not b


# (ported)
def test_the_swap_size_is_the_last_hellos() raises:
    var fx = fixture(1)
    _ = fx.hello(said(Optional[UInt64](32 * GIB)), cred("t"))
    assert_true(same(view(fx).swap_bytes, Optional[UInt64](32 * GIB)))
    fx.pass_grace()
    assert_true(same(view(fx).swap_bytes, Optional[UInt64](32 * GIB)), "a lost host")
    _ = fx.hello(said(Optional[UInt64](0)), cred("t"))
    assert_true(same(view(fx).swap_bytes, Optional[UInt64](0)))
    fx.pass_grace()
    _ = fx.hello(said(Optional[UInt64]()), cred("t"))
    assert_true(same(view(fx).swap_bytes, Optional[UInt64]()))


# (ported)
def test_the_swap_in_use_follows_the_latest_reading() raises:
    var fx = fixture(1)
    var a = fx.join("a", "t")
    assert_true(same(view(fx).host_swap_used_bytes, Optional[UInt64]()))
    beat_with(fx, a, Optional[Wire](wire(5, Optional[UInt64](3 * GIB))))
    assert_true(same(view(fx).host_swap_used_bytes, Optional[UInt64](3 * GIB)))
    beat_with(fx, a, Optional[Wire](wire(4, Optional[UInt64](9))))
    assert_true(same(view(fx).host_swap_used_bytes, Optional[UInt64](3 * GIB)))
    beat_with(fx, a, Optional[Wire](wire(6, Optional[UInt64](0))))
    assert_true(same(view(fx).host_swap_used_bytes, Optional[UInt64](0)))
    beat_with(fx, a, Optional[Wire](wire(7, Optional[UInt64]())))
    assert_equal(view(fx).load.value().seq, UInt64(7))
    assert_true(same(view(fx).host_swap_used_bytes, Optional[UInt64]()))
    beat_with(fx, a, Optional[Wire](wire(8, Optional[UInt64](4))))
    beat_with(fx, a, Optional[Wire]())
    assert_false(Bool(view(fx).load))
    assert_true(same(view(fx).host_swap_used_bytes, Optional[UInt64]()))
    beat_with(fx, a, Optional[Wire](wire(9, Optional[UInt64](5))))
    assert_true(same(view(fx).host_swap_used_bytes, Optional[UInt64](5)))
    var over = MAX_MEMORY_BYTES + 1
    beat_with(fx, a, Optional[Wire](wire(10, Optional[UInt64](over))))
    assert_false(Bool(view(fx).load))
    assert_true(same(view(fx).host_swap_used_bytes, Optional[UInt64]()))


# (ported)
def test_a_lost_host_lists_no_swap_in_use() raises:
    var fx = fixture(1)
    var a = fx.join("a", "t")
    beat_with(fx, a, Optional[Wire](wire(3, Optional[UInt64](2))))
    fx.pass_grace()
    assert_true(same(view(fx).host_swap_used_bytes, Optional[UInt64]()))
    beat_with(fx, a, Optional[Wire](wire(3, Optional[UInt64](2))))
    assert_true(same(view(fx).host_swap_used_bytes, Optional[UInt64](2)))


def joined() raises -> Tuple[Fixture, UInt64]:
    """A pool with host `a` admitted by a hello that says 8 GiB of swap and
    zswap off: the fixture and the session's epoch."""
    var fx = fixture(4)
    var claim = hello("a")
    claim.swap_bytes = Optional[UInt64](8 * GIB)
    claim.zswap = Optional[Bool](False)
    var epoch = fx.hello(claim, cred("t")).epoch
    _ = fx.placer.said()
    return (fx^, epoch)


def beat(fx: Fixture, epoch: UInt64, seq: UInt64, swap: Optional[UInt64], zswap: Optional[Bool]) raises:
    """A beat of `a` with the sequence `seq` reporting `swap` and `zswap`."""
    var message = fx.heartbeat("a", epoch)
    message.seq = Optional[UInt64](seq)
    message.swap_bytes = swap
    message.zswap = zswap
    _ = fx.registry.heartbeat(message, cred("t"))


def listed(fx: Fixture) raises -> String:
    """The swap facts of the claim `a` is listed by, and its swap size, as one
    line `<swap-bytes> <zswap> <size>` with `-` for a missing one."""
    var v = view(fx)
    var caps = v.placement_shape().capabilities()
    var size = String("-")
    if v.swap_bytes:
        size = String(v.swap_bytes.value())
    return caps.get("swap-bytes").or_else("-") + " " + caps.get("zswap").or_else("-") + " " + size


def lines(*texts: String) -> List[String]:
    var out = List[String]()
    for text in texts:
        out.append(text)
    return out^


def assert_said(fx: Fixture, expected: List[String]) raises:
    var got = fx.placer.said()
    assert_equal(len(got), len(expected))
    for i in range(len(got)):
        assert_equal(got[i], expected[i])


# (ported)
def test_a_beat_that_changes_the_swap_facts_reshapes_the_host_once() raises:
    var made = joined()
    ref fx = made[0]
    var epoch = made[1]
    assert_equal(listed(fx), "8589934592 - 8589934592")
    beat(fx, epoch, 1, Optional[UInt64](64 * GIB), Optional[Bool](True))
    assert_said(fx, lines("reshaped a 68719476736 true 16GiB", "heard a -"))
    var big = String("68719476736 true 68719476736")
    assert_equal(listed(fx), big)
    beat(fx, epoch, 2, Optional[UInt64](64 * GIB), Optional[Bool](True))
    beat(fx, epoch, 3, Optional[UInt64](), Optional[Bool]())
    assert_said(fx, lines("heard a -", "heard a -"))
    assert_equal(listed(fx), big)


# (ported)
def test_a_late_beat_changes_no_swap_fact_and_one_fact_keeps_the_other() raises:
    var made = joined()
    ref fx = made[0]
    var epoch = made[1]
    beat(fx, epoch, 4, Optional[UInt64](), Optional[Bool](True))
    var on = String("8589934592 true 8589934592")
    assert_equal(listed(fx), on)
    _ = fx.placer.said()
    beat(fx, epoch, 3, Optional[UInt64](0), Optional[Bool](False))
    assert_said(fx, lines("heard a -"))
    assert_equal(listed(fx), on)


# (ported)
def test_a_placer_with_no_reshape_of_its_own_takes_the_beat() raises:
    var fx = fixture(4)
    var epoch = fx.join("a", "t")
    beat(fx, epoch, 1, Optional[UInt64](64 * GIB), Optional[Bool](True))
    assert_equal(listed(fx), "68719476736 true 68719476736")


def main() raises:
    test_the_swap_size_is_the_last_hellos()
    test_the_swap_in_use_follows_the_latest_reading()
    test_a_lost_host_lists_no_swap_in_use()
    test_a_beat_that_changes_the_swap_facts_reshapes_the_host_once()
    test_a_late_beat_changes_no_swap_fact_and_one_fact_keeps_the_other()
    test_a_placer_with_no_reshape_of_its_own_takes_the_beat()
    print("test_host_swap: PASS")
