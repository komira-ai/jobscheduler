# =============================================================================
# test_cordon.mojo: the cordon of a host: it keeps new jobs off a host that is
# live, renews and lifts, lapses by itself, is kept in the bindings a caller
# persists, and is not forgotten with a silent host.
#
# The port of crates/js-registry/tests/cordon.rs: every test. Differences: a
# `Duration` is `UInt64` nanoseconds, and a time is compared as its
# milliseconds (`stamp`).
#
# Catches: a cordon that is not read when the hosts are listed, one that never
# ends, a renew that shortens, a holder that lifts another's cordon, a restart
# that lifts a cordon or puts back one that is over.
# =============================================================================

from std.os import abort
from std.testing import assert_equal, assert_false, assert_true


from js_registry import Binding, MIN_LOST_RETENTION_MS, NotHeld, OrderedMap, OwnHost
from js_registry.testing import Fixture, config, cred, fixture, fixture_of, hello, host, stamp
from js_types import CordonHolder, HostId, Timestamp
from js_types.cordon import Asker, Cordon
from js_wire import DEFAULT_GRACE_MS, HeldRun, HeldState


def secs(n: UInt64) -> UInt64:
    return n * 1_000_000_000


def live_for(fx: Fixture, n: UInt64) raises:
    """Lets `n` seconds pass in steps of five, host `a` (epoch 1) heartbeating
    at each, so that it stays live."""
    for _ in range(Int(n // 5)):
        fx.advance_ms(5_000)
        fx.beat("a", 1)


def own(fx: Fixture, name: String) raises -> OwnHost:
    var read = fx.registry.own_host(host(name))
    if not read:
        raise Error("the registry holds no host " + name)
    return read.value().copy()


def until(fx: Fixture, name: String) raises -> String:
    return stamp(own(fx, name).cordon_until)


def listed_until(fx: Fixture) -> String:
    var hosts = fx.registry.hosts()
    return stamp(hosts[0].cordon_until)


def holder(name: String) -> CordonHolder:
    try:
        return CordonHolder.new(name)
    except:
        abort("test_cordon: a valid cordon holder")


def by(name: String) -> Asker:
    return Asker.Holder(holder(name))


def holder_of(fx: Fixture, name: String) raises -> String:
    var held = own(fx, name).cordon_holder.copy()
    if held:
        return held.value().as_str()
    return String("-")


def left(n: UInt64) -> Cordon[UInt64]:
    return Cordon[UInt64](until=secs(n), holder=Optional[CordonHolder](holder("run-m")))


def not_held_cordon(fx: Fixture, name: String) raises -> Bool:
    try:
        _ = fx.registry.cordon(host(name), secs(5), Asker.Unnamed())
    except e:
        return e == NotHeld()
    return False


def not_held_uncordon(fx: Fixture, name: String) raises -> Bool:
    try:
        _ = fx.registry.uncordon(host(name), Optional[CordonHolder]())
    except e:
        return e == NotHeld()
    return False


def not_held_set(fx: Fixture, name: String) raises -> Bool:
    try:
        _ = fx.registry.set_cordon(host(name), Optional[Cordon[UInt64]]())
    except e:
        return e == NotHeld()
    return False


# (ported) A cordon shows until it lapses, then not, with no further call.
def test_a_cordoned_host_shows_its_cordon_until_it_lapses() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    var placed = fx.registry.cordon(host("a"), secs(60), Asker.Unnamed())
    assert_true(placed.placed)
    assert_equal(stamp(placed.host.cordon_until), "1060000")
    assert_equal(stamp(placed.host.host.cordon_until), "1060000")
    assert_equal(listed_until(fx), "1060000")
    live_for(fx, 55)
    assert_equal(listed_until(fx), "1060000")
    live_for(fx, 10)
    assert_equal(until(fx, "a"), "none")
    assert_equal(listed_until(fx), "none")


# (ported) A cordon cuts nothing and survives the end of the work.
def test_a_cordon_leaves_the_runs_it_finds_and_outlives_them() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    var listing = fx.heartbeat("a", 1)
    listing.held.append(HeldRun("r1", HeldState.Running))
    _ = fx.registry.heartbeat(listing, cred("t"))
    var cordoned = fx.registry.cordon(host("a"), secs(600), Asker.Unnamed())
    assert_true(cordoned.host.host.releasing)
    fx.beat("a", 1)
    var read = own(fx, "a")
    assert_false(read.host.releasing)
    assert_true(Bool(read.cordon_until))


# (ported) A repeat extends and never shortens; an uncordon repeats.
def test_a_repeat_extends_and_never_shortens_and_an_uncordon_repeats() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    var first = fx.registry.cordon(host("a"), secs(100), Asker.Unnamed())
    assert_true(first.placed)
    live_for(fx, 10)
    var shorter = fx.registry.cordon(host("a"), secs(20), Asker.Unnamed())
    assert_false(shorter.placed)
    assert_equal(until(fx, "a"), "1100000")
    _ = fx.registry.cordon(host("a"), secs(200), Asker.Unnamed())
    assert_equal(until(fx, "a"), "1210000")

    assert_true(fx.registry.uncordon(host("a"), Optional[CordonHolder]()).lifted)
    assert_false(fx.registry.uncordon(host("a"), Optional[CordonHolder]()).lifted)
    assert_equal(until(fx, "a"), "none")
    var again = fx.registry.cordon(host("a"), secs(5), Asker.Unnamed())
    assert_true(again.placed)


# (ported) A host the registry does not hold is not held, and the read has the
# hello.
def test_an_unknown_host_is_not_held_and_the_read_has_the_hello() raises:
    var fx = fixture(2)
    assert_true(not_held_cordon(fx, "a"))
    assert_true(not_held_uncordon(fx, "a"))
    assert_false(Bool(fx.registry.own_host(host("a"))))

    var said = hello("a")
    _ = said.capabilities.insert("runtime", "container")
    _ = fx.hello(said, cred("t"))
    var read = own(fx, "a")
    assert_equal(read.runtime.value(), "container")
    assert_equal(read.host.agent_version.value(), "0.1.0")
    assert_equal(read.now.millis(), UInt64(1_000_000))
    _ = fx.join("b", "t")
    assert_false(Bool(own(fx, "b").runtime))


# (ported) A cordon is part of what is persisted.
def test_a_cordon_survives_what_is_persisted() raises:
    var cfg = config(3).with_lost_retention(MIN_LOST_RETENTION_MS)
    var before = fixture_of(cfg.copy())
    for name in ["a", "b", "c"]:
        _ = before.join(name, "t")
    _ = before.registry.cordon(host("a"), secs(100), Asker.Unnamed())
    _ = before.registry.cordon(host("b"), secs(100), Asker.Unnamed())
    _ = before.registry.uncordon(host("b"), Optional[CordonHolder]())
    var saved = before.registry.bindings()
    assert_equal(saved.get(host("a")).value().cordon_until_ms().value(), UInt64(1_100_000))
    assert_false(Bool(saved.get(host("b")).value().cordon_until_ms()))
    assert_false(Bool(saved.get(host("c")).value().cordon_until_ms()))

    var after = fixture_of(cfg^)
    after.registry.restore_tainted(host("b"), saved.get(host("b")).value().copy())
    assert_equal(len(after.registry.hosts()), 0)
    var lapsed = Binding(cred("t"), None).with_cordon(Optional[UInt64](999_999))
    after.registry.restore_tainted(host("c"), lapsed^)
    assert_equal(len(after.registry.hosts()), 0)
    after.registry.restore_tainted(host("a"), saved.get(host("a")).value().copy())
    assert_equal(len(after.registry.hosts()), 1)
    assert_equal(until(after, "a"), "1100000")

    _ = after.hello(hello("a"), cred("t"))
    assert_equal(until(after, "a"), "1100000")
    assert_equal(listed_until(after), "1100000")


# (ported) Putting back a host the registry knows leaves it as it is.
def test_restoring_a_host_the_registry_knows_leaves_its_cordon_as_it_is() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    _ = fx.registry.cordon(host("a"), secs(100), Asker.Unnamed())
    var later = Binding(cred("t"), None).with_cordon(Optional[UInt64](9_000_000))
    fx.registry.restore_tainted(host("a"), later^)
    assert_equal(len(fx.registry.hosts()), 1)
    assert_equal(until(fx, "a"), "1100000")


# (ported) A cordoned silent host is kept while its cordon is in force.
def test_a_cordoned_silent_host_is_kept_until_the_cordon_lapses() raises:
    var cfg = config(2).with_lost_retention(MIN_LOST_RETENTION_MS)
    var fx = fixture_of(cfg^)
    _ = fx.join("a", "t")
    _ = fx.registry.cordon(host("a"), secs(3600), Asker.Unnamed())
    fx.advance_ms(DEFAULT_GRACE_MS + MIN_LOST_RETENTION_MS + 1)
    assert_equal(len(fx.registry.hosts()), 1)

    fx.advance_ms(3_600_000)
    assert_equal(len(fx.registry.hosts()), 0)


# (ported) A named request places and renews; another holder leaves it.
def test_a_named_request_places_and_renews_and_another_holder_leaves_it() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    assert_equal(holder_of(fx, "a"), "-")
    var placed = fx.registry.cordon(host("a"), secs(100), by("run-a"))
    assert_true(placed.placed and not placed.held_by_other)
    assert_equal(placed.host.cordon_holder.value().as_str(), "run-a")
    var renewed = fx.registry.cordon(host("a"), secs(200), by("run-a"))
    assert_true(not renewed.placed and not renewed.held_by_other)
    assert_equal(until(fx, "a"), "1200000")
    var kept = fx.registry.cordon(host("a"), secs(900), by("run-b"))
    assert_true(not kept.placed and kept.held_by_other)
    assert_equal(kept.host.cordon_holder.value().as_str(), "run-a")
    assert_equal(until(fx, "a"), "1200000")


# (ported) An unnamed extension unnames the cordon; a take-over changes it.
def test_an_unnamed_extension_unnames_the_cordon_and_a_take_over_changes_it() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    _ = fx.registry.cordon(host("a"), secs(100), by("run-a"))
    var within = fx.registry.cordon(host("a"), secs(10), Asker.Unnamed())
    assert_false(within.held_by_other)
    assert_equal(holder_of(fx, "a"), "run-a")
    var extended = fx.registry.cordon(host("a"), secs(300), Asker.Unnamed())
    assert_false(extended.held_by_other)
    assert_equal(until(fx, "a"), "1300000")
    assert_equal(holder_of(fx, "a"), "-")
    var lift = fx.registry.uncordon(host("a"), Optional[CordonHolder](holder("run-a")))
    assert_true(not lift.lifted and lift.held_by_other)
    assert_equal(until(fx, "a"), "1300000")
    var taken = fx.registry.cordon(host("a"), secs(10), Asker.TakeOver(holder("run-b")))
    assert_true(not taken.placed and not taken.held_by_other)
    assert_equal(holder_of(fx, "a"), "run-b")
    assert_equal(until(fx, "a"), "1300000")


# (ported) A lift by a holder ends only its own cordon.
def test_a_lift_by_a_holder_ends_only_its_own_cordon() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    _ = fx.registry.cordon(host("a"), secs(100), by("run-a"))
    var other = fx.registry.uncordon(host("a"), Optional[CordonHolder](holder("run-b")))
    assert_true(not other.lifted and other.held_by_other)
    assert_equal(holder_of(fx, "a"), "run-a")
    var mine = fx.registry.uncordon(host("a"), Optional[CordonHolder](holder("run-a")))
    assert_true(mine.lifted and not mine.held_by_other)
    assert_equal(until(fx, "a"), "none")
    assert_equal(holder_of(fx, "a"), "-")
    var none = fx.registry.uncordon(host("a"), Optional[CordonHolder](holder("run-a")))
    assert_true(not none.lifted and not none.held_by_other)
    _ = fx.registry.cordon(host("a"), secs(100), by("run-a"))
    assert_true(fx.registry.uncordon(host("a"), Optional[CordonHolder]()).lifted)
    assert_equal(holder_of(fx, "a"), "-")


# (ported) The holder is kept through a hello and dropped when the cordon
# lapses.
def test_the_holder_is_kept_through_a_hello_and_dropped_when_the_cordon_lapses() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    _ = fx.registry.cordon(host("a"), secs(3600), by("run-a"))
    fx.pass_grace()
    _ = fx.hello(hello("a"), cred("t"))
    assert_equal(holder_of(fx, "a"), "run-a")
    fx.advance_ms(3_600_000)
    assert_equal(until(fx, "a"), "none")
    assert_equal(holder_of(fx, "a"), "-")
    _ = fx.registry.cordon(host("a"), secs(60), Asker.Unnamed())
    assert_equal(holder_of(fx, "a"), "-")


# (ported) `set_cordon` sets, replaces and clears.
def test_set_cordon_sets_replaces_and_clears() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    var set = fx.registry.set_cordon(host("a"), Optional[Cordon[UInt64]](left(100)))
    assert_equal(stamp(set.cordon_until), "1100000")
    assert_equal(set.cordon_holder.value().as_str(), "run-m")
    var shorter = Cordon[UInt64](until=secs(10), holder=Optional[CordonHolder]())
    set = fx.registry.set_cordon(host("a"), Optional[Cordon[UInt64]](shorter^))
    assert_equal(stamp(set.cordon_until), "1010000")
    assert_false(Bool(set.cordon_holder))
    var cleared = fx.registry.set_cordon(host("a"), Optional[Cordon[UInt64]]())
    assert_equal(stamp(cleared.cordon_until), "none")
    assert_true(not_held_set(fx, "b"))


# (ported) `mirror_cordons` makes the registry's cordons the map's.
def test_mirror_cordons_sets_replaces_clears_and_ignores_unknown_hosts() raises:
    var fx = fixture(3)
    for name in ["a", "b", "c"]:
        _ = fx.join(name, "t")
    _ = fx.registry.cordon(host("b"), secs(500), by("run-b"))
    _ = fx.registry.cordon(host("c"), secs(500), Asker.Unnamed())
    var rows = OrderedMap[HostId, Cordon[UInt64]]()
    rows.insert(host("a"), left(100))
    rows.insert(host("b"), Cordon[UInt64](until=secs(20), holder=Optional[CordonHolder]()))
    rows.insert(host("unknown"), left(100))
    fx.registry.mirror_cordons(rows)
    assert_equal(until(fx, "a"), "1100000")
    assert_equal(holder_of(fx, "a"), "run-m")
    assert_equal(until(fx, "b"), "1020000")
    assert_equal(holder_of(fx, "b"), "-")
    assert_equal(until(fx, "c"), "none")
    assert_false(Bool(fx.registry.own_host(host("unknown"))))
    assert_equal(len(fx.registry.hosts()), 3)


# (ported) `cordons` lists those in force with their time left.
def test_cordons_lists_those_in_force_with_their_time_left() raises:
    var fx = fixture(3)
    for name in ["a", "b", "c"]:
        _ = fx.join(name, "t")
    assert_equal(len(fx.registry.cordons()), 0)
    _ = fx.registry.cordon(host("a"), secs(100), by("run-a"))
    _ = fx.registry.cordon(host("b"), secs(5), Asker.Unnamed())
    fx.advance_ms(10_000)
    fx.beat("a", 1)
    var listed = fx.registry.cordons()
    assert_equal(len(listed), 1)
    assert_true(listed.key_at(0) == host("a"))
    assert_equal(listed.value_at(0).until, secs(90))
    assert_equal(listed.value_at(0).holder.value().as_str(), "run-a")


# (ported) The listing's view follows a mirrored cordon.
def test_a_mirrored_cordon_is_what_the_placement_view_reads() raises:
    var fx = fixture(2)
    _ = fx.join("a", "t")
    var rows = OrderedMap[HostId, Cordon[UInt64]]()
    rows.insert(host("a"), left(60))
    fx.registry.mirror_cordons(rows)
    assert_equal(listed_until(fx), "1060000")
    fx.registry.mirror_cordons(OrderedMap[HostId, Cordon[UInt64]]())
    assert_equal(listed_until(fx), "none")


def test_not_held_reads_as_its_sentence() raises:
    """Mojo-only: the sentence of the error and its equality."""
    assert_equal(String(NotHeld()), "the registry does not hold the host")
    assert_true(NotHeld() == NotHeld())
    assert_false(NotHeld() != NotHeld())


def test_an_own_host_equals_its_copy_and_differs_by_any_member() raises:
    """Mojo-only: `OwnHost` equality compares every member; catches an equality
    that ignores the cordon, the session start, the runtime or the time."""
    var fx = fixture(2)
    _ = fx.join("a", "t")
    var a = own(fx, "a")
    assert_true(a == a.copy())
    var other = a.copy()
    other.now = a.now.plus(UInt64(1_000_000))
    assert_true(a != other)
    other = a.copy()
    other.runtime = Optional[String]("container")
    assert_true(a != other)
    other = a.copy()
    other.session_started = Optional[Timestamp]()
    assert_true(a != other)
    other = a.copy()
    other.cordon_until = Optional[Timestamp](a.now)
    assert_true(a != other)
    other = a.copy()
    other.cordon_holder = Optional[CordonHolder](holder("run-z"))
    assert_true(a != other)
    other = a.copy()
    other.host.epoch = 9
    assert_true(a != other)


def main() raises:
    test_a_cordoned_host_shows_its_cordon_until_it_lapses()
    test_a_cordon_leaves_the_runs_it_finds_and_outlives_them()
    test_a_repeat_extends_and_never_shortens_and_an_uncordon_repeats()
    test_an_unknown_host_is_not_held_and_the_read_has_the_hello()
    test_a_cordon_survives_what_is_persisted()
    test_restoring_a_host_the_registry_knows_leaves_its_cordon_as_it_is()
    test_a_cordoned_silent_host_is_kept_until_the_cordon_lapses()
    test_a_named_request_places_and_renews_and_another_holder_leaves_it()
    test_an_unnamed_extension_unnames_the_cordon_and_a_take_over_changes_it()
    test_a_lift_by_a_holder_ends_only_its_own_cordon()
    test_the_holder_is_kept_through_a_hello_and_dropped_when_the_cordon_lapses()
    test_set_cordon_sets_replaces_and_clears()
    test_mirror_cordons_sets_replaces_clears_and_ignores_unknown_hosts()
    test_cordons_lists_those_in_force_with_their_time_left()
    test_a_mirrored_cordon_is_what_the_placement_view_reads()
    test_not_held_reads_as_its_sentence()
    test_an_own_host_equals_its_copy_and_differs_by_any_member()
    print("test_cordon: PASS")
