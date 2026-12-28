# =============================================================================
# test_conformance.mojo: the fake cloud against the provider contract's
# conformance suite, and the fake's own answers to the calls the suite leaves
# to each provider: its name, what it offers, the bound it knows and its
# reclaim notices.
#
# The port of crates/js-elastic-fake/tests/conformance.rs. The fixtures of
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
from js_elastic_conformance import (
    FOREIGN_ACQUIRE,
    OTHER_SCHEDULER,
    Rig,
    run_all,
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
    PROVIDER_NAME,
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



struct FakeRig(Rig, Movable):
    """The fake under the suite: a fresh cloud for each case, whose quota is
    the room and whose catalog holds an x86_64 offer and an arm64 one."""

    comptime P = ElasticFake

    var fake: ElasticFake

    def __init__(out self, var fake: ElasticFake):
        self.fake = fake^

    def provider(self) raises -> ElasticFake:
        return self.fake.copy()

    def scheduler(self) raises -> SchedulerId:
        return SchedulerId.new("sched")

    def request(self, acquire: AcquireId) raises -> AcquireRequest:
        return AcquireRequest(
            acquire=acquire.copy(),
            pool="gpu",
            name=HostName.derive(self.scheduler(), acquire),
            offer=_offer(Optional[UInt64](PRICE)),
            lifetime_ms=Optional[UInt64](),
            labels=List[Tuple[String, String]](),
            payload=BootPayload("user-data"),
        )

    def make_room(mut self, machines: UInt32) raises:
        var arm = _offer(Optional[UInt64](PRICE))
        arm.id = "a10-arm"
        arm.arch = "arm64"
        var offers = List[Offer]()
        offers.append(_offer(Optional[UInt64](PRICE)))
        offers.append(arm^)
        self.fake = ElasticFake(FakeClock(START), Billing.Lambda, offers^)
        var knobs = self.fake.knobs()
        knobs.quota = Optional[Int](Int(machines))
        self.fake.set_knobs(knobs)

    def refuse_next(mut self, code: RefusalCode) raises:
        self.fake.script(Call.Acquire, [Step.Refuse(code)])

    def lose_next_answer_that_landed(mut self) raises:
        self.fake.script(Call.Acquire, [Step.Lost(True)])

    def lose_next_answer_that_did_not_land(mut self) raises:
        self.fake.script_next(Step.Lost(False))

    def lose_next_launch_that_did_not_land(mut self) raises:
        self.fake.script(Call.Acquire, [Step.Lost(False)])

    def fail_read_after_next_terminate(mut self) raises:
        # The fake's release is one call: one that lands and gets no answer is
        # this.
        self.fake.script(Call.Release, [Step.Lost(True)])

    def foreign_machine_exists(mut self) raises -> List[HostRef]:
        var other = SchedulerId.new(String(OTHER_SCHEDULER))
        var acquire = AcquireId.new(String(FOREIGN_ACQUIRE))
        var name = HostName.derive(other, acquire).as_str()
        var ids = List[HostRef]()
        ids.append(
            self.fake.add_foreign(
                Optional[String](name), _offer(Optional[UInt64](PRICE))
            )
        )
        ids.append(
            self.fake.add_foreign(
                Optional[String](), _offer(Optional[UInt64](PRICE))
            )
        )
        return ids^

    def fail_list(mut self) raises:
        self.fake.script(Call.List, [Step.Lost(False)])

    def forget(mut self, id: HostRef) raises:
        self.fake.drop_machine(id)

    def throttle_reads(mut self) raises:
        self.fake.script(Call.IsGone, [Step.Throttled()])

    def outwait_unresolved(mut self) raises:
        self.fake.clock().advance(self.fake.knobs().unknown_hold_ms)

    def launches(self) raises -> Int:
        return self.fake.launched()

    def terminates(self) raises -> Int:
        return len(self.fake.released())


def _only_notice(notices: List[ProviderEvent], id: HostRef) -> Bool:
    return len(notices) == 1 and notices[0] == ProviderEvent.Reclaimed(id)


def _stream(cloud: ElasticFake) raises -> FakeEvents:
    var events = cloud.events()
    assert_true(Bool(events))
    return events.take()


def test_the_fake_passes_the_conformance_suite() raises:
    """Runs every case of the suite against the fake. Each case names the
    defect it catches in the provider (`js_elastic_conformance`)."""
    var rig = FakeRig(_cloud(Billing.Lambda))
    run_all(rig)


def test_fake_events_report_a_reclaim() raises:
    """A stream taken from the fake sees `Reclaimed` for a machine it
    preempts, once, and nothing for a second preemption of it, for a machine a
    release already ended or for an id it does not hold; a stream taken and
    discarded does not hold the cloud back; catches a preemption that sends no
    notice, and one that sends a notice for a machine that was not reclaimed."""
    var cloud = _cloud(Billing.Lambda)
    var reclaimed = _launch(cloud, "a1")
    var released = _launch(cloud, "a2")
    var events = _stream(cloud)
    _ = _stream(cloud)
    cloud.preempt(reclaimed)
    cloud.preempt(reclaimed)
    _ = cloud.release(released)
    cloud.preempt(released)
    cloud.preempt(HostRef("nobody"))
    assert_equal(cloud.count(Call.Events), 2)
    var notices = List[ProviderEvent]()
    while True:
        var notice = events.next()
        if not notice:
            break
        notices.append(notice.take())
    assert_true(_only_notice(notices, reclaimed), "one notice, for the reclaim")


def test_the_fake_names_itself_and_offers_what_its_catalog_lists() raises:
    """The fake's id is `fake`, it can launch, its capabilities are the
    strings of its offers with a whole machine and host ports, and with no
    quota it supplies what runs and knows no bound; catches capabilities that
    are not read from the offers, and a bound made up where the fake has
    none."""
    var cloud = _cloud(Billing.Lambda)
    assert_equal(cloud.id().as_str(), "fake")
    assert_equal(cloud.id().as_str(), String(PROVIDER_NAME))
    assert_true(cloud.id() == ProviderId.new(cloud.id().as_str()))
    assert_true(cloud.can_launch())
    var models = List[Model]()
    models.append(Model.parse("nvidia-a10").canonical().model.copy())
    var expected = ProviderCaps.new(
        ["linux"], ["x86_64"], models, True, True
    )
    assert_true(cloud.capabilities() == expected)
    _ = _launch(cloud, "a1")
    assert_equal(
        cloud.capacity(), Capacity(supplied=1, can_add=Optional[UInt32]())
    )
    assert_true(cloud.count(Call.Id) > 0)
    assert_true(cloud.count(Call.CanLaunch) > 0)
    assert_true(cloud.count(Call.Capabilities) > 0)
    assert_true(cloud.count(Call.Capacity) > 0)


def test_a_foreign_machine_counts_toward_the_quota_and_is_not_supplied() raises:
    """A machine the account holds beside the caller's counts toward the quota
    (a launch is refused once it fills it, and nothing more can be added) but
    is not supplied, and a read by id finds it; catches a quota that counts
    only the caller's machines, which a real account does not."""
    var cloud = _cloud(Billing.Lambda)
    var knobs = cloud.knobs()
    knobs.quota = Optional[Int](1)
    cloud.set_knobs(knobs)
    var foreign = cloud.add_foreign(
        Optional[String](), _offer(Optional[UInt64]())
    )
    assert_equal(
        cloud.capacity(), Capacity(supplied=0, can_add=Optional[UInt32](0))
    )
    assert_true(cloud.observe(foreign).is_present())
    assert_equal(len(cloud.truth()), 0, "the truth is the caller's machines")
    var running = cloud.running()
    assert_equal(len(running), 1)
    assert_true(running[0] == foreign)


def test_a_dropped_machine_is_absent_and_an_unknown_id_changes_nothing() raises:
    """Dropping a machine ends it and makes a read by id absent, and dropping
    an id the cloud does not hold changes nothing; catches a drop that leaves
    the machine billing."""
    var cloud = _cloud(Billing.Lambda)
    var id = _launch(cloud, "a1")
    cloud.drop_machine(HostRef("nobody"))
    var running = cloud.running()
    assert_equal(len(running), 1)
    assert_true(running[0] == id)
    cloud.drop_machine(id)
    assert_equal(len(cloud.running()), 0)
    assert_equal(cloud.observe(id), Observed.Absent())
    assert_equal(len(cloud.released()), 0, "a drop is not a release")


def main() raises:
    test_the_fake_passes_the_conformance_suite()
    test_fake_events_report_a_reclaim()
    test_the_fake_names_itself_and_offers_what_its_catalog_lists()
    test_a_foreign_machine_counts_toward_the_quota_and_is_not_supplied()
    test_a_dropped_machine_is_absent_and_an_unknown_id_changes_nothing()
    print("test_conformance: PASS")
