# =============================================================================
# test_store_cordons.mojo: the cordon table over the in-memory store.
#
# Tests of crates/js-jobs/src/store/cordons.rs (it has none of its own in Rust;
# the suite covers it through the rig). Time is a `ManualClock` that the tests
# advance.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock

from js_state import FAKE_SYNC_COST_NS, Fake, Flaw, Store

from js_types import CordonHolder, HostId
from js_types.cordon import Asker, Cordon

from js_jobs._ordered import OrderedMap
from js_jobs.ids import RandomIds
from js_jobs.store.cordons import (
    cordon_host,
    cordons,
    restore_cordon,
    restore_cordons,
    uncordon_host,
)
from js_jobs.store.core import SCHEMA_VERSION, _Core

comptime SECOND: UInt64 = 1_000_000_000


def _core(clock: ManualClock) -> _Core[Fake, RandomIds]:
    var store = ArcPointer[Fake](Fake.with_flaw(clock, Flaw.NONE))
    return _Core[Fake, RandomIds](store^, RandomIds(), SCHEMA_VERSION)


def test_a_cordon_is_placed_listed_and_lapses() raises:
    """An unnamed request places a cordon with the time it has left, `cordons`
    lists it, and it is gone when the time is up. Catches a cordon that does not
    lapse or reports the wrong time left."""
    var clock = ManualClock()
    var core = _core(clock)
    var host = HostId.new("host-a")
    var placed = cordon_host(core, host, 10 * SECOND, Asker.Unnamed())
    assert_false(placed.already)
    assert_false(placed.held_by_other)
    assert_equal(placed.cordon.until, 10 * SECOND)
    # The placing write cost the store a sync of the injected clock.
    clock.advance_ns(4 * SECOND)
    var held = cordons(core)
    assert_equal(len(held), 1)
    assert_equal(held.get(host).value().until, 6 * SECOND - FAKE_SYNC_COST_NS)
    clock.advance_ns(6 * SECOND)
    assert_equal(len(cordons(core)), 0)


def test_another_holders_cordon_is_left_and_the_holders_lifts_it() raises:
    """A holder's request leaves another holder's cordon as it is, and only the
    holder's own lift removes it. Catches a cordon taken or lifted by a holder
    that does not hold it."""
    var clock = ManualClock()
    var core = _core(clock)
    var host = HostId.new("host-a")
    var one = CordonHolder.new("holder-one")
    var two = CordonHolder.new("holder-two")
    _ = cordon_host(core, host, 10 * SECOND, Asker.Holder(one.copy()))
    var left = cordon_host(core, host, 20 * SECOND, Asker.Holder(two.copy()))
    assert_true(left.already)
    assert_true(left.held_by_other)
    assert_equal(left.cordon.until, 10 * SECOND - FAKE_SYNC_COST_NS)
    var refused = uncordon_host(core, host, Optional[CordonHolder](two.copy()))
    assert_false(refused.lifted)
    assert_true(refused.held_by_other)
    assert_true(Bool(refused.cordon))
    var lifted = uncordon_host(core, host, Optional[CordonHolder](one.copy()))
    assert_true(lifted.lifted)
    assert_false(Bool(lifted.cordon))
    assert_equal(len(cordons(core)), 0)


def test_cordons_are_restored_once_for_the_store() raises:
    """The cordons of a server's bindings are carried over once, never over a
    cordon in force, and a second call writes nothing. Catches a cordon written
    back after it was lifted."""
    var clock = ManualClock()
    var core = _core(clock)
    var host = HostId.new("host-a")
    var other = HostId.new("host-b")
    _ = cordon_host(core, host, 10 * SECOND, Asker.Unnamed())
    assert_false(restore_cordon(core, host, Cordon[UInt64](until=99 * SECOND, holder=None)))
    var held = OrderedMap[HostId, Cordon[UInt64]]()
    _ = held.insert(other.copy(), Cordon[UInt64](until=5 * SECOND, holder=None))
    assert_true(restore_cordons(core, held))
    assert_equal(len(cordons(core)), 2)
    _ = uncordon_host(core, other, Optional[CordonHolder]())
    assert_false(restore_cordons(core, held))
    assert_equal(len(cordons(core)), 1)


def main() raises:
    test_a_cordon_is_placed_listed_and_lapses()
    test_another_holders_cordon_is_left_and_the_holders_lifts_it()
    test_cordons_are_restored_once_for_the_store()
    print("test_store_cordons: PASS")
