# =============================================================================
# test_observe.mojo: what a read of one machine by reference says, and what it
# tells the provider's records.
#
# The port of the five tests of crates/js-provider-gce/tests/offline/observe.rs,
# by name. The rig is described in test_acquire.mojo (js_provider_gce/
# testing.mojo). `observe(id: HostRef) -> Observed` and `is_gone(id)` of the
# provider; `parse_host_ref(ref) -> Optional[Tuple[Zone, InstanceId]]`
# (launch.mojo).
#
# Catches: a status mapped to the wrong word, an unknown status read as gone, a
# read that takes the status of a stopped machine for its absence, a failure
# read as "gone", a call sent for text that is no reference of the cloud, a
# read that drops the zone of the reference, and a read that leaves a stale
# record.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Capacity, Hello, HostRef, HostStatus, Observed

from js_provider_gce.api import Method
from js_provider_gce.error import ApiError
from js_provider_gce.launch import InstanceStatus, Label, parse_host_ref
from js_provider_gce.testing import SCHEDULER, ask, host, id, label, live, rig, row, stranger


def test_observe_maps_instance_states() raises:
    """Every status an instance can be in reads as its status: provisioning,
    staging and repairing as booting, running as active, stopping and suspending
    as terminating, terminated, stopped and suspended as terminated, each
    present; a status this release does not know is the scheduler's unknown,
    present, with the text; and a machine the cloud does not know is absent. It
    catches a status mapped to the wrong word, and an unknown status read as
    gone."""
    var r = rig(live(1))
    var answer = r.provider.acquire(ask("a1"))
    assert_true(answer.is_accepted(), String(answer))
    var held = answer.held.value().copy()
    var machine = r.fake.instances()[0].id.copy()
    var states = List[InstanceStatus]()
    var expected = List[HostStatus]()
    states.append(InstanceStatus.Provisioning())
    expected.append(HostStatus.Booting())
    states.append(InstanceStatus.Staging())
    expected.append(HostStatus.Booting())
    states.append(InstanceStatus.Repairing())
    expected.append(HostStatus.Booting())
    states.append(InstanceStatus.Running())
    expected.append(HostStatus.Active())
    states.append(InstanceStatus.Stopping())
    expected.append(HostStatus.Terminating())
    states.append(InstanceStatus.Suspending())
    expected.append(HostStatus.Terminating())
    states.append(InstanceStatus.Terminated())
    expected.append(HostStatus.Terminated())
    states.append(InstanceStatus.Stopped())
    expected.append(HostStatus.Terminated())
    states.append(InstanceStatus.Suspended())
    expected.append(HostStatus.Terminated())
    states.append(InstanceStatus.Other("HIBERNATING"))
    expected.append(HostStatus.Unknown("HIBERNATING"))
    for n in range(len(states)):
        r.fake.set_status(machine, states[n].copy())
        assert_equal(r.provider.observe(held.id), Observed.Present(expected[n].copy()), String(n))
    r.fake.remove_instance(machine)
    assert_equal(r.provider.observe(held.id), Observed.Absent())
    assert_true(r.provider.is_gone(held.id))


def test_only_a_not_found_answer_is_absent() raises:
    """Only an answer of `notFound` makes a machine absent, however the answer
    came, and a machine the cloud holds in any status is not gone. It catches a
    read that takes the status of a stopped machine for its absence."""
    var r = rig(live(1))
    var kept = host(stranger(1))
    r.fake.add_instance(row(stranger(1), InstanceStatus.Terminated(), "plain-vm", List[Label]()))
    assert_equal(r.provider.observe(kept), Observed.Present(HostStatus.Terminated()))
    assert_false(r.provider.is_gone(kept))
    r.fake.fail_next(Method.GetInstance, ApiError.answered("notFound"))
    assert_equal(r.provider.observe(kept), Observed.Absent())
    assert_true(r.provider.is_gone(host(stranger(2))))


def test_a_read_that_fails_is_unknown_never_absent() raises:
    """A read which fails in any way but a not-found answer is `Unknown`, never
    absent: a throttle, a denial, a refusal, a timeout, a missing credential, a
    transport error, an answer that cannot be read and an incomplete one; and
    text which is no reference of the cloud is `Unknown` with nothing asked of
    the cloud. It catches a failure read as "gone"."""
    var r = rig(live(1))
    var kept = host(stranger(1))
    r.fake.add_instance(row(stranger(1), InstanceStatus.Running(), "plain-vm", List[Label]()))
    var errors = List[ApiError]()
    errors.append(ApiError.answered("rateLimitExceeded"))
    errors.append(ApiError.answered("forbidden"))
    errors.append(ApiError.answered("backendError"))
    errors.append(ApiError.Timeout())
    errors.append(ApiError.NoCredential())
    errors.append(ApiError.Transport("reset"))
    errors.append(ApiError.Unreadable("no body"))
    errors.append(ApiError.Incomplete())
    for error in errors:
        r.fake.fail_next(Method.GetInstance, error.copy())
        assert_equal(r.provider.observe(kept), Observed.Unknown(), String(error))
        r.fake.fail_next(Method.GetInstance, error.copy())
        assert_false(r.provider.is_gone(kept), String(error))
    var reads = len(r.fake.calls())
    var texts: List[String] = ["not an id", "region-one-a", "region-one-a/012", "Bad/12", ""]
    for text in texts:
        assert_equal(r.provider.observe(HostRef(text)), Observed.Unknown(), text)
    assert_equal(len(r.fake.calls()), reads)


def test_a_reference_is_read_in_its_own_zone() raises:
    """A reference of this cloud which names an instance of another zone is
    read in that zone and so is absent, not read as the instance of the same id
    in the configured zone. It catches a read that drops the zone of the
    reference."""
    var r = rig(live(1))
    r.fake.add_instance(row(stranger(1), InstanceStatus.Running(), "plain-vm", List[Label]()))
    var elsewhere = HostRef(String(host(stranger(1)).as_str().replace("region-one-a", "region-one-b")))
    assert_true(Bool(parse_host_ref(elsewhere)))
    assert_equal(r.provider.observe(elsewhere), Observed.Absent())
    assert_equal(r.provider.observe(host(stranger(1))), Observed.Present(HostStatus.Active()))


def test_a_read_by_reference_updates_what_the_provider_holds() raises:
    """A read tells the records: a terminated machine is present and terminated
    and no longer supplied, yet a hello by its name and instance id is still
    matched to it; one the cloud says is gone is forgotten, so a hello by its
    name is matched to nothing; and an instance with some of our marks, once
    listed, has the state a read finds it in counted (a terminated one no longer
    counts toward the cap). It catches a read that leaves a stale record."""
    var r = rig(live(3))
    var answer = r.provider.acquire(ask("a1"))
    assert_true(answer.is_accepted(), String(answer))
    var held = answer.held.value().copy()
    var machine = r.fake.instances()[0].id.copy()
    var hello = Hello(
        name=held.name.value(), instance_id=Optional[String](held.id.as_str()), identity=None
    )
    r.fake.set_status(machine, InstanceStatus.Terminated())
    assert_equal(r.provider.observe(held.id), Observed.Present(HostStatus.Terminated()))
    assert_equal(r.provider.capacity().supplied, UInt32(0))
    var found = r.provider.verify_instance(hello)
    assert_true(Bool(found) and found.value() == held.id)
    r.fake.remove_instance(machine)
    assert_equal(r.provider.observe(held.id), Observed.Absent())
    assert_false(Bool(r.provider.verify_instance(hello)))

    var suspect = stranger(4)
    var only_scheduler = List[Label]()
    only_scheduler.append(label("js-scheduler", SCHEDULER))
    r.fake.add_instance(row(suspect, InstanceStatus.Running(), "half-vm", only_scheduler^))
    _ = r.provider.list()
    assert_equal(Int(r.provider.capacity().can_add.value()), 2)
    r.fake.set_status(id(suspect), InstanceStatus.Terminated())
    assert_equal(r.provider.observe(host(suspect)), Observed.Present(HostStatus.Terminated()))
    assert_equal(r.provider.capacity(), Capacity(supplied=0, can_add=Optional[UInt32](UInt32(3))))


def main() raises:
    test_observe_maps_instance_states()
    test_only_a_not_found_answer_is_absent()
    test_a_read_that_fails_is_unknown_never_absent()
    test_a_reference_is_read_in_its_own_zone()
    test_a_read_by_reference_updates_what_the_provider_holds()
    print("test_observe: PASS")
