# =============================================================================
# test_any_conformance_lambda.mojo: the provider conformance cases on fakes,
# run over `AnyProvider` holding the Lambda provider on its in-memory account.
#
# The step's named test "the provider conformance cases on fakes" is run by each
# provider package over its own provider; this file runs the same cases over the
# variant the server holds, so that a call `AnyProvider` forwards wrongly, or
# answers with a default of the trait instead of the provider's word (its checks,
# the unresolved acquires, a machine gone), is a failed case. The rig is the one
# of the lambdalabs package's `tests/test_conformance.mojo`, with `provider`
# wrapped; the other two variants are `test_any_conformance_ec2.mojo` and
# `test_any_conformance_gce.mojo`.
#
# Catches: a variant that does not launch once for one acquire id, answers
# `Accepted` for a refusal, releases without reading back, lists a machine of
# another scheduler, reads a failed list as empty, or counts what it did not
# supply, because of what the wrapper forwards; a provider's checks that are lost
# behind the wrapper.
# =============================================================================

from std.testing import assert_equal, assert_true

from clock import ManualClock

from js_elastic import (
    AcquireId,
    AcquireRequest,
    BootPayload,
    HostName,
    HostRef,
    HostStatus,
    RefusalCode,
    SchedulerId,
)
from js_elastic_conformance import FOREIGN_ACQUIRE, OTHER_SCHEDULER, Rig, run_all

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
from js_provider_lambdalabs.provider import LambdaProvider
from js_provider_lambdalabs.rig import SCHEDULER, candidate, host, id, live, offer, rig, row, tag
from js_provider_lambdalabs.rig import Rig as AccountRig
from js_scaler_shell.any_provider import AnyProvider

comptime _Lambda = LambdaProvider[FakeLambda, ManualClock]
comptime _Any = AnyProvider[_Lambda, _Lambda, _Lambda]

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
    """The provider under the suite, behind `AnyProvider`: a fresh account and
    provider for each case."""

    comptime P = _Any

    var inner: AccountRig

    def __init__(out self, var inner: AccountRig):
        self.inner = inner^

    def provider(self) raises -> Self.P:
        return _Any.lambdalabs(self.inner.provider.copy())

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


def test_the_provider_behind_any_provider_passes_the_conformance_suite() raises:
    """Runs every case of the suite against `AnyProvider` holding the Lambda
    provider over the in-memory account; each case names the defect it catches."""
    var under_test = _LambdaRig(_fresh(1))
    run_all(under_test)


def test_the_providers_own_checks_come_through_the_wrapper() raises:
    """The three live checks of the provider, in its order (types, ssh_key,
    firewall), come out of `AnyProvider.checks`, not the empty default of the
    trait: a pool behind a kind would otherwise show none."""
    var under_test = _LambdaRig(_fresh(1))
    var checks = under_test.provider().checks()
    assert_equal(len(checks), 3)
    assert_equal(checks[0].name, "types")
    assert_equal(checks[1].name, "ssh_key")
    assert_equal(checks[2].name, "firewall")
    assert_equal(under_test.provider().id().as_str(), "lambdalabs")
    assert_true(under_test.provider().can_launch())


def main() raises:
    test_the_provider_behind_any_provider_passes_the_conformance_suite()
    print("test_the_provider_behind_any_provider_passes_the_conformance_suite: PASS")
    test_the_providers_own_checks_come_through_the_wrapper()
    print("test_the_providers_own_checks_come_through_the_wrapper: PASS")
