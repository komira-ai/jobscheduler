# =============================================================================
# test_cloud_more.mojo: what the fake cloud does, call by call (the second
# half): held ids, the 429s, the lists that fail or lag, the releases that are
# refused, preemption, the record of calls and the plain parts.
#
# The port of the last tests of crates/js-elastic-fake/tests/cloud.rs. The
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


def _only(ids: List[HostRef], id: HostRef) -> Bool:
    """Whether `ids` is exactly `id`."""
    return len(ids) == 1 and ids[0] == id


def test_a_lost_answer_that_did_not_land_holds_the_id_until_the_hold_runs_out() raises:
    """A lost answer that did not land: `Unknown`, nothing exists, the id is
    unresolved until the hold runs out (a list that shows nothing does not end
    it), and then the same acquire launches; catches a hold that never ends and
    one that ends on an empty list."""
    var cloud = _cloud(Billing.Lambda)
    cloud.script(Call.Acquire, [Step.Lost(False)])
    assert_equal(cloud.acquire(_request("a1")), Acquired.Unknown())
    assert_equal(cloud.launched(), 0)
    assert_equal(len(cloud.list()), 0)
    assert_equal(len(cloud.unresolved()), 1)
    cloud.clock().advance(_mins(29))
    assert_equal(len(cloud.unresolved()), 1)
    cloud.clock().advance(_mins(2))
    assert_equal(len(cloud.unresolved()), 0)
    _ = _accepted(cloud.acquire(_request("a1")))
    assert_equal(cloud.launched(), 1)


def test_a_restart_of_the_caller_forgets_unresolved_ids_and_not_machines() raises:
    """A program that restarts forgets the acquires it has no answer for and
    the machines stay: after the restart nothing is unresolved and the landed
    machine is still running; catches a restart that loses machines."""
    var cloud = _cloud(Billing.Lambda)
    cloud.script(Call.Acquire, [Step.Lost(True)])
    _ = cloud.acquire(_request("a1"))
    assert_equal(len(cloud.unresolved()), 1)
    cloud.forget_calls_in_flight()
    assert_equal(len(cloud.unresolved()), 0)
    assert_equal(len(cloud.running()), 1)


def test_a_429_storm_makes_no_machine_ends_none_and_passes_when_it_ends() raises:
    """The 429 answers: an acquire is deferred by the fixed wait and makes
    nothing, a list fails, and a release answers Unknown and ends nothing, so
    the machine keeps billing. Then the storm ends and the same calls work;
    catches a 429 that launches or releases, and one that is read as an
    answer."""
    var cloud = _cloud(Billing.Lambda)
    cloud.script_forever(Call.Acquire, Step.Throttled())
    for _ in range(3):
        assert_equal(
            cloud.acquire(_request("a1")), Acquired.Deferred(THROTTLE_WAIT_MS)
        )
    assert_equal(cloud.launched(), 0)
    assert_equal(len(cloud.unresolved()), 0)
    cloud.script_forever(Call.Acquire, Step.Pass())
    var id = _launch(cloud, "a1")

    cloud.script_forever(Call.List, Step.Throttled())
    cloud.script_forever(Call.Release, Step.Throttled())
    var error = _list_error(cloud)
    assert_true("429" in error, error)
    cloud.clock().advance(_mins(3))
    assert_equal(cloud.release(id), Released.Unknown())
    assert_true(_only(cloud.running(), id))
    assert_equal(cloud.bill(), _owed(180_000))

    cloud.script_forever(Call.List, Step.Pass())
    cloud.script_forever(Call.Release, Step.Pass())
    assert_equal(len(cloud.list()), 1)
    assert_true(cloud.release(id).is_terminating())
    assert_equal(len(cloud.running()), 0)


def test_a_list_that_fails_says_so_and_is_never_an_empty_list() raises:
    """The three ways a list fails, each with its own words and none as an
    empty list; a queued step is used once and the repeated step after it, and
    the calls are all counted; catches a failed list that reads as empty."""
    var cloud = _cloud(Billing.Lambda)
    _ = _launch(cloud, "a1")
    cloud.script(
        Call.List,
        [Step.Refuse(RefusalCode.Denied), Step.Lost(False), Step.Throttled()],
    )
    assert_equal(_list_error(cloud), "the list was refused")
    assert_equal(_list_error(cloud), "the list timed out")
    assert_equal(_list_error(cloud), "the list was throttled (429)")
    assert_equal(len(cloud.list()), 1)
    cloud.script_forever(Call.List, Step.Lost(False))
    assert_true(_list_error(cloud) != "no raise")
    assert_true(_list_error(cloud) != "no raise")
    assert_equal(cloud.count(Call.List), 6)


def test_a_release_reads_terminating_and_then_gone_after_the_removal_delay() raises:
    """A release that works: the first answer is `Terminating` (the machine
    reads `terminating` in a list), a later one after the removal delay is
    `Gone`, the machine is then out of the list, a read by id says gone, and
    nothing runs; catches a release that reads gone at once and one that never
    does."""
    var cloud = _cloud(Billing.Lambda)
    var id = _launch(cloud, "a1")
    cloud.clock().advance(_mins(5))
    assert_false(cloud.is_gone(id))
    assert_equal(
        cloud.release(id), Released.Terminating(HostStatus.Terminating())
    )
    assert_equal(cloud.list()[0].status, HostStatus.Terminating())
    assert_equal(len(cloud.running()), 0)
    assert_false(cloud.is_gone(id))
    cloud.clock().advance(_secs(20))
    assert_true(cloud.is_gone(id))
    assert_equal(cloud.release(id), Released.Gone())
    assert_equal(len(cloud.list()), 0)


def test_releasing_twice_bills_to_the_first_release() raises:
    """A machine released at 90 s and released again an hour later is billed
    two minutes; catches a release that restarts the clock of the bill."""
    var cloud = _cloud(Billing.Lambda)
    var id = _launch(cloud, "a1")
    cloud.clock().advance(_secs(90))
    _ = cloud.release(id)
    cloud.clock().advance(_mins(60))
    _ = cloud.release(id)
    assert_equal(cloud.bill(), _owed(120_000))


def test_a_release_of_an_id_the_cloud_never_issued_is_refused_as_foreign() raises:
    """An id the cloud never issued is refused as foreign and is never `Gone`;
    catches a foreign id read as a machine that is gone."""
    var cloud = _cloud(Billing.Lambda)
    _ = _launch(cloud, "a1")
    var stranger = HostRef("i-not-ours")
    assert_equal(cloud.release(stranger), Released.Refused(Claim.Foreign))
    assert_equal(len(cloud.running()), 1)
    assert_true(cloud.is_gone(stranger), "a read by id of a stranger is a 404")


def test_a_release_that_is_refused_forever_ends_nothing_and_the_bill_keeps_running() raises:
    """Every release answers `Refused`, the machine stays running and billing
    for as long as the refusal lasts, and it is never `Gone`; catches a
    refusal that ends the machine, and one that reads as gone."""
    var cloud = _cloud(Billing.Lambda)
    var id = _launch(cloud, "a1")
    cloud.script_forever(Call.Release, Step.Refuse(RefusalCode.Denied))
    for hour in range(1, 4):
        cloud.clock().advance(_mins(60))
        assert_equal(cloud.release(id), Released.Refused(Claim.Suspect))
        assert_true(_only(cloud.running(), id))
        assert_false(cloud.is_gone(id))
        assert_equal(cloud.bill(), _owed(UInt64(hour) * 3_600_000))


def _lost_release(landed: Bool) raises:
    var cloud = _cloud(Billing.Lambda)
    var id = _launch(cloud, "a1")
    cloud.script(Call.Release, [Step.Lost(landed)])
    cloud.clock().advance(_secs(30))
    assert_equal(cloud.release(id), Released.Unknown())
    assert_equal(len(cloud.running()) == 0, landed)
    cloud.clock().advance(_mins(10))
    var expected: UInt64 = 11 * 60_000
    if landed:
        expected = 60_000
    assert_equal(cloud.bill(), _owed(expected), "landed " + String(landed))


def test_a_lost_release_answer_is_unknown_whether_or_not_it_landed() raises:
    """A release whose answer is lost is `Unknown` either way, and the effect
    is the script's: one that landed has ended the machine (it stops billing
    and no longer runs), one that did not leaves it running; catches an
    Unknown read as gone, and a lost release that always lands."""
    _lost_release(True)
    _lost_release(False)


def test_a_preempted_machine_stops_billing_when_reclaimed_and_stays_until_released() raises:
    """The machine reads `preempted` in a list, stops running and billing at
    the moment it was reclaimed (not later), still needs a release to be gone,
    and a release afterwards does not move the end of the bill. Preempting an
    id the cloud does not hold changes nothing, and preempting twice keeps the
    first time; catches a preempted machine that bills on, and one that
    vanishes without a release."""
    var cloud = _cloud(Billing.Lambda)
    var id = _launch(cloud, "a1")
    cloud.clock().advance(_mins(5))
    assert_equal(cloud.list()[0].status, HostStatus.Active())
    cloud.preempt(HostRef("nobody"))
    cloud.preempt(id)
    cloud.clock().advance(_mins(1))
    cloud.preempt(id)
    assert_equal(cloud.list()[0].status, HostStatus.Preempted())
    assert_equal(len(cloud.running()), 0)
    cloud.clock().advance(_mins(60))
    assert_equal(cloud.bill(), _owed(5 * 60_000))
    assert_false(cloud.is_gone(id))
    assert_true(cloud.release(id).is_terminating())
    assert_equal(cloud.bill(), _owed(5 * 60_000))
    cloud.clock().advance(_secs(20))
    assert_equal(cloud.release(id), Released.Gone())


def test_a_machine_boots_for_the_boot_time_and_then_reads_active() raises:
    """A machine reads `booting` for the boot time and `active` after, and the
    cloud's truth and an unlagged list agree; catches a machine that is active
    before it has booted."""
    var cloud = _cloud(Billing.Lambda)
    _ = _launch(cloud, "a1")
    cloud.clock().advance(_secs(119))
    assert_equal(cloud.truth()[0].status, HostStatus.Booting())
    cloud.clock().advance(_secs(1))
    assert_equal(cloud.truth()[0].status, HostStatus.Active())
    assert_true(cloud.truth()[0] == cloud.list()[0])
    assert_equal(len(cloud.truth()), len(cloud.list()))


def test_a_list_with_lag_shows_the_cloud_as_it_was_that_long_ago() raises:
    """A list that lags the truth by 90 s: a machine launched now is not in
    the list yet though the cloud holds it, it appears once the lag has
    passed, showing the status it had 90 s ago, and a released machine goes on
    showing as it was until the lag has passed both its release and its
    removal; catches a lag that hides nothing, one that shows the truth, and
    one that never lets a release show."""
    var cloud = _cloud(Billing.Lambda)
    var knobs = cloud.knobs()
    knobs.list_lag_ms = _secs(90)
    cloud.set_knobs(knobs)
    var id = _launch(cloud, "a1")
    assert_equal(len(cloud.list()), 0)
    assert_equal(len(cloud.truth()), 1)
    cloud.clock().advance(_secs(90))
    assert_equal(cloud.list()[0].status, HostStatus.Booting())
    cloud.clock().advance(_secs(210))
    assert_equal(cloud.list()[0].status, HostStatus.Active())
    _ = cloud.release(id)
    cloud.clock().advance(_secs(30))
    assert_equal(len(cloud.truth()), 0, "removed in the truth")
    assert_equal(cloud.list()[0].status, HostStatus.Active())
    cloud.clock().advance(_secs(70))
    assert_equal(cloud.list()[0].status, HostStatus.Terminating())
    cloud.clock().advance(_secs(20))
    assert_equal(len(cloud.list()), 0)


def test_every_call_is_recorded_in_order() raises:
    """Every call of every kind is counted, in order, whether it worked or
    not, which is what lets a test prove that a call was never made; catches a
    call that is not recorded."""
    var cloud = _cloud(Billing.Lambda)
    var id = _launch(cloud, "a1")
    _ = _catalog(cloud)
    assert_equal(len(cloud.checks()), 0)
    _ = cloud.list()
    _ = cloud.host_prep(_offer(Optional[UInt64]()))
    _ = cloud.payload_limit()
    _ = cloud.unresolved()
    _ = cloud.is_gone(id)
    _ = cloud.release(id)
    var expected = [
        Call.Acquire,
        Call.Catalog,
        Call.Checks,
        Call.List,
        Call.HostPrep,
        Call.PayloadLimit,
        Call.Unresolved,
        Call.IsGone,
        Call.Release,
    ]
    var calls = cloud.calls()
    assert_equal(len(calls), len(expected))
    for i in range(len(expected)):
        assert_true(calls[i] == expected[i], String(i) + ": " + String(calls[i]))
    assert_equal(cloud.count(Call.Acquire), 1)
    assert_equal(cloud.count(Call.Release), 1)


def test_the_knobs_the_clone_and_the_clock_behave() raises:
    """The limits and delays start at their defaults and read back as set, a
    copy is the same cloud and shares its clock, the cloud has no host
    preparation and states its payload limit, and a clock moved past its
    largest value wraps as Rust's `fetch_add` does; catches a default that
    drifts and a copy that forks."""
    var cloud = _cloud(Billing.Aws)
    var knobs = Knobs()
    assert_true(cloud.knobs() == knobs)
    assert_equal(knobs.boot_ms, _secs(120))
    assert_equal(knobs.remove_lag_ms, _secs(20))
    assert_equal(knobs.unknown_hold_ms, _mins(30))
    assert_false(Bool(knobs.quota))
    assert_false(Bool(knobs.capacity))
    assert_equal(knobs.list_lag_ms, 0)
    var copy = cloud.copy()
    _ = _launch(copy, "a1")
    assert_equal(cloud.launched(), 1)
    copy.clock().advance(_secs(1))
    assert_equal(cloud.clock().now_ms(), START + 1_000)
    assert_equal(len(cloud.host_prep(_offer(Optional[UInt64]()))), 0)
    assert_equal(cloud.payload_limit(), PAYLOAD_LIMIT)
    var far = FakeClock(0)
    far.advance(UInt64.MAX)
    assert_equal(far.now_ms(), UInt64.MAX)
    far.advance(1)
    assert_equal(far.now_ms(), 0)


def test_an_unpriced_offer_is_refused_and_not_billed_as_free() raises:
    """An offer with no price in the cloud's catalog is refused (a shape
    refusal) and makes nothing, rather than being launched and billed nothing;
    catches an oracle that would under-report a machine."""
    var offers = List[Offer]()
    offers.append(_offer(Optional[UInt64]()))
    var cloud = ElasticFake(FakeClock(START), Billing.Lambda, offers^)
    assert_true(_refused_code(cloud.acquire(_request("a1"))) == RefusalCode.Shape)
    assert_equal(cloud.launched(), 0)


def test_knobs_compare_field_by_field_and_write_their_debug_form() raises:
    """Knobs are equal only when every field matches (a set limit differs from
    none and from another value) and write as Rust's `Debug` does; catches a
    comparison that ignores a limit or a text that drops one."""
    var a = Knobs(Optional[Int](3), Optional[Int](), 1, 2, 3, 4)
    var same = Knobs(Optional[Int](3), Optional[Int](), 1, 2, 3, 4)
    assert_true(a == same)
    assert_false(a != same)
    assert_true(a != Knobs(Optional[Int](4), Optional[Int](), 1, 2, 3, 4))
    assert_true(a != Knobs(Optional[Int](), Optional[Int](), 1, 2, 3, 4))
    assert_true(a != Knobs(Optional[Int](3), Optional[Int](5), 1, 2, 3, 4))
    assert_true(a != Knobs(Optional[Int](3), Optional[Int](), 9, 2, 3, 4))
    assert_equal(
        String(a),
        "Knobs { quota: Some(3), capacity: None, boot_ms: 1, list_lag_ms: 2,"
        " remove_lag_ms: 3, unknown_hold_ms: 4 }",
    )


def test_bills_order_by_value_and_write_their_value() raises:
    """Bills compare by their value in every direction and write as
    `Bill(<value>)`, and each billing writes its name and differs from the
    others; catches an ordering that is reversed or a name that is wrong."""
    var small = Bill(5)
    var big = Bill(7)
    assert_true(small == Bill(5))
    assert_false(small != Bill(5))
    assert_true(small != big)
    assert_true(small < big)
    assert_true(small <= big)
    assert_true(small <= Bill(5))
    assert_false(big <= small)
    assert_true(big > small)
    assert_false(small > big)
    assert_true(big >= small)
    assert_true(big >= Bill(7))
    assert_false(small >= big)
    assert_equal(String(big), "Bill(7)")
    assert_true(Billing.Aws == Billing.Aws)
    assert_false(Billing.Aws != Billing.Aws)
    assert_true(Billing.Aws != Billing.Gce)
    assert_equal(String(Billing.Lambda), "Lambda")
    assert_equal(String(Billing.Aws), "Aws")
    assert_equal(String(Billing.Gce), "Gce")
    assert_equal(String(Billing.Tpu), "Tpu")


def test_calls_order_as_declared_and_write_their_variant_names() raises:
    """Every kind of call writes its variant name and the kinds order as they
    are declared; catches a name that is swapped and an ordering that is not
    the declaration order."""
    var calls = List[Call]()
    calls.append(Call.Id)
    calls.append(Call.CanLaunch)
    calls.append(Call.Capabilities)
    calls.append(Call.Catalog)
    calls.append(Call.Capacity)
    calls.append(Call.Checks)
    calls.append(Call.HostPrep)
    calls.append(Call.PayloadLimit)
    calls.append(Call.List)
    calls.append(Call.Acquire)
    calls.append(Call.Release)
    calls.append(Call.Unresolved)
    calls.append(Call.IsGone)
    calls.append(Call.VerifyInstance)
    calls.append(Call.Events)
    var names = List[String]()
    names.append("Id")
    names.append("CanLaunch")
    names.append("Capabilities")
    names.append("Catalog")
    names.append("Capacity")
    names.append("Checks")
    names.append("HostPrep")
    names.append("PayloadLimit")
    names.append("List")
    names.append("Acquire")
    names.append("Release")
    names.append("Unresolved")
    names.append("IsGone")
    names.append("VerifyInstance")
    names.append("Events")
    for i in range(len(calls)):
        assert_equal(String(calls[i]), names[i])
        assert_true(calls[i] == calls[i])
        assert_false(calls[i] != calls[i])
        assert_true(calls[i] <= calls[i])
        assert_true(calls[i] >= calls[i])
        assert_false(calls[i] < calls[i])
        assert_false(calls[i] > calls[i])
        for j in range(i + 1, len(calls)):
            assert_true(calls[i] != calls[j])
            assert_true(calls[i] < calls[j])
            assert_true(calls[i] <= calls[j])
            assert_true(calls[j] > calls[i])
            assert_true(calls[j] >= calls[i])
            assert_false(calls[j] < calls[i])
            assert_false(calls[i] >= calls[j])


def test_steps_compare_by_kind_and_payload_and_write_their_debug_form() raises:
    """Steps are equal when their kind and the field of that kind match, tell
    their kind, and write as Rust's `Debug` does; catches a refusal compared
    without its code, a loss compared without `landed` and a wrong text."""
    assert_true(Step.Pass() == Step.Pass())
    assert_false(Step.Pass() != Step.Pass())
    assert_true(Step.Pass() != Step.Throttled())
    assert_true(Step.Throttled() == Step.Throttled())
    assert_true(Step.Throttled().is_throttled())
    assert_false(Step.Pass().is_throttled())
    assert_true(Step.Pass().is_pass())
    assert_true(Step.Refuse(RefusalCode.Quota).is_refuse())
    assert_true(Step.Lost(True).is_lost())
    assert_true(Step.Refuse(RefusalCode.Quota) == Step.Refuse(RefusalCode.Quota))
    assert_true(Step.Refuse(RefusalCode.Quota) != Step.Refuse(RefusalCode.Capacity))
    assert_true(Step.Lost(True) == Step.Lost(True))
    assert_true(Step.Lost(True) != Step.Lost(False))
    assert_true(Step.Lost(False) != Step.Refuse(RefusalCode.Quota))
    assert_equal(String(Step.Pass()), "Pass")
    assert_equal(String(Step.Refuse(RefusalCode.Quota)), "Refuse(Quota)")
    assert_equal(String(Step.Lost(True)), "Lost { landed: true }")
    assert_equal(String(Step.Lost(False)), "Lost { landed: false }")
    assert_equal(String(Step.Throttled()), "Throttled")


def _user_data_error(cloud: ElasticFake, n: Int) -> String:
    """The error text of `user_data(n)`; `no raise` when it answers."""
    try:
        _ = cloud.user_data(n)
        return String("no raise")
    except e:
        return String(e)


def test_user_data_reads_the_payload_of_a_launched_machine_and_raises_past_them() raises:
    """The user data of the first machine is the payload it was launched with,
    and a read of a machine that was not launched (or a negative one) raises
    with the count it needs; catches a read of the wrong machine and a read
    past the end that answers."""
    var cloud = _cloud(Billing.Aws)
    assert_equal(
        _user_data_error(cloud, 0),
        "user_data: fewer than 1 machines were launched",
    )
    _ = _launch(cloud, "a1")
    assert_equal(cloud.user_data(0), "user-data-MARKER")
    assert_equal(
        _user_data_error(cloud, 1),
        "user_data: fewer than 2 machines were launched",
    )
    assert_equal(
        _user_data_error(cloud, -1),
        "user_data: fewer than 0 machines were launched",
    )


def test_an_offer_matches_only_in_its_own_zone() raises:
    """An acquire for the offer id in another zone, or with no zone while the
    catalog names one, is refused as a shape and makes nothing, and a catalog
    offer with no zone matches a request with none; catches a match on the
    offer id alone."""
    var cloud = _cloud(Billing.Aws)
    var other = _request("a1")
    other.offer.zone = Optional[String]("z2")
    assert_true(_refused_code(cloud.acquire(other)) == RefusalCode.Shape)
    var none = _request("a2")
    none.offer.zone = Optional[String]()
    assert_true(_refused_code(cloud.acquire(none)) == RefusalCode.Shape)
    assert_equal(cloud.launched(), 0)
    var offer = _offer(Optional[UInt64](PRICE))
    offer.zone = Optional[String]()
    var offers = List[Offer]()
    offers.append(offer^)
    var zoneless = ElasticFake(FakeClock(START), Billing.Aws, offers^)
    var request = _request("a3")
    request.offer.zone = Optional[String]()
    _ = _accepted(zoneless.acquire(request))
    var with_zone = _request("a4")
    assert_true(_refused_code(zoneless.acquire(with_zone)) == RefusalCode.Shape)
    assert_equal(zoneless.launched(), 1)


def test_lost_acquires_that_landed_are_tracked_per_id_across_repeats() raises:
    """Lost answers for several ids, in any order, each hold their own id
    unresolved; a repeat of an id after its hold ran out and its machine was
    released, lost again and landed, still counts as the machine, and lost
    again without landing counts as unanswered; catches a record that mixes
    ids up or keeps the machine of an earlier loss."""
    var cloud = _cloud(Billing.Lambda)
    cloud.script(Call.Acquire, [Step.Lost(True), Step.Lost(True)])
    _ = cloud.acquire(_request("b1"))
    _ = cloud.acquire(_request("a1"))
    assert_equal(cloud.launched(), 2)
    assert_equal(len(cloud.unresolved()), 2)
    assert_true(cloud.acquire(_request("b1")).is_deferred())
    assert_true(cloud.acquire(_request("a1")).is_deferred())
    cloud.clock().advance(_mins(31))
    assert_equal(len(cloud.unresolved()), 0)
    var ids = cloud.running()
    for i in range(len(ids)):
        _ = cloud.release(ids[i])
    cloud.script(Call.Acquire, [Step.Lost(True)])
    _ = cloud.acquire(_request("a1"))
    assert_equal(cloud.launched(), 3)
    assert_equal(len(cloud.unresolved()), 1)
    cloud.clock().advance(_mins(31))
    var again = cloud.running()
    for i in range(len(again)):
        _ = cloud.release(again[i])
    cloud.script(Call.Acquire, [Step.Lost(False)])
    _ = cloud.acquire(_request("a1"))
    assert_equal(cloud.launched(), 3)
    assert_equal(len(cloud.unresolved()), 1)


def main() raises:
    test_a_lost_answer_that_did_not_land_holds_the_id_until_the_hold_runs_out()
    test_a_restart_of_the_caller_forgets_unresolved_ids_and_not_machines()
    test_a_429_storm_makes_no_machine_ends_none_and_passes_when_it_ends()
    test_a_list_that_fails_says_so_and_is_never_an_empty_list()
    test_a_release_reads_terminating_and_then_gone_after_the_removal_delay()
    test_releasing_twice_bills_to_the_first_release()
    test_a_release_of_an_id_the_cloud_never_issued_is_refused_as_foreign()
    test_a_release_that_is_refused_forever_ends_nothing_and_the_bill_keeps_running()
    test_a_lost_release_answer_is_unknown_whether_or_not_it_landed()
    test_a_preempted_machine_stops_billing_when_reclaimed_and_stays_until_released()
    test_a_machine_boots_for_the_boot_time_and_then_reads_active()
    test_a_list_with_lag_shows_the_cloud_as_it_was_that_long_ago()
    test_every_call_is_recorded_in_order()
    test_the_knobs_the_clone_and_the_clock_behave()
    test_an_unpriced_offer_is_refused_and_not_billed_as_free()
    test_knobs_compare_field_by_field_and_write_their_debug_form()
    test_bills_order_by_value_and_write_their_value()
    test_calls_order_as_declared_and_write_their_variant_names()
    test_steps_compare_by_kind_and_payload_and_write_their_debug_form()
    test_user_data_reads_the_payload_of_a_launched_machine_and_raises_past_them()
    test_an_offer_matches_only_in_its_own_zone()
    test_lost_acquires_that_landed_are_tracked_per_id_across_repeats()
    print("test_cloud_more: PASS")
