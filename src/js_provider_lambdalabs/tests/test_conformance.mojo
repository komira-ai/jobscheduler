# =============================================================================
# test_conformance.mojo: the provider conformance cases on fakes: the Lambda
# provider over the in-memory account against the provider contract's
# conformance suite (js_elastic_conformance), and its own answers to the calls
# the suite leaves to each provider: its name, what it offers, what it counts
# and that it sends no notices.
#
# The port of crates/js-provider-lambdalabs/tests/offline/conformance.rs, all
# six tests by name. The Rust `LambdaRig(Rig)` is `_LambdaRig`, a
# `js_elastic_conformance.Rig` over the package's `Rig` (the rig module of the
# package: fake account, manual clock, provider). Lambda can launch, so
# `run_all` is the suite for it; `run_all_registered` is for providers that
# cannot launch and is not used. The trait object of the Rust test is the
# generic parameter of `Rig.P`.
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
    Hello,
    HostName,
    HostRef,
    HostStatus,
    Observed,
    ProviderCaps,
    RefusalCode,
    SchedulerId,
    block_on,
)
from js_elastic_conformance import FOREIGN_ACQUIRE, OTHER_SCHEDULER, Rig, run_all
from js_types import Model, ProviderId

from js_provider_lambdalabs import (
    ACQUIRE_TAG,
    POOL_TAG,
    SCHEDULER_TAG,
    ApiError,
    Architecture,
    Call,
    ErrorCode,
    FakeLambda,
    InstanceTypeOffer,
    Tag,
)
from js_provider_lambdalabs.provider import PROVIDER_NAME, LambdaProvider
from js_provider_lambdalabs.rig import SCHEDULER, ask, candidate, host, id, live, offer, rig, rig_with, row, tag
from js_provider_lambdalabs.rig import Rig as AccountRig

comptime _DAY_NS: UInt64 = 24 * 60 * 60 * 1_000_000_000


def _fresh(machines: Int) raises -> AccountRig:
    """A fresh account and provider with room for `machines`, no space between
    launches, and a catalog of an x86_64 type and an arm64 one."""
    var fresh = rig(live(machines).launch_interval_ms(0))
    var types = List[InstanceTypeOffer]()
    types.append(offer("gpu_1x_h100_sxm5", 75, 1, Architecture.X86_64(), ["region-a"]))
    types.append(offer("gpu_8x_h100_sxm5", 1200, 8, Architecture.Arm64(), ["region-a"]))
    fresh.fake.set_offers(types^)
    return fresh^


def _refusal(code: RefusalCode) -> ApiError:
    """The error the API answers a launch with for `code`."""
    if code == RefusalCode.Capacity:
        return ApiError.Api(400, ErrorCode.InsufficientCapacity(), Optional[String]())
    if code == RefusalCode.Quota:
        return ApiError.Api(400, ErrorCode.QuotaExceeded(), Optional[String]())
    if code == RefusalCode.Shape:
        return ApiError.Api(400, ErrorCode.InvalidParameters(), Optional[String]())
    return ApiError.Api(403, ErrorCode.Forbidden(), Optional[String]())


struct _LambdaRig(Rig, Movable):
    """The provider under the suite: a fresh account and provider for each
    case."""

    comptime P = LambdaProvider[FakeLambda, ManualClock]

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
            offer=candidate("region-a"),
            lifetime_ms=Optional[UInt64](),
            labels=List[Tuple[String, String]](),
            payload=BootPayload("user-data"),
        )

    def make_room(mut self, machines: UInt32) raises:
        self.inner = _fresh(Int(machines))

    def refuse_next(mut self, code: RefusalCode) raises:
        self.inner.fake.fail_next(Call.Launch, _refusal(code))

    def lose_next_answer_that_landed(mut self) raises:
        self.inner.fake.lose_response(Call.Launch, ApiError.Transport("the connection was reset"))

    def lose_next_answer_that_did_not_land(mut self) raises:
        self.inner.fake.fail_next_call(ApiError.Transport("the call timed out"))

    def lose_next_launch_that_did_not_land(mut self) raises:
        self.inner.fake.fail_next(Call.Launch, ApiError.Transport("the launch timed out"))

    def fail_read_after_next_terminate(mut self) raises:
        # The read before the terminate works; the read after it does not.
        self.inner.fake.pass_next(Call.GetInstance)
        self.inner.fake.fail_next(Call.GetInstance, ApiError.Transport("the read timed out"))

    def foreign_machine_exists(mut self) raises -> List[HostRef]:
        var other = SchedulerId.new(String(OTHER_SCHEDULER))
        var acquire = AcquireId.new(String(FOREIGN_ACQUIRE))
        var name = HostName.derive(other, acquire).as_str()
        var marks = List[Tag]()
        marks.append(tag(String(SCHEDULER_TAG), String(OTHER_SCHEDULER)))
        marks.append(tag(String(ACQUIRE_TAG), String(FOREIGN_ACQUIRE)))
        marks.append(tag(String(POOL_TAG), "pool-a"))
        self.inner.fake.add_instance(row("foreign0001", Optional[String](name), HostStatus.Active(), marks^))
        self.inner.fake.add_instance(row("unmarked0001", Optional[String](), HostStatus.Active(), List[Tag]()))
        var refs = List[HostRef]()
        refs.append(host("foreign0001"))
        refs.append(host("unmarked0001"))
        return refs^

    def fail_list(mut self) raises:
        self.inner.fake.fail_next(Call.ListInstances, ApiError.Api(500, ErrorCode.InternalError(), Optional[String]()))

    def forget(mut self, id_: HostRef) raises:
        self.inner.fake.remove_instance(id(id_.as_str()))

    def throttle_reads(mut self) raises:
        self.inner.fake.fail_next(Call.GetInstance, ApiError.RateLimited(Optional[Int](), Optional[String]()))

    def outwait_unresolved(mut self) raises:
        self.inner.clock.advance_ns(_DAY_NS)

    def launches(self) raises -> Int:
        return self.inner.fake.launched()

    def terminates(self) raises -> Int:
        return self.inner.fake.count(Call.Terminate)


def test_the_lambda_provider_passes_the_conformance_suite() raises:
    """Runs every case of the suite against the provider over the in-memory
    account; each case names the defect it catches in the provider
    (`js_elastic_conformance`)."""
    var under_test = _LambdaRig(_fresh(1))
    run_all(under_test)


def test_lambda_has_no_event_stream() raises:
    """The provider sends no notices (Lambda's reclaims show in a list): its
    `events()` is none; its id is `lambdalabs` and is a valid provider id; it
    can launch."""
    var r = _fresh(1)
    assert_false(Bool(r.provider.events()))
    assert_equal(r.provider.id().as_str(), "lambdalabs")
    assert_equal(r.provider.id().as_str(), String(PROVIDER_NAME))
    assert_true(r.provider.id() == ProviderId.new("lambdalabs"))
    assert_true(r.provider.can_launch())


def test_the_capabilities_are_the_option_tables_classes_on_linux() raises:
    """The capabilities are Linux, both documented architectures, the canonical
    model the catalog table gives each type of the allow list and none other, a
    whole machine and host ports; they are read from the allow list and the
    table, so a list of types of two models offers both, and every offer of the
    catalog is inside them."""
    var table = String('[[option]]\ninstance_type = "gpu_1x_h100_sxm5"\n\n[[option]]\ninstance_type = "gpu_8x_a100"\n')
    var r = rig_with(live(1), table)
    var types = List[InstanceTypeOffer]()
    types.append(offer("gpu_1x_h100_sxm5", 75, 1, Architecture.X86_64(), ["region-a"]))
    types.append(offer("gpu_8x_a100", 900, 8, Architecture.X86_64(), ["region-a"]))
    r.fake.set_offers(types^)
    var expected = ProviderCaps.new(
        ["linux"],
        ["arm64", "x86_64"],
        [Model.parse("nvidia-a100"), Model.parse("nvidia-h100")],
        True,
        True,
    )
    assert_true(r.provider.capabilities() == expected)
    var offers = block_on(r.provider.catalog(), CancellationToken.never())
    assert_equal(len(offers), 2)
    for found in offers:
        assert_true(expected.covers(found))


def test_capacity_counts_what_the_launch_guard_counts() raises:
    """A launched instance is supplied and counted from the launch's answer and
    with no call of its own; an instance with some of our marks, not all,
    counts and is not supplied (a terminated one neither); an instance a list
    shows terminated is neither supplied nor counted."""
    var r = _fresh(4)
    assert_true(r.provider.acquire(ask("a1")).is_accepted())
    var calls = len(r.fake.calls())
    assert_equal(r.provider.capacity(), Capacity(supplied=1, can_add=Optional[UInt32](3)))
    assert_equal(len(r.fake.calls()), calls, "capacity makes no call")
    var named = HostName.prefix(SchedulerId.new(SCHEDULER)) + "0123456789ab"
    r.fake.add_instance(row("suspect0001", Optional[String](named), HostStatus.Active(), List[Tag]()))
    r.fake.add_instance(row("suspect0002", Optional[String](named), HostStatus.Terminated(), List[Tag]()))
    _ = r.provider.list()
    assert_equal(r.provider.capacity(), Capacity(supplied=1, can_add=Optional[UInt32](2)))
    r.fake.set_status(id("fake0001"), HostStatus.Terminated())
    _ = r.provider.list()
    assert_equal(r.provider.capacity(), Capacity(supplied=0, can_add=Optional[UInt32](3)))


def test_a_read_by_id_updates_what_the_provider_holds() raises:
    """A terminated instance is present and terminated and no longer supplied;
    one the API says is gone is forgotten, so a hello by its name is matched to
    nothing; a reference that is no id of the API is not read and is
    `Unknown`."""
    var r = _fresh(2)
    var request = ask("a1")
    assert_true(r.provider.acquire(request).is_accepted())
    var machine = host("fake0001")
    r.fake.set_status(id("fake0001"), HostStatus.Terminated())
    assert_equal(r.provider.observe(machine.copy()), Observed.Present(HostStatus.Terminated()))
    assert_equal(r.provider.capacity().supplied, 0)
    var hello = Hello(name=request.name.as_str(), instance_id=Optional[String]("fake0001"), identity=None)
    var found = r.provider.verify_instance(hello.copy())
    assert_true(Bool(found) and found.value() == machine)
    r.fake.remove_instance(id("fake0001"))
    assert_equal(r.provider.observe(machine.copy()), Observed.Absent())
    assert_false(Bool(r.provider.verify_instance(hello^)))
    var gets = r.fake.count(Call.GetInstance)
    assert_equal(r.provider.observe(HostRef("not an id")), Observed.Unknown())
    assert_equal(r.fake.count(Call.GetInstance), gets)


def test_a_hello_is_matched_to_a_listed_instance() raises:
    """A hello is matched to an instance this scheduler launched that only a
    list knows of (a provider that restarted): the list is a record as a launch
    is."""
    var launched = _fresh(2)
    var request = ask("a1")
    assert_true(launched.provider.acquire(request).is_accepted())
    var restarted = _fresh(2)
    for instance in launched.fake.instances():
        restarted.fake.add_instance(instance.copy())
    var hello = Hello(name=request.name.as_str(), instance_id=Optional[String](), identity=None)
    assert_false(Bool(restarted.provider.verify_instance(hello.copy())))
    _ = restarted.provider.list()
    var found = restarted.provider.verify_instance(hello^)
    assert_true(Bool(found) and found.value() == host("fake0001"))


def main() raises:
    test_the_lambda_provider_passes_the_conformance_suite()
    test_lambda_has_no_event_stream()
    test_the_capabilities_are_the_option_tables_classes_on_linux()
    test_capacity_counts_what_the_launch_guard_counts()
    test_a_read_by_id_updates_what_the_provider_holds()
    test_a_hello_is_matched_to_a_listed_instance()
    print("test_conformance: PASS")
