# =============================================================================
# test_providers_down.mojo: the mount providers a host's agent reports down
# (`Heartbeat.providers_down`), as the registry holds them for the placer: a
# beat's list replaces the one held, a beat without one keeps it, a late beat
# changes nothing, and a hello ends it. The registry is driven directly, on a
# manual clock, with hand-built heartbeats.
#
# The port of crates/js-registry/tests/providers_down.rs: every test. The
# registry answers an `OrderedMap` of sorted lists where Rust answers a
# `BTreeMap` of sets.
#
# Catches: a list merged into the held one instead of replacing it, a beat
# without the field read as "none down", a late beat that brings an older list
# back, a report that outlives its session, and a list taken from a refused beat.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_registry import OrderedMap
from js_registry.testing import Fixture, cred, fixture, host
from js_types import HostId
from js_wire import Heartbeat


def saying(fx: Fixture, epoch: UInt64, seq: UInt64, down: Optional[List[String]]) -> Heartbeat:
    """A beat of host `a` in `epoch` with the sequence number `seq` and the
    list `down` (none: the field left out)."""
    var beat = fx.heartbeat("a", epoch)
    beat.seq = Optional[UInt64](seq)
    beat.providers_down = down.copy()
    return beat^


def names(*texts: String) -> List[String]:
    var out = List[String]()
    for text in texts:
        out.append(text)
    return out^


def assert_held(fx: Fixture, expected: List[String], label: String) raises:
    """The registry holds exactly `expected` down, for host `a` alone."""
    var held = fx.registry.providers_down()
    if len(expected) == 0:
        assert_equal(len(held), 0, label)
        return
    assert_equal(len(held), 1, label)
    assert_true(held.key_at(0) == host("a"), label)
    var got = held.value_at(0)
    assert_equal(len(got), len(expected), label)
    for i in range(len(got)):
        assert_equal(got[i], expected[i], label)


# (ported)
def test_a_beat_s_list_replaces_the_held_one_until_a_hello() raises:
    var fx = fixture(2)
    var epoch = fx.join("a", "t")
    assert_held(fx, names(), "at the join")

    var seqs = List[UInt64]()
    var sent = List[Optional[List[String]]]()
    var expected = List[List[String]]()
    seqs.append(1)
    sent.append(Optional[List[String]](names("tierstore")))
    expected.append(names("tierstore"))
    seqs.append(2)
    sent.append(Optional[List[String]]())
    expected.append(names("tierstore"))
    seqs.append(1)
    sent.append(Optional[List[String]](names("cache")))
    expected.append(names("tierstore"))
    seqs.append(3)
    sent.append(Optional[List[String]](names("cache", "tierstore")))
    expected.append(names("cache", "tierstore"))
    seqs.append(4)
    sent.append(Optional[List[String]](names()))
    expected.append(names())
    seqs.append(5)
    sent.append(Optional[List[String]](names("tierstore")))
    expected.append(names("tierstore"))
    for i in range(len(seqs)):
        var beat = saying(fx, epoch, seqs[i], sent[i].copy())
        _ = fx.registry.heartbeat(beat, cred("t"))
        assert_held(fx, expected[i], String(seqs[i]))
    fx.pass_grace()
    _ = fx.join("a", "t")
    assert_held(fx, names(), "after a hello")


# (ported)
def test_a_refused_beat_changes_no_report() raises:
    var fx = fixture(2)
    var first = fx.join("a", "t")
    var beat = saying(fx, first, 1, Optional[List[String]](names("tierstore")))
    _ = fx.registry.heartbeat(beat, cred("t"))
    fx.pass_grace()
    var second = fx.join("a", "t")
    var late = saying(fx, first, 2, Optional[List[String]](names("tierstore")))
    _ = fx.refused_beat(late, cred("t"))
    assert_held(fx, names(), "after the refused beat")
    var next = saying(fx, second, 1, Optional[List[String]](names("cache")))
    _ = fx.registry.heartbeat(next, cred("t"))
    assert_held(fx, names("cache"), "after the next beat")


def test_an_empty_registry_holds_nothing_down() raises:
    """Mojo-only: no host, no report."""
    var fx = fixture(2)
    assert_equal(len(fx.registry.providers_down()), 0)


def main() raises:
    test_a_beat_s_list_replaces_the_held_one_until_a_hello()
    test_a_refused_beat_changes_no_report()
    test_an_empty_registry_holds_nothing_down()
    print("test_providers_down: PASS")
