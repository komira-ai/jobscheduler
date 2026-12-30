# =============================================================================
# test_providers_later.mojo: what goes by the provider that launched a machine:
# the verdict of its hello, the retry of its launch, a kind's total, whether a
# request is launchable, and what a restart, an orphan and the nearest miss
# read of the later providers' offers.
#
# The port of the last eight tests of crates/js-scaler/tests/providers.rs. The
# first five are in test_providers_walk.mojo.
#
# Catches: a verdict and a cool-down that take the pool's first provider's
# settings, a retry sent to the first provider, a launch checked against the
# first provider's kind, a `launchable` that asks the first provider alone, an
# ISA level looked up in the first provider's offers, an orphan priced and
# counted as the first provider's, a miss read over the first provider's offers
# alone, and a default boot timeout that drifts from its constant.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Dimension, Held, HostRef, HostStatus
from js_scaler import (
    BOOT_TIMEOUT,
    Blocked,
    MINUTE_NS,
    Phase,
    Settings,
    launchable,
)
from js_scaler.fixtures import (
    HOUR,
    MINUTE,
    SECOND,
    at,
    demand,
    host,
    offer,
    record,
    request,
    settings,
)
from js_scaler.input import Waiting
from js_scaler.testing import (
    accepted,
    answered,
    deferred,
    kind_budget,
    listed,
    month_total,
    shape,
    with_shape,
)
from js_scaler.testing_failover import answers, no_answers, only, step_with
from js_scaler.testing_providers import (
    first,
    next_provider,
    none_of,
    one_of,
    rig_of,
    two,
)
from js_types import IsaLevel, RequestId


# (ported)
def test_a_mismatched_hello_cools_the_offer_of_the_provider_that_launched_it() raises:
    var limits = two()
    limits.later[0].size_tolerance_percent = 0
    limits.later[0].offer_cooldown = 2 * 60 * MINUTE_NS
    var rig = rig_of(limits^, none_of(), one_of(offer("a10", 60)))
    var plan = only(step_with(rig, at(0), no_answers()))
    var held = List[Held]()
    held.append(listed(plan, "i-1", HostStatus.Booting()))
    rig.input.pools[0].held = Optional[List[Held]](held^)
    rig.input.waiting = List[Waiting]()
    _ = step_with(rig, at(SECOND), answers(accepted(plan, "i-1")))
    var announced = host(plan.name, "gpu")
    var made = shape(announced)
    made.cpu_millis = 7999
    with_shape(announced, made^)
    rig.input.hosts.append(announced^)
    _ = rig.tick(at(2 * SECOND))
    assert_true(rig.record(0).condemned)
    var cooled = rig.state.records.cooled_offers.copy()
    assert_equal(len(cooled), 1)
    assert_equal(cooled[0].provider, "next")
    assert_true(cooled[0].until == at(2 * SECOND + 2 * HOUR))


# (ported)
def test_a_launch_told_to_wait_is_retried_with_the_provider_its_record_names() raises:
    var rig = rig_of(two(), none_of(), one_of(offer("b", 60)))
    var plan = only(step_with(rig, at(0), no_answers()))
    assert_equal(len(step_with(rig, at(SECOND), answers(answered(plan, deferred(1))))), 0)
    var retry = only(step_with(rig, at(3 * SECOND), no_answers()))
    assert_true(retry.provider == next_provider())
    assert_true(retry.acquire == plan.acquire)
    assert_equal(retry.attempt, 1)


def _by_kind(kind: String, total: UInt64, expected: Int) raises:
    var rig = rig_of(two(), none_of(), one_of(offer("b", 60)))
    rig.state.records.pool_kinds.insert(String("gpu"), String("x"))
    rig.input.budgets = kind_budget(kind, month_total(total))
    var plans = step_with(rig, at(0), no_answers())
    assert_equal(len(plans), expected, kind + " " + String(total))
    if expected == 1:
        assert_equal(len(rig.state.records.pool_kinds), 0)


# (ported)
def test_a_launch_holds_the_total_of_its_providers_kind() raises:
    _by_kind("y", 14, 0)
    _by_kind("y", 15, 1)
    _by_kind("x", 14, 1)

    var spent = rig_of(two(), one_of(offer("a", 60)), one_of(offer("b", 60)))
    spent.input.budgets = kind_budget("y", month_total(29))
    spent.input.waiting = List[Waiting]()
    spent.input.waiting.append(request("r1"))
    spent.input.waiting.append(request("r2"))
    spent.input.pools[0].settings.provider_share = Optional[UInt32](1)
    spent.input.pools[0].settings.max_step = 2
    var plans = step_with(spent, at(0), no_answers())
    assert_equal(len(plans), 1)
    assert_true(plans[0].provider == first())
    assert_true(spent.state.blocked.get("gpu").value() == Blocked.MaxSpendTotal)


# (ported)
def test_a_request_is_launchable_by_a_later_provider() raises:
    var rig = rig_of(two(), none_of(), one_of(offer("b", 60)))
    assert_true(launchable(rig.state, rig.input, at(0), demand()))
    rig.input.pools[0].settings.later[0].share = Optional[UInt32](1)
    var held = record(Phase.Booting, 60, 0)
    held.provider = Optional[String]("next")
    rig.state.records.instances.append(held^)
    assert_false(launchable(rig.state, rig.input, at(0), demand()))


# (ported)
def test_a_later_providers_machine_on_its_way_keeps_covering_its_request_after_a_restart() raises:
    var level = IsaLevel.parse("x86-64-v3")
    var stated = offer("b", 60)
    stated.isa_level = Optional[IsaLevel](level.copy())
    var rig = rig_of(two(), none_of(), one_of(stated^))
    var wanting = request("r1")
    wanting.demand.isa_level = Optional[IsaLevel](level.copy())
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(wanting^)
    var plan = only(step_with(rig, at(0), no_answers()))
    assert_true(plan.provider == next_provider())
    rig.state.records.instances[0].offer.isa_level = Optional[String]()
    for later in range(5, 20, 5):
        assert_equal(len(step_with(rig, at(UInt64(later) * SECOND), no_answers())), 0)
    assert_equal(len(rig.state.records.instances), 1)


# (ported)
def test_an_orphan_a_later_provider_lists_is_that_providers() raises:
    var shared = two()
    shared.provider_share = Optional[UInt32](1)
    shared.later[0].share = Optional[UInt32](1)
    var rig = rig_of(shared^, one_of(offer("b", 90)), one_of(offer("b", 40)))
    var stray = Held(
        id=HostRef("i-stray"),
        acquire=String("someone-else"),
        name=Optional[String](),
        offer=String("b"),
        zone=Optional[String]("z1"),
        status=HostStatus.Active(),
        ends_unix_seconds=Optional[UInt64](),
    )
    var held = List[Held]()
    held.append(stray^)
    rig.input.pools[0].held = Optional[List[Held]](held^)
    rig.input.pools[0].listed_by.insert(String("i-stray"), next_provider())
    var plan = only(step_with(rig, at(0), no_answers()))
    assert_true(plan.provider == first())
    var orphan = rig.record(0)
    assert_true(orphan.phase == Phase.Orphan)
    assert_equal(orphan.provider.value(), "next")
    assert_equal(orphan.price_cents_per_hour, 40)
    assert_true(orphan.offer.is_recorded())


# (ported)
def test_the_nearest_miss_reads_the_later_providers_offers() raises:
    var other_os = offer("m", 60)
    other_os.os = String("macos")
    var rig = rig_of(two(), none_of(), one_of(other_os^))
    assert_equal(len(step_with(rig, at(0), no_answers())), 0)
    var got = rig.state.no_offer.get(RequestId.new("r1"))
    assert_true(Bool(got))
    assert_true(got.value() == Dimension.Os)


# (ported)
def test_the_default_boot_timeout_is_fifteen_minutes() raises:
    assert_equal(BOOT_TIMEOUT, 900 * 1_000_000_000)
    var pool = Settings.new("gpu", 4, 1000, 100000)
    assert_equal(pool.boot_timeout, BOOT_TIMEOUT)


def main() raises:
    test_a_mismatched_hello_cools_the_offer_of_the_provider_that_launched_it()
    print("test_a_mismatched_hello_cools_the_offer_of_the_provider_that_launched_it: PASS")
    test_a_launch_told_to_wait_is_retried_with_the_provider_its_record_names()
    print("test_a_launch_told_to_wait_is_retried_with_the_provider_its_record_names: PASS")
    test_a_launch_holds_the_total_of_its_providers_kind()
    print("test_a_launch_holds_the_total_of_its_providers_kind: PASS")
    test_a_request_is_launchable_by_a_later_provider()
    print("test_a_request_is_launchable_by_a_later_provider: PASS")
    test_a_later_providers_machine_on_its_way_keeps_covering_its_request_after_a_restart()
    print("test_a_later_providers_machine_on_its_way_keeps_covering_its_request_after_a_restart: PASS")
    test_an_orphan_a_later_provider_lists_is_that_providers()
    print("test_an_orphan_a_later_provider_lists_is_that_providers: PASS")
    test_the_nearest_miss_reads_the_later_providers_offers()
    print("test_the_nearest_miss_reads_the_later_providers_offers: PASS")
    test_the_default_boot_timeout_is_fifteen_minutes()
    print("test_the_default_boot_timeout_is_fifteen_minutes: PASS")
