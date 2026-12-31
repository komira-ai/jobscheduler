# =============================================================================
# test_any_conformance_ec2.mojo: the provider conformance cases on fakes, run
# over `AnyProvider` holding the EC2 provider on its in-memory account.
#
# Runs the cases of `js_elastic_conformance` over the variant the server holds, so
# that a call `AnyProvider` forwards wrongly, or answers with a default of the trait
# instead of the provider's word, is a failed case. The rig is the one of the ec2
# package's `tests/test_conformance.mojo`, with `provider` wrapped; the other two
# variants are `test_any_conformance_lambda.mojo` and
# `test_any_conformance_gce.mojo`.
#
# Catches: a variant that does not launch once for one acquire id, answers
# `Accepted` for a refusal, releases without reading back, lists a machine of
# another scheduler, reads a failed list as empty, or counts what it did not supply,
# because of what the wrapper forwards; a provider that is not named `ec2`, or whose
# payload limit is lost behind the wrapper.
# =============================================================================

from std.testing import assert_equal, assert_true

from clock import ManualClock

from js_elastic import (
    AcquireId,
    AcquireRequest,
    BootPayload,
    HostName,
    HostRef,
    RefusalCode,
    SchedulerId,
)
from js_elastic_conformance import FOREIGN_ACQUIRE, OTHER_SCHEDULER, Rig, run_all

from js_provider_ec2.api import Action
from js_provider_ec2.error import ApiError
from js_provider_ec2.identity import FakeIdentityVerifier
from js_provider_ec2.launch import InstanceState, Tag
from js_provider_ec2.provider import PAYLOAD_LIMIT, Ec2Provider
from js_provider_ec2.rig import (
    SCHEDULER,
    Account,
    candidate,
    id,
    live,
    marks,
    rig,
    row,
    stranger,
)
from js_provider_ec2.rig import Rig as AccountRig
from js_scaler_shell.any_provider import AnyProvider

comptime _Ec2 = Ec2Provider[Account, ManualClock, FakeIdentityVerifier]
comptime _Any = AnyProvider[_Ec2, _Ec2, _Ec2]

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
    """The provider under the suite, behind `AnyProvider`: a fresh account and
    provider for each case, with room for as many machines as the case asks for."""

    comptime P = _Any

    var inner: AccountRig

    def __init__(out self, var inner: AccountRig):
        self.inner = inner^

    def provider(self) raises -> Self.P:
        return _Any.ec2(self.inner.provider.copy())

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


def test_the_provider_behind_any_provider_passes_the_conformance_suite() raises:
    """Runs every case of the suite against `AnyProvider` holding the EC2
    provider over the in-memory account; each case names the rule it pins."""
    var under_test = _Ec2Rig(_fresh(1))
    run_all(under_test)


def test_the_provider_keeps_its_name_and_limits_behind_the_wrapper() raises:
    """The wrapper names the provider `ec2`, says it launches and carries the
    cloud's payload limit of 16 KB; the provider has no check of its own."""
    var under_test = _Ec2Rig(_fresh(1))
    var any = under_test.provider()
    assert_equal(any.id().as_str(), "ec2")
    assert_true(any.can_launch())
    assert_equal(any.payload_limit(), PAYLOAD_LIMIT)
    assert_equal(any.payload_limit(), 16_384)
    assert_equal(len(any.checks()), 0)


def main() raises:
    test_the_provider_behind_any_provider_passes_the_conformance_suite()
    print("test_the_provider_behind_any_provider_passes_the_conformance_suite: PASS")
    test_the_provider_keeps_its_name_and_limits_behind_the_wrapper()
    print("test_the_provider_keeps_its_name_and_limits_behind_the_wrapper: PASS")
