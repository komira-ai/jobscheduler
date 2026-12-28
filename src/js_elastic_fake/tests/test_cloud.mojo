# =============================================================================
# test_cloud.mojo: what the fake cloud does, call by call (the first half): its
# bill at each provider's granularity, the refusals, the lost answers.
#
# The port of the first tests of crates/js-elastic-fake/tests/cloud.rs. The
# fixtures of crates/js-elastic-fake/tests/common/mod.rs are copied below as
# private functions.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from async_api.token import CancellationToken

from js_types import Accelerator, ExecMode, IsaLevel, Model, ProviderId, accelerator_of

from js_elastic import (
    AcquireId,
    AcquireRequest,
    Acquired,
    BlockTerms,
    BootPayload,
    Capacity,
    Claim,
    Held,
    HostName,
    HostRef,
    HostStatus,
    Observed,
    Offer,
    PriceUnit,
    Purchase,
    Quota,
    Reason,
    Refusal,
    RefusalCode,
    Released,
    SchedulerId,
    block_on,
)
from js_elastic_fake import (
    Bill,
    Billing,
    Call,
    ElasticFake,
    FakeClock,
    Knobs,
    PAYLOAD_LIMIT,
    Step,
    THROTTLE_WAIT_MS,
)


# --- fixtures the tests of the fake cloud share (the Rust `common` module) ---

# The time the fake's clock starts at, in milliseconds.
comptime START: UInt64 = 1_000_000_000_000

# The price of the fake's one offer, in cents per hour: one cent a minute.
comptime PRICE: UInt64 = 60


def _secs(n: UInt64) -> UInt64:
    return n * 1_000


def _mins(n: UInt64) -> UInt64:
    return n * 60_000


def _offer(price: Optional[UInt64]) raises -> Offer:
    """The one offer the fake lists: an a10 machine in zone `z1`."""
    return Offer(
        id="a10",
        zone=Optional[String]("z1"),
        cpu_millis=8000,
        memory_bytes=64 << 30,
        disk_bytes=512 << 30,
        accelerator=Optional[Accelerator](
            accelerator_of(Model.parse("nvidia-a10"), 1, Optional[UInt64]())
        ),
        os="linux",
        arch="x86_64",
        isa_level=Optional[IsaLevel](),
        exec=ExecMode.Container,
        price_cents_per_hour=price,
        price_unit=PriceUnit.UsCents,
        available=True,
        purchase=Optional[Purchase](),
        quota=Optional[Quota](),
        block=Optional[BlockTerms](),
    )


def _cloud(billing: Billing) raises -> ElasticFake:
    """A cloud that bills as `billing`, lists the one offer at `PRICE` and
    starts at `START`."""
    var offers = List[Offer]()
    offers.append(_offer(Optional[UInt64](PRICE)))
    return ElasticFake(FakeClock(START), billing, offers^)


def _request_at(acquire: String, believed: Optional[UInt64]) raises -> AcquireRequest:
    """An acquire of the machine `acquire` for the offer the cloud lists.
    `believed` is the price the caller thinks the offer has, which the cloud
    must not bill by."""
    var scheduler = SchedulerId.new("sched")
    var id = AcquireId.new(acquire)
    return AcquireRequest(
        acquire=id.copy(),
        pool="gpu",
        name=HostName.derive(scheduler, id),
        offer=_offer(believed),
        lifetime_ms=Optional[UInt64](),
        labels=List[Tuple[String, String]](),
        payload=BootPayload("user-data-MARKER"),
    )


def _request(acquire: String) raises -> AcquireRequest:
    return _request_at(acquire, Optional[UInt64](PRICE))


def _accepted(answer: Acquired) raises -> Held:
    """The machine an acquire made, which must have been accepted."""
    if not answer.is_accepted():
        raise Error("expected an accepted launch, got " + String(answer))
    assert_equal(len(answer.extras), 0)
    return answer.held.value().copy()


def _launch(cloud: ElasticFake, acquire: String) raises -> HostRef:
    """Launches `acquire` and returns the machine's id."""
    return _accepted(cloud.acquire(_request(acquire))).id.copy()


def _owed(billed_ms: UInt64) -> Bill:
    """The bill for `billed_ms` milliseconds of the one offer."""
    return Bill(UInt128(PRICE) * UInt128(billed_ms))


def _refused_code(answer: Acquired) raises -> RefusalCode:
    if not answer.is_refused():
        raise Error("expected a refusal, got " + String(answer))
    return answer.refusal.value().code


def _catalog(cloud: ElasticFake) raises -> List[Offer]:
    return block_on(cloud.catalog(), CancellationToken.never())


def _list_error(cloud: ElasticFake) -> String:
    """The error text of a list; `no raise` when it answers."""
    try:
        _ = cloud.list()
        return String("no raise")
    except e:
        return String(e)


def _expect_billed(billing: Billing, run_ms: UInt64, billed_ms: UInt64) raises:
    assert_equal(
        billing.billed_ms(run_ms),
        billed_ms,
        String(billing) + " ran " + String(run_ms) + " ms",
    )


def test_each_provider_rounds_the_time_a_machine_ran_as_its_terms_say() raises:
    """Lambda bills every started minute and at least one, AWS every started
    second and at least sixty of them, and the two Google products every
    started second; catches a granularity that is off by a unit, a minimum
    that is missing or applied to the wrong provider, and a round-down."""
    _expect_billed(Billing.Lambda, 0, 60_000)
    _expect_billed(Billing.Lambda, 1, 60_000)
    _expect_billed(Billing.Lambda, 60_000, 60_000)
    _expect_billed(Billing.Lambda, 60_001, 120_000)
    _expect_billed(Billing.Lambda, 125_000, 180_000)
    _expect_billed(Billing.Aws, 0, 60_000)
    _expect_billed(Billing.Aws, 59_999, 60_000)
    _expect_billed(Billing.Aws, 61_000, 61_000)
    _expect_billed(Billing.Aws, 61_001, 62_000)
    _expect_billed(Billing.Gce, 0, 0)
    _expect_billed(Billing.Gce, 1, 1_000)
    _expect_billed(Billing.Gce, 1_500, 2_000)
    _expect_billed(Billing.Gce, 61_001, 62_000)
    _expect_billed(Billing.Tpu, 1_500, 2_000)


def test_a_bill_counts_in_cent_milliseconds_and_rounds_up_to_cents() raises:
    """Five cents is five hours of a cent-an-hour price in milliseconds, one
    unit over rounds up to the next cent, nothing is zero cents, and a bill
    too large for a `UInt64` of cents stops at the largest; catches a unit
    that drifts from the price per hour and a conversion that rounds down."""
    assert_equal(Bill.of_cents(5), Bill(5 * 3_600_000))
    assert_equal(Bill.of_cents(5).cents_up(), 5)
    assert_equal(Bill(5 * 3_600_000 + 1).cents_up(), 6)
    assert_equal(Bill().cents_up(), 0)
    assert_true(Bill(1) < Bill(2))
    assert_equal(Bill(UInt128.MAX).cents_up(), UInt64.MAX)


def _bills_at_granularity(
    billing: Billing, run_ms: UInt64, billed_ms: UInt64
) raises:
    var cloud = _cloud(billing)
    var id = _launch(cloud, "a1")
    cloud.clock().advance(run_ms)
    _ = cloud.release(id)
    var why = String(billing) + " ran " + String(run_ms) + " ms"
    assert_equal(cloud.bill(), _owed(billed_ms), why)
    assert_equal(cloud.bill_of(id), _owed(billed_ms))
    assert_equal(cloud.bill_of(HostRef("nobody")), Bill())


def test_the_cloud_bills_the_time_between_launch_and_release_at_its_providers_granularity() raises:
    """The same launch and release on three providers gives three different
    bills, each equal to the price times the hand-computed billed time;
    catches a bill that uses one rounding for every provider."""
    _bills_at_granularity(Billing.Lambda, 61_500, 120_000)
    _bills_at_granularity(Billing.Lambda, 10_000, 60_000)
    _bills_at_granularity(Billing.Aws, 61_500, 62_000)
    _bills_at_granularity(Billing.Aws, 10_000, 60_000)
    _bills_at_granularity(Billing.Gce, 61_500, 62_000)
    _bills_at_granularity(Billing.Gce, 10_000, 10_000)
    _bills_at_granularity(Billing.Tpu, 10_000, 10_000)


def test_a_running_machine_is_billed_to_now_and_a_release_stops_the_bill() raises:
    """A machine still running is billed as if it ended now, including the
    increment it has started, the bill grows as the clock moves, and a release
    stops it for good; catches a bill that leaves a running machine out, one
    that does not grow, and one that keeps growing after the release."""
    var cloud = _cloud(Billing.Lambda)
    assert_equal(cloud.bill(), Bill())
    var id = _launch(cloud, "a1")
    cloud.clock().advance(_secs(30))
    assert_equal(cloud.bill(), _owed(60_000))
    cloud.clock().advance(_secs(70))
    assert_equal(cloud.bill(), _owed(120_000))
    _ = cloud.release(id)
    cloud.clock().advance(_mins(60))
    assert_equal(cloud.bill(), _owed(120_000))


def test_the_bill_of_a_window_counts_the_billed_time_inside_it() raises:
    """The bill of a window counts only the billed time inside it: a machine
    that ran 150 s on Lambda is billed from its launch to 180 s, so the window
    of its second minute holds 60 s, a window that opens at 170 s holds the
    last 10 s, a window before the launch holds nothing, and the window of
    everything holds all of it; catches a window that counts a machine whole,
    and one that ignores the rounded-up tail."""
    var cloud = _cloud(Billing.Lambda)
    var id = _launch(cloud, "a1")
    cloud.clock().advance(_secs(150))
    _ = cloud.release(id)
    cloud.clock().advance(_mins(10))
    assert_equal(
        cloud.bill_between(START + 60_000, START + 120_000), _owed(60_000)
    )
    assert_equal(
        cloud.bill_between(START + 170_000, START + 500_000), _owed(10_000)
    )
    assert_equal(cloud.bill_between(0, START), Bill())
    assert_equal(cloud.bill_between(0, UInt64.MAX), _owed(180_000))
    assert_equal(cloud.bill(), _owed(180_000))


def _billed_at_catalog_price(believed: Optional[UInt64]) raises:
    var cloud = _cloud(Billing.Lambda)
    var held = _accepted(cloud.acquire(_request_at("a1", believed)))
    cloud.clock().advance(_mins(1))
    _ = cloud.release(held.id)
    assert_equal(cloud.bill(), _owed(60_000))


def test_a_machine_is_billed_at_the_catalog_price_not_the_one_the_caller_believes() raises:
    """An acquire that carries a price of 9999 cents an hour, or none, is
    billed at the catalog's; catches a bill read from the request, which is
    where the scaler's own number would leak in."""
    _billed_at_catalog_price(Optional[UInt64](9_999))
    _billed_at_catalog_price(Optional[UInt64]())


def test_an_acquire_of_the_same_id_finds_its_machine_and_launches_nothing() raises:
    """A second acquire of the same id makes no second machine and answers the
    first one, a machine already released does not count (the same id then
    makes a new one), and the machine carries the name, the offer and the zone
    it was asked for and the user data it was given; catches a double launch
    from a retry."""
    var cloud = _cloud(Billing.Lambda)
    var first = _accepted(cloud.acquire(_request("a1")))
    var again = _accepted(cloud.acquire(_request("a1")))
    assert_true(first.id == again.id)
    assert_equal(cloud.launched(), 1)
    assert_equal(first.acquire, "a1")
    assert_equal(first.offer, "a10")
    assert_equal(first.zone.value(), "z1")
    assert_equal(first.status, HostStatus.Booting())
    assert_equal(first.name.value(), _request("a1").name.as_str())
    assert_equal(cloud.user_data(0), "user-data-MARKER")
    _ = cloud.release(first.id)
    var new = _accepted(cloud.acquire(_request("a1")))
    assert_true(new.id != first.id)
    assert_equal(cloud.launched(), 2)


def test_a_capacity_refusal_makes_nothing_and_the_next_acquire_succeeds() raises:
    """A scripted refusal makes nothing and reads as `Capacity`, and the same
    acquire sent again launches the machine; catches a refusal that leaves a
    machine behind, and a refusal that sticks."""
    var cloud = _cloud(Billing.Lambda)
    cloud.script(Call.Acquire, [Step.Refuse(RefusalCode.Capacity)])
    var answer = cloud.acquire(_request("a1"))
    assert_true(_refused_code(answer) == RefusalCode.Capacity)
    assert_equal(
        answer,
        Acquired.Refused(
            Refusal(code=RefusalCode.Capacity, reason=Reason.Api("scripted"))
        ),
    )
    assert_equal(cloud.launched(), 0)
    assert_equal(cloud.bill(), Bill())
    _ = _accepted(cloud.acquire(_request("a1")))
    assert_equal(cloud.launched(), 1)


def _scripted_refusal(code: RefusalCode) raises:
    var cloud = _cloud(Billing.Lambda)
    cloud.script(Call.Acquire, [Step.Refuse(code)])
    assert_true(_refused_code(cloud.acquire(_request("a1"))) == code)
    assert_equal(cloud.launched(), 0)


def test_a_scripted_quota_denial_or_shape_refusal_reads_as_its_code_and_makes_nothing() raises:
    """Every refusal the cloud can script comes back as its code and makes
    nothing: quota, denial, a request that does not fit and capacity; catches
    a code mapped to another."""
    _scripted_refusal(RefusalCode.Quota)
    _scripted_refusal(RefusalCode.Denied)
    _scripted_refusal(RefusalCode.Shape)
    _scripted_refusal(RefusalCode.Capacity)


def test_an_offer_the_catalog_does_not_list_is_refused_as_shape() raises:
    """An offer the catalog does not list is refused as a request that does
    not fit (`Shape`, not allowed) with nothing made, and the same acquire of a
    listed offer goes through; catches a cloud that launches what it does not
    sell."""
    var cloud = _cloud(Billing.Lambda)
    var other = _request("a1")
    other.offer.id = "h100"
    assert_equal(
        cloud.acquire(other),
        Acquired.Refused(
            Refusal(code=RefusalCode.Shape, reason=Reason.NotAllowed())
        ),
    )
    var elsewhere = _request("a1")
    elsewhere.offer.zone = Optional[String]("z9")
    assert_true(_refused_code(cloud.acquire(elsewhere)) == RefusalCode.Shape)
    assert_equal(cloud.launched(), 0)
    var listed = _catalog(cloud)
    assert_equal(len(listed), 1)
    assert_true(listed[0] == _offer(Optional[UInt64](PRICE)))
    _ = _accepted(cloud.acquire(_request("a1")))


def _limit_counts_running_machines_only(
    quota: Optional[Int], capacity: Optional[Int], code: RefusalCode
) raises:
    var cloud = _cloud(Billing.Lambda)
    var knobs = cloud.knobs()
    knobs.quota = quota.copy()
    knobs.capacity = capacity.copy()
    cloud.set_knobs(knobs)
    var first = _launch(cloud, "a1")
    assert_true(_refused_code(cloud.acquire(_request("a2"))) == code)
    assert_equal(cloud.launched(), 1)
    _ = cloud.release(first)
    _ = _accepted(cloud.acquire(_request("a2")))
    assert_equal(cloud.launched(), 2)


def test_a_quota_and_the_cloud_s_room_count_running_machines_only() raises:
    """A quota of one machine refuses the second as `Quota` while the first
    runs and allows it once the first is released, and room for one refuses
    the second as `Capacity` the same way; catches a limit that counts
    released machines and one that does not count running ones."""
    _limit_counts_running_machines_only(
        Optional[Int](1), Optional[Int](), RefusalCode.Quota
    )
    _limit_counts_running_machines_only(
        Optional[Int](), Optional[Int](1), RefusalCode.Capacity
    )


def test_a_lost_answer_that_landed_leaves_a_machine_and_an_unresolved_id_until_a_list_shows_it() raises:
    """A lost answer that landed: the caller reads `Unknown`, the machine
    exists, the acquire id is unresolved, a retry is deferred for the rest of
    the hold and launches nothing, a list that shows the machine ends the hold,
    and the retry then finds the machine; catches an Unknown that is read as
    nothing happening, and a retry that launches twice."""
    var cloud = _cloud(Billing.Lambda)
    cloud.script(Call.Acquire, [Step.Lost(True)])
    assert_equal(cloud.acquire(_request("a1")), Acquired.Unknown())
    assert_equal(cloud.launched(), 1)
    var pending = cloud.unresolved()
    assert_equal(len(pending), 1)
    assert_true(pending[0] == AcquireId.new("a1"))
    assert_equal(
        cloud.acquire(_request("a1")), Acquired.Deferred(_mins(30))
    )
    cloud.clock().advance(_mins(10))
    assert_equal(
        cloud.acquire(_request("a1")), Acquired.Deferred(_mins(20))
    )
    assert_equal(cloud.launched(), 1)
    var listed = cloud.list()
    assert_equal(len(listed), 1)
    assert_equal(len(cloud.unresolved()), 0)
    var found = _accepted(cloud.acquire(_request("a1")))
    assert_true(found.id == listed[0].id)
    assert_equal(cloud.launched(), 1)


def main() raises:
    test_each_provider_rounds_the_time_a_machine_ran_as_its_terms_say()
    test_a_bill_counts_in_cent_milliseconds_and_rounds_up_to_cents()
    test_the_cloud_bills_the_time_between_launch_and_release_at_its_providers_granularity()
    test_a_running_machine_is_billed_to_now_and_a_release_stops_the_bill()
    test_the_bill_of_a_window_counts_the_billed_time_inside_it()
    test_a_machine_is_billed_at_the_catalog_price_not_the_one_the_caller_believes()
    test_an_acquire_of_the_same_id_finds_its_machine_and_launches_nothing()
    test_a_capacity_refusal_makes_nothing_and_the_next_acquire_succeeds()
    test_a_scripted_quota_denial_or_shape_refusal_reads_as_its_code_and_makes_nothing()
    test_an_offer_the_catalog_does_not_list_is_refused_as_shape()
    test_a_quota_and_the_cloud_s_room_count_running_machines_only()
    test_a_lost_answer_that_landed_leaves_a_machine_and_an_unresolved_id_until_a_list_shows_it()
    print("test_cloud: PASS")
