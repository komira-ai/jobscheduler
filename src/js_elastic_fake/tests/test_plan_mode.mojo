# =============================================================================
# test_plan_mode.mojo: plan mode, proved by a cloud that records every call: a
# pool that is only planning holds the read half of its provider, and through
# it no `acquire` or `release` is ever made.
#
# The port of crates/js-elastic-fake/tests/plan_mode.rs. The fixtures of
# crates/js-elastic-fake/tests/common/mod.rs are copied below as private
# functions.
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
    Hello,
    HostName,
    HostRef,
    HostStatus,
    Observed,
    Offer,
    ProviderCaps,
    ProviderEvent,
    PriceUnit,
    Purchase,
    Quota,
    Reason,
    Refusal,
    RefusalCode,
    Released,
    SchedulerId,
    block_on,
    ReadHandle,
)
from js_elastic_fake import (
    Bill,
    Billing,
    FakeEvents,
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



def _plan(handle: ReadHandle[ElasticFake]) raises -> Tuple[Int, Int, Int]:
    """What code that only plans may do. It takes the read half, so it cannot
    be written to make a machine: there is no `acquire` on the type to call."""
    var offers = len(block_on(handle.catalog(), CancellationToken.never()))
    var held = len(handle.list())
    var checks = len(handle.checks())
    var listed = block_on(handle.catalog(), CancellationToken.never())
    _ = handle.host_prep(listed[0])
    _ = handle.payload_limit()
    _ = handle.unresolved()
    _ = handle.is_gone(HostRef("i"))
    return (offers, held, checks)


def _is_read(call: Call) -> Bool:
    return (
        call == Call.Catalog
        or call == Call.List
        or call == Call.Checks
        or call == Call.Unresolved
        or call == Call.IsGone
        or call == Call.HostPrep
        or call == Call.PayloadLimit
    )


def test_a_plan_made_through_the_read_handle_makes_zero_create_calls() raises:
    """Every read a plan makes through the cloud's read handle is recorded as
    a read, none of them is an `acquire` or a `release`, the machines the cloud
    holds are the ones it held before, and the same cloud, asked through its
    full handle, does record a purchase (so the zero is a measurement and not
    a blind counter); catches a read that buys, and a recorder that cannot see
    a purchase."""
    var cloud = _cloud(Billing.Lambda)
    _ = _launch(cloud, "existing")
    var before = cloud.count(Call.Acquire)
    assert_equal(before, 1, "the recorder sees a purchase through the full handle")

    var handle = cloud.read_handle()
    var first = _plan(handle)
    assert_equal(first[0], 1)
    assert_equal(first[1], 1)
    assert_equal(first[2], 0)
    var second = _plan(handle.copy())
    assert_equal(second[0], 1)
    assert_equal(second[1], 1)
    assert_equal(second[2], 0)

    assert_equal(cloud.count(Call.Acquire), before)
    assert_equal(cloud.count(Call.Release), 0)
    assert_equal(cloud.launched(), 1)
    var calls = cloud.calls()
    for i in range(1, len(calls)):
        assert_true(_is_read(calls[i]), String(calls[i]))
    _ = cloud.acquire(_request("another"))
    assert_equal(cloud.count(Call.Acquire), before + 1)


def main() raises:
    test_a_plan_made_through_the_read_handle_makes_zero_create_calls()
    print("test_plan_mode: PASS")
