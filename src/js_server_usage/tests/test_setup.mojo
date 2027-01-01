# =============================================================================
# test_setup.mojo: what the usage settings decide, and the usage side they build.
#
# The port of the tests of crates/js-lease-server/src/usage_setup.rs
# two_usage_sides_of_one_process_are_two_instances,
# the_sink_the_server_opens_over_the_state_store_is_in_it,
# a_sink_the_caller_supplies_is_not_in_the_state_store_even_with_one_kept and
# usage_off_is_in_no_store, with new tests of what the Rust tests do not reach:
# `usage_db`, `usage_setup`, `build_file`, the rows a sink over the state store
# writes there, and the process id.
#
# Differences from the Rust tests: `build` is three functions (see setup.mojo), so
# the flag the Rust tests read from one call is read from the one that places the
# sink; the sink the caller supplies is `NoUsage`. The static counter of Rust is an
# `InstanceCounter`.
#
# Catches: two servers of one process (a simulation's) writing one instance row,
# where the later part of a minute replaces the earlier; a sink the caller supplied
# taken for one in the state store, which would attach the prune duty to it; a usage
# side built with usage off; a usage file named wrongly beside the state file.
# =============================================================================

from std.memory import ArcPointer
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_jobs import JobStore, RandomIds
from js_state import Fake
from js_usage import NoUsage
from js_usage.node_keys import NODE_PREFIX
from js_usage.testkit import fresh_fake
from js_wire import NodeLoad

from js_server_usage.map import limits_of
from js_server_usage.setup import (
    InstanceCounter,
    UsageKeys,
    UsageSetup,
    process_id,
    usage_db,
    usage_setup,
)


def _setup() -> UsageSetup:
    return UsageSetup(Optional[String]("usage.db"), UInt64(1) << 20, 90)


def _no_jobs() -> Optional[ArcPointer[JobStore[Fake, RandomIds]]]:
    return Optional[ArcPointer[JobStore[Fake, RandomIds]]]()


def test_two_usage_sides_of_one_process_are_two_instances() raises:
    var counter = InstanceCounter()
    var first = counter.next(5).as_str()
    var second = counter.next(5).as_str()
    assert_true(first != second)
    assert_true(first.startswith("5-"))
    assert_true(second.startswith("5-"))
    assert_true(first.find("-" + String(process_id()) + "-").or_else(-1) >= 0)


def test_the_sink_the_server_opens_over_the_state_store_is_in_it() raises:
    var built = _setup().build_kept[Fake, RandomIds](
        InstanceCounter(), 1_000_000, limits_of(1000, UInt64(1) << 30), fresh_fake(), _no_jobs()
    )
    assert_true(Bool(built.usage))
    assert_true(built.in_store)
    assert_false(built.usage.value().sink()[].has_prune_duty())


def test_a_sink_the_caller_supplies_is_not_in_the_state_store_even_with_one_kept() raises:
    var built = _setup().build_supplied[NoUsage](
        1_000_000, limits_of(1000, UInt64(1) << 30), ArcPointer[NoUsage](NoUsage())
    )
    assert_true(Bool(built.usage))
    assert_false(built.in_store)


def test_usage_off_is_in_no_store() raises:
    var off = UsageSetup(Optional[String](), UInt64(1) << 20, 90)
    var kept = off.build_kept[Fake, RandomIds](
        InstanceCounter(), 1_000_000, limits_of(1000, UInt64(1) << 30), fresh_fake(), _no_jobs()
    )
    assert_false(Bool(kept.usage))
    assert_false(kept.in_store)
    var file = off.build_file[ManualClock, RandomIds](
        InstanceCounter(), 1_000_000, limits_of(1000, UInt64(1) << 30), ManualClock()
    )
    assert_false(Bool(file.usage))
    assert_false(file.in_store)
    var supplied = off.build_supplied[NoUsage](
        1_000_000, limits_of(1000, UInt64(1) << 30), ArcPointer[NoUsage](NoUsage())
    )
    assert_false(Bool(supplied.usage))
    assert_false(supplied.in_store)


def test_the_prune_duty_is_attached_to_the_sink_over_the_state_store() raises:
    var store = fresh_fake()
    var jobs = Optional[ArcPointer[JobStore[Fake, RandomIds]]](
        ArcPointer[JobStore[Fake, RandomIds]](
            JobStore[Fake, RandomIds].new(store.copy(), RandomIds())
        )
    )
    var built = _setup().build_kept[Fake, RandomIds](
        InstanceCounter(), 1_000_000, limits_of(1000, UInt64(1) << 30), store, jobs^
    )
    assert_true(built.in_store)
    assert_true(built.usage.value().sink()[].has_prune_duty())


def test_a_sink_over_the_state_store_writes_its_rows_there() raises:
    var store = fresh_fake()
    var built = _setup().build_kept[Fake, RandomIds](
        InstanceCounter(), 1_000_000, limits_of(1000, UInt64(1) << 30), store, _no_jobs()
    )
    ref usage = built.usage.value()
    usage.on_beat("h1", 1, Optional[NodeLoad](NodeLoad(1, 10_000_000, 10_000_000, 4096)), 16)
    usage.on_beat("h1", 1, Optional[NodeLoad](NodeLoad(2, 20_000_000, 15_000_000, 4096)), 16)
    assert_equal(len(store[].scan_prefix(NODE_PREFIX)), 0)
    var lines = usage.finish(17)
    assert_equal(len(lines), 2)
    assert_equal(
        lines[0].rendered(),
        "INFO node minute host=h1 minute=16 cpu_millis=500 ws_bytes=4096 leases=0",
    )
    assert_equal(
        lines[1].rendered(),
        "WARN node readings dropped host=h1 minute=16 dropped=1 reasons=no-baseline=1",
    )
    assert_equal(len(store[].scan_prefix(NODE_PREFIX)), 1)


def test_a_usage_file_is_a_sink_that_is_not_in_the_state_store() raises:
    var db = mkdtemp() + "/usage.db"
    var setup = UsageSetup(Optional[String](db), UInt64(1) << 20, 90)
    var built = setup.build_file[ManualClock, RandomIds](
        InstanceCounter(), 1_000_000, limits_of(1000, UInt64(1) << 30), ManualClock()
    )
    assert_true(Bool(built.usage))
    assert_false(built.in_store)
    assert_equal(len(built.usage.value().tick(16)), 0)


def test_the_usage_file_is_named_or_beside_the_state_file() raises:
    assert_false(Bool(usage_db(True, Optional[String]("x.db"), "/var/js/state")))
    assert_equal(usage_db(False, Optional[String]("x.db"), "/var/js/state").value(), "x.db")
    assert_equal(usage_db(False, Optional[String](), "/var/js/state.db").value(), "/var/js/usage.db")
    assert_equal(usage_db(False, Optional[String](), "state").value(), "usage.db")
    assert_equal(usage_db(False, Optional[String](), "dir/state/").value(), "dir/usage.db")
    assert_equal(usage_db(False, Optional[String](), "/state").value(), "/usage.db")
    assert_equal(usage_db(False, Optional[String](), "/").value(), "/usage.db")
    assert_equal(usage_db(False, Optional[String](), "").value(), "usage.db")


def test_the_setup_takes_the_keys_the_file_or_the_flags_gave() raises:
    var on = usage_setup(UsageKeys(Optional[String](), False, 4096, 7), "/var/js/state")
    assert_equal(on.db.value(), "/var/js/usage.db")
    assert_equal(on.profile_store_bytes, UInt64(4096))
    assert_equal(on.history_retention_days, UInt64(7))
    var named = usage_setup(UsageKeys(Optional[String]("/u/x.db"), False, 1, 1), "/var/js/state")
    assert_equal(named.db.value(), "/u/x.db")
    var off = usage_setup(UsageKeys(Optional[String](), True, 1, 1), "/var/js/state")
    assert_false(Bool(off.db))


def test_the_process_has_an_id() raises:
    assert_true(process_id() > 0)


def main() raises:
    test_two_usage_sides_of_one_process_are_two_instances()
    test_the_sink_the_server_opens_over_the_state_store_is_in_it()
    test_a_sink_the_caller_supplies_is_not_in_the_state_store_even_with_one_kept()
    test_usage_off_is_in_no_store()
    test_the_prune_duty_is_attached_to_the_sink_over_the_state_store()
    test_a_sink_over_the_state_store_writes_its_rows_there()
    test_a_usage_file_is_a_sink_that_is_not_in_the_state_store()
    test_the_usage_file_is_named_or_beside_the_state_file()
    test_the_setup_takes_the_keys_the_file_or_the_flags_gave()
    test_the_process_has_an_id()
    print("test_setup: PASS")
