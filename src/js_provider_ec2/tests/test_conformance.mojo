# =============================================================================
# test_conformance.mojo: the provider contract's conformance suite on the EC2
# provider over the in-memory account, and the provider's own answers to the
# calls the suite leaves to each provider: its name, what it offers, what it
# counts and that it sends no notices.
#
# The port of crates/js-provider-ec2/tests/offline/conformance.rs by name,
# except a_catalog_call_that_panics_is_an_error_and_the_provider_goes_on (Mojo has
# no panic to catch; the blocking catalog call of Rust has no counterpart, the
# catalog is read when its future is polled). The Rust `Ec2Rig(Rig)` is `_Ec2Rig`,
# a `js_elastic_conformance.Rig` over the package's rig (js_provider_ec2.rig, whose
# API test_acquire.mojo lists). The provider can launch, so `run_all` is the suite
# for it.
#
# A quota read that failed is a warning in Rust and the test reads the log; the
# log has no capture sink in Mojo, so a_quota_read_that_failed_... asserts that the
# offers stand (the notes themselves are test_catalog.mojo's).
#
# The API these tests assume of the provider (js_provider_ec2/provider.mojo): the
# `CapacityProvider` calls, `PROVIDER_NAME` (comptime String "ec2") and
# `PAYLOAD_LIMIT` (comptime Int 16_384).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from async_api.token import CancellationToken
from clock import ManualClock

from js_elastic import (
    AcquireId,
    AcquireRequest,
    Acquired,
    BootPayload,
    Capacity,
    HostName,
    HostRef,
    Offer,
    ProviderCaps,
    ProviderError,
    RefusalCode,
    SchedulerId,
    block_on,
)
from js_elastic_conformance import FOREIGN_ACQUIRE, OTHER_SCHEDULER, Rig, run_all
from js_types import Model, ProviderId

from js_provider_ec2.api import Action
from js_provider_ec2.error import ApiError
from js_provider_ec2.identity import FakeIdentityVerifier
from js_provider_ec2.launch import InstanceState, Tag
from js_provider_ec2.model import GpuInfo
from js_provider_ec2.provider import PAYLOAD_LIMIT, PROVIDER_NAME, Ec2Provider
from js_provider_ec2.rig import (
    KEY,
    SCHEDULER,
    ZONE,
    Account,
    ask,
    candidate,
    id,
    live,
    marks,
    rig,
    rig_over,
    row,
    settings,
    stranger,
    tag,
    type_info,
)
from js_provider_ec2.rig import Rig as AccountRig

comptime _SECOND_NS: UInt64 = 1_000_000_000
comptime _HOLD_NS: UInt64 = 600_000_000_000


def _fresh(machines: Int) raises -> AccountRig:
    """A fresh account and provider with room for `machines`, whose catalog
    holds an x86_64 CPU type, an arm64 CPU type and an x86_64 GPU type."""
    return rig(live(machines))


def _refusal(code: RefusalCode) -> ApiError:
    """The error the account answers a launch with for `code`."""
    if code == RefusalCode.Capacity:
        return ApiError.answered("InsufficientInstanceCapacity")
    if code == RefusalCode.Quota:
        return ApiError.answered("InstanceLimitExceeded")
    if code == RefusalCode.Shape:
        return ApiError.answered("InvalidParameterValue")
    return ApiError.answered("UnauthorizedOperation")


struct _Ec2Rig(Rig, Movable):
    """The provider under the suite: a fresh account and provider for each
    case, with room for as many machines as the case asks for."""

    comptime P = Ec2Provider[Account, ManualClock, FakeIdentityVerifier]

    var inner: AccountRig

    def __init__(out self, var inner: AccountRig):
        self.inner = inner^

    def provider(self) raises -> Self.P:
        return self.inner.provider.copy()

    def scheduler(self) raises -> SchedulerId:
        return SchedulerId.new(SCHEDULER)

    def request(self, acquire: AcquireId) raises -> AcquireRequest:
        return AcquireRequest(
            acquire=acquire.copy(),
            pool="pool-a",
            name=HostName.derive(self.scheduler(), acquire),
            offer=candidate(),
            lifetime_ms=Optional[UInt64](),
            labels=List[Tuple[String, String]](),
            payload=BootPayload("user-data"),
        )

    def make_room(mut self, machines: UInt32) raises:
        self.inner = _fresh(Int(machines))

    def refuse_next(mut self, code: RefusalCode) raises:
        self.inner.account.fake.fail_next(Action.RunInstances(), _refusal(code))

    def lose_next_answer_that_landed(mut self) raises:
        self.inner.account.fake.lose_after_next(Action.RunInstances(), ApiError.Timeout())

    def lose_next_answer_that_did_not_land(mut self) raises:
        self.inner.account.fake.fail_next_call(ApiError.Timeout())

    def lose_next_launch_that_did_not_land(mut self) raises:
        self.inner.account.fake.fail_next(Action.RunInstances(), ApiError.Timeout())

    def fail_read_after_next_terminate(mut self) raises:
        self.inner.account.fake.fail_read_after_next_terminate(ApiError.Timeout())

    def foreign_machine_exists(mut self) raises -> List[HostRef]:
        var theirs = stranger(1)
        var unmarked = stranger(2)
        var other = marks(String(OTHER_SCHEDULER), String(FOREIGN_ACQUIRE))
        self.inner.account.fake.add_instance(row(theirs, InstanceState.Running, other^))
        self.inner.account.fake.add_instance(row(unmarked, InstanceState.Running, List[Tag]()))
        var refs = List[HostRef]()
        refs.append(HostRef(theirs))
        refs.append(HostRef(unmarked))
        return refs^

    def fail_list(mut self) raises:
        self.inner.account.fake.fail_next(
            Action.DescribeInstances(), ApiError.Transport("the connection was reset")
        )

    def forget(mut self, gone: HostRef) raises:
        self.inner.account.fake.remove_instance(id(gone.as_str()))

    def throttle_reads(mut self) raises:
        self.inner.account.fake.fail_next(Action.DescribeInstances(), ApiError.answered("RequestLimitExceeded"))

    def outwait_unresolved(mut self) raises:
        self.inner.clock.advance_ns(_HOLD_NS + _SECOND_NS)

    def launches(self) raises -> Int:
        return self.inner.account.fake.launched()

    def terminates(self) raises -> Int:
        return self.inner.account.fake.terminates()


def _offers(r: AccountRig) raises -> List[Offer]:
    """The offers of the provider's catalog."""
    return block_on(r.provider.catalog(), CancellationToken.never())


def _catalog_error(r: AccountRig) -> Optional[ProviderError]:
    try:
        _ = block_on(r.provider.catalog(), CancellationToken.never())
    except e:
        return Optional[ProviderError](e^)
    return Optional[ProviderError]()


def _capacity(supplied: UInt32, can_add: UInt32) -> Capacity:
    return Capacity(supplied=supplied, can_add=Optional[UInt32](can_add))


def test_the_ec2_provider_passes_the_provider_conformance_suite() raises:
    """Runs every case of the suite against the provider over the in-memory
    account; each case names the rule of the contract it pins
    (`js_elastic_conformance`)."""
    var under_test = _Ec2Rig(_fresh(1))
    run_all(under_test)


def test_the_provider_is_named_ec2_launches_and_sends_no_notices() raises:
    """The provider's name is ec2 and a valid provider id; it launches; it sends
    no notices (a reclaimed spot instance shows in a list); it asks the boot
    payload for no step beyond what the image carries; it has no check of its
    own; and the payload limit is the 16 KB the cloud takes as user data."""
    var r = _fresh(1)
    assert_equal(r.provider.id().as_str(), "ec2")
    assert_equal(r.provider.id().as_str(), String(PROVIDER_NAME))
    assert_true(r.provider.id() == ProviderId.new("ec2"))
    assert_true(r.provider.can_launch())
    assert_false(Bool(r.provider.events()))
    assert_equal(len(r.provider.host_prep(candidate())), 0)
    assert_equal(r.provider.payload_limit(), 16_384)
    assert_equal(PAYLOAD_LIMIT, 16_384)
    assert_equal(len(r.provider.checks()), 0)


def test_the_capabilities_are_linux_both_architectures_and_the_tables_gpu_models() raises:
    """The capabilities before any catalog is read are Linux, both
    architectures an offer states, the canonical models of the GPUs the
    translation table names (the A100 and the H100, once each), a whole machine
    and host ports. It catches capabilities kept as a second list beside the
    table the catalog reads."""
    var r = _fresh(1)
    var expected = ProviderCaps.new(
        ["linux"],
        ["arm64", "x86_64"],
        [Model.parse("nvidia-a100"), Model.parse("nvidia-h100")],
        True,
        True,
    )
    assert_true(r.provider.capabilities() == expected)


def test_capabilities_cover_a_gpu_the_catalog_has_carried() raises:
    """Every offer of the catalog is inside the capabilities, and a GPU the
    translation table does not name, which reaches the catalog as its own
    spelling, is inside them once a catalog has carried it (and not before). It
    catches capabilities that leave an offer out, which would refuse a job the
    provider could serve."""
    var r = _fresh(1)
    var gpus = List[GpuInfo]()
    gpus.append(GpuInfo(name="Sample Grace", manufacturer="NVIDIA", count=1, memory_mib=16 * 1024))
    r.account.fake.add_instance_type(type_info("g9g.xlarge", 4, "arm64", gpus^))
    r.account.fake.add_zone_offering("g9g.xlarge", ZONE)
    r.account.fake.add_on_demand_price("g9g.xlarge", "1.5")
    var before = r.provider.capabilities()
    var offers = _offers(r)
    var grace = Optional[Offer]()
    for offer in offers:
        if offer.id == "g9g.xlarge/on-demand":
            grace = Optional[Offer](offer.copy())
    assert_true(Bool(grace))
    assert_false(before.covers(grace.value()))
    var after = r.provider.capabilities()
    for offer in offers:
        assert_true(after.covers(offer), offer.id)
    assert_equal(len(after.accelerators()), len(before.accelerators()) + 1)
    assert_true(after.arch() == before.arch())


def test_the_catalog_is_the_settings_types_in_their_zones() raises:
    """The catalog the provider returns is one offer for each zone and purchase
    option of the types its settings list, the architecture of each, in the
    order the catalog reads; a call that fails answers an error with the
    account's words and the next call answers again."""
    var r = _fresh(1)
    var offers = _offers(r)
    var ids: List[String] = [
        "c9g.large/on-demand",
        "c9g.large/spot",
        "m9.large/on-demand",
        "m9.large/spot",
        "p9.24xlarge/on-demand",
        "p9.24xlarge/spot",
    ]
    var arches: List[String] = ["arm64", "arm64", "x86_64", "x86_64", "x86_64", "x86_64"]
    assert_equal(len(offers), len(ids))
    for i in range(len(ids)):
        assert_equal(offers[i].id, ids[i])
        assert_equal(offers[i].arch, arches[i], ids[i])
        assert_equal(offers[i].zone.value(), "zone-a1")
    r.account.fake.fail_next(
        Action.DescribeInstanceTypeOfferings(), ApiError.answered("RequestLimitExceeded")
    )
    var failed = _catalog_error(r)
    assert_true(Bool(failed))
    assert_true(
        failed.value()
        == ProviderError("DescribeInstanceTypeOfferings failed: throttled (RequestLimitExceeded)")
    )
    assert_equal(len(_offers(r)), 6)


def test_a_quota_read_that_failed_leaves_the_offers_standing() raises:
    """A quota the catalog cannot read does not fail the catalog: the offers
    are returned, six of them, as when every quota reads. It catches a quota
    failure that fails the whole catalog."""
    var r = _fresh(1)
    r.account.fake.fail_always(Action.GetServiceQuota(), ApiError.answered("RequestLimitExceeded"))
    assert_equal(len(_offers(r)), 6)


def test_capacity_counts_what_the_launch_guard_counts() raises:
    """`capacity` counts against `max_machines` what the launch guard counts: a
    launched instance is supplied and counted, from the launch's answer and with
    no call of its own; an instance with some of our marks, not all, counts and
    is not supplied (a terminated one neither); an instance a list shows
    terminated is neither supplied nor counted. It catches a bound that leaves
    out what the guard counts, which would promise launches the guard refuses,
    and a count read from the account on every call."""
    var r = _fresh(4)
    assert_true(r.provider.acquire(ask("a1")).is_accepted())
    var calls = len(r.account.fake.actions())
    assert_equal(r.provider.capacity(), _capacity(1, 3))
    assert_equal(len(r.account.fake.actions()), calls, "capacity makes no call")
    var renamed = List[Tag]()
    renamed.append(tag("js-scheduler", SCHEDULER))
    r.account.fake.add_instance(row(stranger(10), InstanceState.Running, renamed.copy()))
    r.account.fake.add_instance(row(stranger(11), InstanceState.Terminated, renamed.copy()))
    _ = r.provider.list()
    assert_equal(r.provider.capacity(), _capacity(1, 2))
    var launched = r.account.fake.instances()[0].copy()
    r.account.fake.set_state(launched.id, InstanceState.Terminated)
    _ = r.provider.list()
    assert_equal(r.provider.capacity(), _capacity(0, 3))


def test_a_restarted_provider_counts_what_a_list_shows() raises:
    """A provider over the same account that restarted, and so remembers
    nothing, has the same capacity once a list has run. It catches a count that
    is only kept from the launches of this run."""
    var first = rig(live(3))
    assert_true(first.provider.acquire(ask("a1")).is_accepted())
    assert_true(first.provider.acquire(ask("a2")).is_accepted())
    var restarted = rig_over(first.account.copy(), live(3))
    assert_equal(restarted.provider.capacity().supplied, UInt32(0))
    assert_equal(len(restarted.provider.list()), 2)
    assert_equal(restarted.provider.capacity(), _capacity(2, 1))


def test_the_provider_reads_the_clock_it_was_given() raises:
    """The manual clock handed to the provider is the one it reads: a hold set
    to five seconds is deferred by exactly that when the launch got no answer,
    and runs out when the clock moves past it and not before. It catches a
    provider that reads another clock."""
    var account = Account.new()
    var clock = ManualClock()
    var config = live(1).with_unknown_hold(5 * _SECOND_NS)
    var provider = Ec2Provider[Account, ManualClock, FakeIdentityVerifier](
        account.copy(), clock.copy(), settings(), config, FakeIdentityVerifier.new(String(KEY))
    )
    account.fake.fail_next(Action.RunInstances(), ApiError.Timeout())
    assert_equal(provider.acquire(ask("a1")), Acquired.Unknown())
    assert_equal(provider.acquire(ask("a1")), Acquired.Deferred(5_000))
    clock.advance_ns(6 * _SECOND_NS)
    assert_true(provider.acquire(ask("a1")).is_accepted())


def main() raises:
    test_the_ec2_provider_passes_the_provider_conformance_suite()
    test_the_provider_is_named_ec2_launches_and_sends_no_notices()
    test_the_capabilities_are_linux_both_architectures_and_the_tables_gpu_models()
    test_capabilities_cover_a_gpu_the_catalog_has_carried()
    test_the_catalog_is_the_settings_types_in_their_zones()
    test_a_quota_read_that_failed_leaves_the_offers_standing()
    test_capacity_counts_what_the_launch_guard_counts()
    test_a_restarted_provider_counts_what_a_list_shows()
    test_the_provider_reads_the_clock_it_was_given()
    print("test_conformance: PASS")
