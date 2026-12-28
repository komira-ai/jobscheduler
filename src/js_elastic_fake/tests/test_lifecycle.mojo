# =============================================================================
# test_lifecycle.mojo: the fake's answers through lifecycles the conformance
# suite does not walk: a machine dropped and its acquire retried, an acquire
# launched again after a release, reclaim notices on several streams, the quota
# at and below what runs, offers with no GPU or no capacity, and the order of
# scripted failures.
#
# The port of crates/js-elastic-fake/tests/lifecycle.rs. The fixtures of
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
    ProviderEvent,
    SignedIdentity,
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



def _with_quota(quota: Int) raises -> ElasticFake:
    var cloud = _cloud(Billing.Lambda)
    var knobs = cloud.knobs()
    knobs.quota = Optional[Int](quota)
    cloud.set_knobs(knobs)
    return cloud^


def _hello(name: String, instance: Optional[HostRef]) -> Hello:
    var instance_id = Optional[String]()
    if instance:
        instance_id = Optional[String](instance.value().as_str())
    return Hello(
        name=name,
        instance_id=instance_id^,
        identity=Optional[SignedIdentity](),
    )


def _verified(cloud: ElasticFake, hello: Hello) -> String:
    """The id of the machine a hello is matched to; `none` when it is
    matched to no machine."""
    var found = cloud.verify_instance(hello)
    if found:
        return found.value().as_str()
    return String("none")


def _stream(cloud: ElasticFake) raises -> FakeEvents:
    var events = cloud.events()
    assert_true(Bool(events))
    return events.take()


def _drain(mut events: FakeEvents) -> List[ProviderEvent]:
    var notices = List[ProviderEvent]()
    while True:
        var notice = events.next()
        if not notice:
            return notices^
        notices.append(notice.take())


def _expect_capacity(
    cloud: ElasticFake, supplied: UInt32, can_add: Optional[UInt32], why: String
) raises:
    assert_equal(
        cloud.capacity(), Capacity(supplied=supplied, can_add=can_add.copy()), why
    )


def test_a_retry_after_a_drop_launches_a_machine_that_exists() raises:
    """A retry of the acquire of a dropped machine does not answer the dropped
    machine: it launches a new one, which a read by id finds and which runs;
    catches an acquire that answers a machine the cloud says does not
    exist."""
    var cloud = _cloud(Billing.Lambda)
    var dropped = _launch(cloud, "a1")
    cloud.drop_machine(dropped)
    var retried = _accepted(cloud.acquire(_request("a1"))).id.copy()
    assert_true(retried != dropped)
    assert_true(cloud.observe(retried).is_present())
    assert_equal(cloud.observe(dropped), Observed.Absent())
    var running = cloud.running()
    assert_equal(len(running), 1)
    assert_true(running[0] == retried)


def test_a_hello_by_name_alone_needs_one_running_machine_of_that_name() raises:
    """How a hello is matched when one name has several machines: after a
    release and a new launch of the same acquire, a hello by name alone is the
    new machine and one with the released machine's id is that machine; with
    two running machines of one name a hello by name alone is neither; catches
    a match that takes the first machine of a name."""
    var cloud = _cloud(Billing.Lambda)
    var first = _launch(cloud, "a1")
    assert_true(cloud.release(first).is_terminating())
    var second = _launch(cloud, "a1")
    assert_true(first != second)
    var name = _request("a1").name.as_str()
    assert_equal(
        _verified(cloud, _hello(name, Optional[HostRef]())), second.as_str()
    )
    assert_equal(
        _verified(cloud, _hello(name, Optional[HostRef](first.copy()))),
        first.as_str(),
    )
    var twin = _request("a2")
    twin.name = _request("a1").name.copy()
    var third = _accepted(cloud.acquire(twin)).id.copy()
    assert_equal(_verified(cloud, _hello(name, Optional[HostRef]())), "none")
    assert_equal(
        _verified(cloud, _hello(name, Optional[HostRef](third.copy()))),
        third.as_str(),
    )


def _reclaimed(id: HostRef) -> ProviderEvent:
    return ProviderEvent.Reclaimed(id)


def test_reclaim_notices_reach_every_open_stream_in_order() raises:
    """Every stream open at a preemption gets it, in the order of the
    preemptions; a stream taken later sees only later ones; reclaiming a
    machine the caller did not launch sends nothing, and a copy of the cloud
    sends to the same streams; catches a notice sent to one stream only, out of
    order, or for another scheduler's machine."""
    var cloud = _cloud(Billing.Lambda)
    var first = _launch(cloud, "a1")
    var second = _launch(cloud, "a2")
    var foreign = cloud.add_foreign(
        Optional[String](), _offer(Optional[UInt64](PRICE))
    )
    var early = _stream(cloud)
    var both = _stream(cloud)
    cloud.preempt(first)
    var late = _stream(cloud)
    cloud.preempt(foreign)
    cloud.preempt(second)
    assert_equal(len(cloud.running()), 0, "the foreign machine was reclaimed")
    var survivor = cloud.copy()
    survivor.preempt(HostRef("nobody"))
    var early_notices = _drain(early)
    var both_notices = _drain(both)
    var late_notices = _drain(late)
    assert_equal(len(early_notices), 2)
    assert_true(early_notices[0] == _reclaimed(first))
    assert_true(early_notices[1] == _reclaimed(second))
    assert_equal(len(both_notices), 2)
    assert_true(both_notices[0] == _reclaimed(first))
    assert_true(both_notices[1] == _reclaimed(second))
    assert_equal(len(late_notices), 1)
    assert_true(late_notices[0] == _reclaimed(second))


def test_the_bound_saturates_and_counts_an_acquire_that_may_land() raises:
    """The bound at its edges: a quota of zero adds nothing; a quota cut below
    what runs adds nothing (it does not wrap); a lost acquire that made no
    machine holds a place until its hold runs out; a preempted machine is not
    supplied; catches a bound that goes negative, or that forgets an acquire
    that may still land."""
    var none = _with_quota(0)
    _expect_capacity(none, 0, Optional[UInt32](0), "no quota")
    var cloud = _with_quota(3)
    var kept = _launch(cloud, "a1")
    var reclaimed = _launch(cloud, "a2")
    cloud.preempt(reclaimed)
    cloud.script(Call.Acquire, [Step.Lost(False)])
    assert_equal(cloud.acquire(_request("a3")), Acquired.Unknown())
    _expect_capacity(cloud, 1, Optional[UInt32](1), "a place is held")
    cloud.clock().advance(cloud.knobs().unknown_hold_ms)
    assert_equal(cloud.capacity().can_add.value(), 2)
    var knobs = cloud.knobs()
    knobs.quota = Optional[Int](0)
    cloud.set_knobs(knobs)
    _expect_capacity(cloud, 1, Optional[UInt32](0), "a quota below what runs")
    assert_true(cloud.observe(kept).is_present())


def test_the_capabilities_count_offers_with_no_capacity_and_no_gpu() raises:
    """The capabilities are those of the offers listed, available or not, and
    an offer with no GPU adds no class; catches capabilities read from the
    offers available now."""
    var cpu = _offer(Optional[UInt64]())
    cpu.id = "cpu"
    cpu.accelerator = Optional[Accelerator]()
    cpu.available = False
    cpu.arch = "arm64"
    var offers = List[Offer]()
    offers.append(cpu.copy())
    var cloud = ElasticFake(FakeClock(START), Billing.Gce, offers^)
    var caps = cloud.capabilities()
    var arch = caps.arch()
    assert_equal(len(arch), 1)
    assert_equal(arch[0], "arm64")
    assert_equal(len(caps.accelerators()), 0)
    assert_true(caps.covers(cpu))


def test_the_step_for_the_next_call_comes_first_and_waits_for_a_call_that_reaches_the_cloud() raises:
    """The order of scripted failures: the step set for the next call of any
    kind comes before the steps queued for its kind, which follow in turn; an
    acquire answered without reaching the cloud (one that is deferred, and one
    answered with a machine it launched before) leaves that step for the next
    call that does; catches a step taken by the wrong call, which would fault a
    different operation than a test meant."""
    var cloud = _cloud(Billing.Lambda)
    cloud.script(Call.List, [Step.Throttled()])
    cloud.script_next(Step.Lost(False))
    assert_equal(_list_error(cloud), "the list timed out")
    assert_equal(_list_error(cloud), "the list was throttled (429)")
    assert_equal(_list_error(cloud), "no raise")

    _ = _launch(cloud, "a1")
    cloud.script(Call.Acquire, [Step.Lost(False)])
    assert_equal(cloud.acquire(_request("lost")), Acquired.Unknown())
    cloud.script_next(Step.Refuse(RefusalCode.Quota))
    assert_true(cloud.acquire(_request("lost")).is_deferred())
    assert_true(cloud.acquire(_request("a1")).is_accepted())
    var refused = cloud.acquire(_request("a2"))
    assert_true(refused.is_refused(), String(refused))
    assert_true(refused.refusal.value().code == RefusalCode.Quota, String(refused))


def test_a_hello_for_another_schedulers_machine_is_not_matched() raises:
    """A hello named with another scheduler's prefix is never matched, even to
    a machine of the account launched under that name."""
    var cloud = _cloud(Billing.Lambda)
    var other = SchedulerId.new("another")
    var name = HostName.derive(other, AcquireId.new("x")).as_str()
    var theirs = cloud.add_foreign(
        Optional[String](name), _offer(Optional[UInt64](PRICE))
    )
    assert_equal(_verified(cloud, _hello(name, Optional[HostRef]())), "none")
    assert_equal(
        _verified(cloud, _hello(name, Optional[HostRef](theirs.copy()))), "none"
    )


def test_a_lost_replacement_acquire_keeps_its_place() raises:
    """A lost acquire under the id of a machine released before it holds its
    place until its hold runs out: the released machine is not the one it may
    make; catches a lost acquire matched to an earlier machine of its id, which
    would show room the lost launch may still take."""
    var cloud = _with_quota(2)
    var first = _launch(cloud, "a1")
    assert_true(cloud.release(first).is_terminating())
    cloud.script(Call.Acquire, [Step.Lost(False)])
    assert_equal(cloud.acquire(_request("a1")), Acquired.Unknown())
    _expect_capacity(cloud, 0, Optional[UInt32](1), "the place is held")
    cloud.clock().advance(cloud.knobs().unknown_hold_ms)
    assert_equal(cloud.capacity().can_add.value(), 2)


def _landed_acquire_ends(dropped: Bool) raises:
    var cloud = _with_quota(3)
    cloud.script(Call.Acquire, [Step.Lost(True)])
    assert_equal(cloud.acquire(_request("a1")), Acquired.Unknown())
    var landed = cloud.running()[0].copy()
    _expect_capacity(cloud, 1, Optional[UInt32](2), "landed")
    if dropped:
        cloud.drop_machine(landed)
    else:
        assert_true(cloud.release(landed).is_terminating())
    _expect_capacity(cloud, 0, Optional[UInt32](3), "dropped " + String(dropped))


def test_a_lost_acquire_that_landed_is_not_counted_again_once_its_machine_ends() raises:
    """A lost acquire that landed is the machine it made: once that machine is
    released, or dropped, the acquire is not counted again beside it; catches a
    lost acquire that holds a second place once its own machine ends."""
    _landed_acquire_ends(False)
    _landed_acquire_ends(True)


def main() raises:
    test_a_retry_after_a_drop_launches_a_machine_that_exists()
    test_a_hello_by_name_alone_needs_one_running_machine_of_that_name()
    test_reclaim_notices_reach_every_open_stream_in_order()
    test_the_bound_saturates_and_counts_an_acquire_that_may_land()
    test_the_capabilities_count_offers_with_no_capacity_and_no_gpu()
    test_the_step_for_the_next_call_comes_first_and_waits_for_a_call_that_reaches_the_cloud()
    test_a_hello_for_another_schedulers_machine_is_not_matched()
    test_a_lost_replacement_acquire_keeps_its_place()
    test_a_lost_acquire_that_landed_is_not_counted_again_once_its_machine_ends()
    print("test_lifecycle: PASS")
