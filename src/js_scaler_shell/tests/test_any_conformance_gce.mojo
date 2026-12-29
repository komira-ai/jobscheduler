# =============================================================================
# test_any_conformance_gce.mojo: the provider conformance cases on fakes, run
# over `AnyProvider` holding the Compute Engine provider on its in-memory project.
#
# Runs the cases of `js_elastic_conformance` over the variant the server holds, so
# that a call `AnyProvider` forwards wrongly, or answers with a default of the trait
# instead of the provider's word, is a failed case. The rig is the gce package's
# own `GceRig` (`js_provider_gce.testing`, a `js_elastic_conformance.Rig` over its
# in-memory project and a manual clock); `_Wrapped` forwards each of its calls and
# wraps the provider it gives. The other two variants are
# `test_any_conformance_lambda.mojo` and `test_any_conformance_ec2.mojo`.
#
# The API assumed of `js_provider_gce.testing`: `GceRig()` is a fresh rig with no
# argument, and `GceRig.P` is its provider type.
#
# Catches: a variant that does not launch once for one acquire id, answers
# `Accepted` for a refusal, releases without reading back, lists a machine of
# another scheduler, reads a failed list as empty, or counts what it did not supply,
# because of what the wrapper forwards; a provider that is not named `gce`.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_elastic import AcquireId, AcquireRequest, HostRef, RefusalCode, SchedulerId
from js_elastic_conformance import Rig, run_all

from js_provider_gce.testing import GceRig
from js_scaler_shell.any_provider import AnyProvider

comptime _Gce = GceRig.P
comptime _Any = AnyProvider[_Gce, _Gce, _Gce]


struct _Wrapped(Rig, Movable):
    """The gce rig, whose provider is handed out behind `AnyProvider`."""

    comptime P = _Any

    var inner: GceRig

    def __init__(out self):
        self.inner = GceRig()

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
