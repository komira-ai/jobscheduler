# =============================================================================
# test_any_conformance_gce.mojo: the provider conformance cases on fakes, run
# over `AnyProvider` holding the Compute Engine provider on its in-memory project.
#
# Runs the cases of `js_elastic_conformance` over the variant the server holds, so
# that a call `AnyProvider` forwards wrongly, or answers with a default of the trait
# instead of the provider's word, is a failed case. The rig is the one of the gce
# package's `tests/test_conformance.mojo` (`_GceRig`, a `js_elastic_conformance.Rig`
# over its in-memory project and a manual clock); `_Wrapped` forwards each of its
# calls and wraps the provider it gives. The other two variants are
# `test_any_conformance_lambda.mojo` and `test_any_conformance_ec2.mojo`.
#
# Catches: a variant that does not launch once for one acquire id, answers
# `Accepted` for a refusal, releases without reading back, lists a machine of
# another scheduler, reads a failed list as empty, or counts what it did not supply,
# because of what the wrapper forwards; a provider that is not named `gce`.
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

from js_provider_gce.api import Method
from js_provider_gce.error import ApiError
from js_provider_gce.identity import GoogleIdentityVerifier
from js_provider_gce.launch import InstanceStatus, Label, parse_host_ref
from js_provider_gce.provider import GceProvider
from js_provider_gce.testing import (
    HOLD_MS,
    SCHEDULER,
    Account,
    candidate,
    host,
    live,
    marks,
    name_of,
    rig,
    row,
    stranger,
)
from js_provider_gce.testing import Rig as AccountRig
from js_scaler_shell.any_provider import AnyProvider

comptime _MS_NS: UInt64 = 1_000_000
comptime _Gce = GceProvider[Account, ManualClock, GoogleIdentityVerifier]
comptime _Any = AnyProvider[_Gce, _Gce, _Gce]


def _fresh(machines: Int) raises -> AccountRig[GoogleIdentityVerifier]:
    """A fresh project and provider with room for `machines`."""
    return rig(live(machines))


def _refusal(code: RefusalCode) -> ApiError:
    """The error the cloud answers an insert with for `code`."""
    if code == RefusalCode.Capacity:
        return ApiError.answered("ZONE_RESOURCE_POOL_EXHAUSTED")
    if code == RefusalCode.Quota:
        return ApiError.answered("QUOTA_EXCEEDED")
    if code == RefusalCode.Shape:
        return ApiError.answered("INVALID_FIELD_VALUE")
    return ApiError.answered("forbidden")


struct _GceRig(Rig, Movable):
    """The provider under the suite: a fresh project and provider for each
    case."""

    comptime P = GceProvider[Account, ManualClock, GoogleIdentityVerifier]

    var inner: AccountRig[GoogleIdentityVerifier]

    def __init__(out self, var inner: AccountRig[GoogleIdentityVerifier]):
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
        self.inner.fake.fail_next(Method.InsertInstance, _refusal(code))

    def lose_next_answer_that_landed(mut self) raises:
        self.inner.fake.lose_after_next(Method.InsertInstance, ApiError.Timeout())

    def lose_next_answer_that_did_not_land(mut self) raises:
        self.inner.fake.fail_next_call(ApiError.Timeout())

    def lose_next_launch_that_did_not_land(mut self) raises:
        self.inner.fake.fail_next(Method.InsertInstance, ApiError.Timeout())

    def fail_read_after_next_terminate(mut self) raises:
        self.inner.fake.fail_read_after_next_delete(ApiError.Timeout())

    def foreign_machine_exists(mut self) raises -> List[HostRef]:
        var theirs = stranger(1)
        var unmarked = stranger(2)
        var other = String(OTHER_SCHEDULER)
        var acquire = String(FOREIGN_ACQUIRE)
        self.inner.fake.add_instance(
            row(theirs, InstanceStatus.Running(), name_of(other, acquire), marks(other, acquire))
        )
        self.inner.fake.add_instance(row(unmarked, InstanceStatus.Running(), "plain-machine", List[Label]()))
        var refs = List[HostRef]()
        refs.append(host(theirs))
        refs.append(host(unmarked))
        return refs^

    def fail_list(mut self) raises:
        self.inner.fake.fail_next(Method.ListInstances, ApiError.Transport("the connection was reset"))

    def forget(mut self, id: HostRef) raises:
        var parsed = parse_host_ref(id)
        assert_true(Bool(parsed), "a reference of the cloud is expected: " + id.as_str())
        self.inner.fake.remove_instance(parsed.value()[1])

    def throttle_reads(mut self) raises:
        self.inner.fake.fail_next(Method.GetInstance, ApiError.answered("rateLimitExceeded"))

    def outwait_unresolved(mut self) raises:
        self.inner.clock.advance_ns((HOLD_MS + 1000) * _MS_NS)

    def launches(self) raises -> Int:
        return self.inner.fake.inserted()

    def terminates(self) raises -> Int:
        return self.inner.fake.deletes()



struct _Wrapped(Rig, Movable):
    """The gce rig, whose provider is handed out behind `AnyProvider`."""

    comptime P = _Any

    var inner: _GceRig

    def __init__(out self) raises:
        self.inner = _GceRig(_fresh(1))

    def provider(self) raises -> Self.P:
        return _Any.gce(self.inner.provider())

    def scheduler(self) raises -> SchedulerId:
        return self.inner.scheduler()

    def request(self, acquire: AcquireId) raises -> AcquireRequest:
        return self.inner.request(acquire)

    def make_room(mut self, machines: UInt32) raises:
        self.inner.make_room(machines)

    def refuse_next(mut self, code: RefusalCode) raises:
        self.inner.refuse_next(code)

    def lose_next_answer_that_landed(mut self) raises:
        self.inner.lose_next_answer_that_landed()

    def lose_next_answer_that_did_not_land(mut self) raises:
        self.inner.lose_next_answer_that_did_not_land()

    def lose_next_launch_that_did_not_land(mut self) raises:
        self.inner.lose_next_launch_that_did_not_land()

    def fail_read_after_next_terminate(mut self) raises:
        self.inner.fail_read_after_next_terminate()

    def foreign_machine_exists(mut self) raises -> List[HostRef]:
        return self.inner.foreign_machine_exists()

    def fail_list(mut self) raises:
        self.inner.fail_list()

    def forget(mut self, id: HostRef) raises:
        self.inner.forget(id)

    def throttle_reads(mut self) raises:
        self.inner.throttle_reads()

    def outwait_unresolved(mut self) raises:
        self.inner.outwait_unresolved()

    def launches(self) raises -> Int:
        return self.inner.launches()

    def terminates(self) raises -> Int:
        return self.inner.terminates()


def test_the_provider_behind_any_provider_passes_the_conformance_suite() raises:
    """Runs every case of the suite against `AnyProvider` holding the Compute
    Engine provider over the in-memory project; each case names the rule it pins."""
    var under_test = _Wrapped()
    run_all(under_test)


def test_the_provider_keeps_its_name_behind_the_wrapper() raises:
    """The wrapper names the provider `gce` and says it launches."""
    var under_test = _Wrapped()
    var any = under_test.provider()
    assert_equal(any.id().as_str(), "gce")
    assert_true(any.can_launch())


def main() raises:
    test_the_provider_behind_any_provider_passes_the_conformance_suite()
    print("test_the_provider_behind_any_provider_passes_the_conformance_suite: PASS")
    test_the_provider_keeps_its_name_behind_the_wrapper()
    print("test_the_provider_keeps_its_name_behind_the_wrapper: PASS")
