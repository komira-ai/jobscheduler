# =============================================================================
# test_caps.mojo: the caps: instances, spend per hour and spend per day, each at
# its exact edge, and what counts toward them.
#
# The port of the nine tests of crates/js-scaler/tests/caps.rs. The pool's one
# offer costs 60 cents an hour, a cent a minute, and `boot_timeout` is 15
# minutes, so a launch costs at least 15 cents against the day cap.
#
# Catches: an unresolved acquire or an orphan that does not count toward the
# instance cap, a launch past a failed list, a cap that sums the catalog's
# price and not the stored one, a failed boot or a registered machine billed
# for the wrong time, and a record that counts when nothing exists.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_elastic import Held, HostRef, HostStatus
from js_scaler import Blocked, Millis, Phase, Settings, StoredOffer
from js_scaler.fixtures import DAY, HOUR, MINUTE, SECOND, at, record, request, settings
from js_scaler.input import Waiting
from js_scaler.record import Record
from js_scaler.testing import Rig, acquires


def _rig_with(var limits: Settings, var records: List[Record]) raises -> Rig:
    """A pool "gpu" holding `records`, one request waiting. The records are of
    machines too small for the request, so none of them covers it."""
    var rig = Rig(limits^)
    for index in range(len(records)):
        records[index].offer.cpu_millis = 1000
    rig.state.records.instances = records^
    rig.input.waiting.append(request("r1"))
    return rig^


def _one(var record: Record) -> List[Record]:
    var out = List[Record]()
    out.append(record^)
    return out^


def _launches(mut rig: Rig, now: UInt64) -> Int:
    return len(acquires(rig.tick(at(now))))


def _orphan(id: String) -> Held:
    return Held(
        id=HostRef(id),
        acquire=String(""),
        name=Optional[String]("stray-" + id),
        offer=String("a10"),
        zone=Optional[String]("z1"),
        status=HostStatus.Active(),
        ends_unix_seconds=Optional[UInt64](),
    )


def _held(var one: Held) -> Optional[List[Held]]:
    var out = List[Held]()
    out.append(one^)
    return Optional[List[Held]](out^)


def _instance_cap(cap: Int, expected: Int) raises:
    var limits = settings("gpu")
    limits.max_instances = cap
    var rig = _rig_with(limits^, _one(record(Phase.Unresolved, 60, 0)))
    rig.input.pools[0].held = _held(_orphan("i-stray"))
    assert_equal(_launches(rig, MINUTE), expected, String("cap ", cap))
    assert_equal(rig.state.records.instances[1].phase, Phase.Orphan)


# (ported)
def test_an_unresolved_acquire_and_an_orphan_count_toward_the_instance_cap() raises:
    _instance_cap(2, 0)
    _instance_cap(3, 1)


# (ported)
def test_a_failed_list_blocks_launches() raises:
    var rig = _rig_with(settings("gpu"), List[Record]())
    rig.input.pools[0].held = Optional[List[Held]]()
    assert_equal(_launches(rig, 0), 0)
    assert_true(rig.state.blocked.get("gpu").value() == Blocked.ListFailed)
    rig.input.pools[0].held = Optional[List[Held]](List[Held]())
    assert_equal(_launches(rig, 5 * SECOND), 1)


def _hourly(cap: UInt64, expected: Int, shown: Optional[Blocked]) raises:
    var limits = settings("gpu")
    limits.max_spend_per_hour = cap
    var rig = _rig_with(limits^, _one(record(Phase.Booting, 100, 0)))
    assert_equal(_launches(rig, MINUTE), expected, String("cap ", cap))
    var got = rig.state.blocked.get("gpu")
    if shown:
        assert_true(got.value() == shown.value())
    else:
        assert_true(not got)


# (ported)
def test_the_hourly_cap_sums_stored_prices_to_its_edge() raises:
    _hourly(160, 1, Optional[Blocked]())
    _hourly(159, 0, Optional[Blocked](Blocked.MaxSpend))


def _failed_boot(cap: UInt64, expected: Int, shown: Optional[Blocked]) raises:
    var limits = settings("gpu")
    limits.max_spend_per_day = cap
    var failed = record(Phase.Gone, 60, 0)
    failed.gone_at = Optional[Millis](at(2 * MINUTE))
    var rig = _rig_with(limits^, _one(failed^))
    assert_equal(_launches(rig, HOUR), expected, String("cap ", cap))
    var got = rig.state.blocked.get("gpu")
    if shown:
        assert_true(got.value() == shown.value())
    else:
        assert_true(not got)


# (ported)
def test_a_failed_boot_counts_for_boot_timeout_against_the_day_cap() raises:
    _failed_boot(30, 1, Optional[Blocked]())
    _failed_boot(29, 0, Optional[Blocked](Blocked.MaxSpendDay))


def _ran(cap: UInt64, expected: Int) raises:
    var limits = settings("gpu")
    limits.max_spend_per_day = cap
    var ran = record(Phase.Gone, 60, 0)
    ran.registered = True
    ran.gone_at = Optional[Millis](at(2 * MINUTE))
    var rig = _rig_with(limits^, _one(ran^))
    assert_equal(_launches(rig, HOUR), expected, String("cap ", cap))


# (ported)
def test_a_machine_that_registered_is_billed_for_its_time() raises:
    _ran(17, 1)
    _ran(16, 0)


def _stuck(cap: UInt64, expected: Int) raises:
    var limits = settings("gpu")
    limits.max_spend_per_day = cap
    var stuck = record(Phase.Registered, 60, 0)
    stuck.registered = True
    var rig = _rig_with(limits^, _one(stuck^))
    assert_equal(_launches(rig, HOUR), expected, String("cap ", cap))


# (ported)
def test_a_machine_that_is_never_released_keeps_eating_the_day_cap() raises:
    _stuck(75, 1)
    _stuck(74, 0)


def _found(cap: UInt64, expected: Int) raises:
    var limits = settings("gpu")
    limits.max_spend_per_day = cap
    var rig = _rig_with(limits^, List[Record]())
    rig.input.pools[0].held = _held(_orphan("i-stray"))
    assert_equal(_launches(rig, 0), expected, String("cap ", cap))


# (ported)
def test_an_orphan_is_billed_from_the_step_that_found_it() raises:
    _found(16, 1)
    _found(15, 0)


# (ported)
def test_an_orphan_of_an_unknown_offer_blocks_launches() raises:
    var rig = _rig_with(settings("gpu"), List[Record]())
    var stray = _orphan("i-stray")
    stray.offer = String("mystery")
    rig.input.pools[0].held = _held(stray^)
    assert_equal(_launches(rig, 0), 0)
    assert_true(rig.state.blocked.get("gpu").value() == Blocked.MaxSpend)
    assert_equal(rig.record(0).price_cents_per_hour, 1000)
    assert_true(
        rig.record(0).offer == StoredOffer.nothing("mystery", Optional[String]("z1"))
    )


def _counts(var held: Record, expected: Int) raises:
    var limits = settings("gpu")
    limits.max_instances = 1
    var rig = _rig_with(limits^, _one(held^))
    assert_equal(_launches(rig, 5 * SECOND), expected)


# (ported)
def test_only_machines_that_exist_or_may_exist_count() raises:
    var settled = record(Phase.Failed, 60, 0)
    settled.clean_lists = 2
    var unsettled = record(Phase.Failed, 60, 0)
    unsettled.clean_lists = 1
    unsettled.last_clean = Optional[Millis](at(0))
    _counts(record(Phase.Refused, 60, 0), 1)
    _counts(record(Phase.Gone, 60, 0), 1)
    _counts(settled^, 1)
    _counts(unsettled^, 0)

    var waiting = record(Phase.Planned, 60, 0)
    waiting.retry_at = Optional[Millis](at(DAY))
    var limits = settings("gpu")
    limits.max_instances = 1
    var rig = _rig_with(limits^, List[Record]())
    rig.state.records.instances = _one(waiting^)
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(request("r1"))
    rig.input.waiting.append(request("r2"))
    assert_equal(_launches(rig, 5 * SECOND), 0)
    assert_equal(rig.phase(0), Phase.Planned)


def main() raises:
    test_an_unresolved_acquire_and_an_orphan_count_toward_the_instance_cap()
    print("test_an_unresolved_acquire_and_an_orphan_count_toward_the_instance_cap: PASS")
    test_a_failed_list_blocks_launches()
    print("test_a_failed_list_blocks_launches: PASS")
    test_the_hourly_cap_sums_stored_prices_to_its_edge()
    print("test_the_hourly_cap_sums_stored_prices_to_its_edge: PASS")
    test_a_failed_boot_counts_for_boot_timeout_against_the_day_cap()
    print("test_a_failed_boot_counts_for_boot_timeout_against_the_day_cap: PASS")
    test_a_machine_that_registered_is_billed_for_its_time()
    print("test_a_machine_that_registered_is_billed_for_its_time: PASS")
    test_a_machine_that_is_never_released_keeps_eating_the_day_cap()
    print("test_a_machine_that_is_never_released_keeps_eating_the_day_cap: PASS")
    test_an_orphan_is_billed_from_the_step_that_found_it()
    print("test_an_orphan_is_billed_from_the_step_that_found_it: PASS")
    test_an_orphan_of_an_unknown_offer_blocks_launches()
    print("test_an_orphan_of_an_unknown_offer_blocks_launches: PASS")
    test_only_machines_that_exist_or_may_exist_count()
    print("test_only_machines_that_exist_or_may_exist_count: PASS")
