# =============================================================================
# test_fake.mojo: the in-memory account the tests of the callers use.
#
# The port of the tests of crates/js-provider-lambdalabs/tests/offline/fake.rs
# that touch the four calls of this slice (instance types, list, get,
# terminate): a_new_account_is_empty, offers_come_back_ordered_by_name,
# instances_are_listed_in_the_order_added_and_read_by_id,
# an_instance_it_does_not_hold_fails_as_the_real_api_does,
# scripted_failures_are_used_once_each_in_order_per_call,
# every_call_is_recorded_failed_ones_included,
# terminate_of_an_unknown_instance_is_a_404 and
# scripted_outcomes_apply_in_order_and_a_pass_lets_one_call_through, with
# the three effects of a terminate (`TerminateEffect`). The launch, ruleset and
# key calls of the Rust fake belong to the provider step.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import HostStatus

from js_provider_lambdalabs import (
    ApiError,
    Architecture,
    Call,
    ErrorCode,
    FakeLambda,
    Instance,
    InstanceId,
    InstanceTypeOffer,
    Region,
    Tag,
    TerminateEffect,
)


def _instance(id: String, status: HostStatus) raises -> Instance:
    return Instance(
        id=InstanceId.new(id),
        name=Optional[String](),
        status=status.copy(),
        region="region-a",
        instance_type="gpu_1x_h100_sxm5",
        ip=Optional[String](),
        private_ip=Optional[String](),
        hostname=Optional[String](),
        first_healthy=Optional[Int64](),
        tags=List[Tag](),
    )


def _offer(name: String) -> InstanceTypeOffer:
    var regions = List[Region]()
    regions.append(Region("region-a", ""))
    return InstanceTypeOffer(
        name=name,
        description="",
        gpu_description="",
        price_cents_per_hour=UInt64(1),
        vcpus=1,
        memory_gib=1,
        storage_gib=1,
        gpus=1,
        architecture=Architecture.X86_64(),
        regions=regions^,
    )


def _types_error(fake: FakeLambda) -> Optional[ApiError]:
    try:
        _ = fake.instance_types()
    except e:
        return Optional[ApiError](e^)
    return Optional[ApiError]()


def _list_error(fake: FakeLambda) -> Optional[ApiError]:
    try:
        _ = fake.list_instances()
    except e:
        return Optional[ApiError](e^)
    return Optional[ApiError]()


def _get_error(fake: FakeLambda, id: InstanceId) -> Optional[ApiError]:
    try:
        _ = fake.get_instance(id)
    except e:
        return Optional[ApiError](e^)
    return Optional[ApiError]()


def _terminate_error(fake: FakeLambda, id: InstanceId) -> Optional[ApiError]:
    try:
        _ = fake.terminate(id)
    except e:
        return Optional[ApiError](e^)
    return Optional[ApiError]()


def test_a_new_account_is_empty() raises:
    """A new account lists no offer and no instance, and records both reads."""
    var fake = FakeLambda()
    assert_equal(len(fake.instance_types()), 0)
    assert_equal(len(fake.list_instances()), 0)
    assert_equal(len(fake.calls()), 2)


def test_offers_come_back_ordered_by_name() raises:
    """Offers are answered in name order whatever order they were set in."""
    var fake = FakeLambda()
    var offers = List[InstanceTypeOffer]()
    offers.append(_offer("b"))
    offers.append(_offer("a"))
    fake.set_offers(offers^)
    var found = fake.instance_types()
    assert_equal(len(found), 2)
    assert_equal(found[0].name, "a")
    assert_equal(found[1].name, "b")


def test_instances_are_listed_in_the_order_added_and_read_by_id() raises:
    """The list keeps the order instances were added in, and a read by id
    answers that instance."""
    var fake = FakeLambda()
    fake.add_instance(_instance("one", HostStatus.Active()))
    fake.add_instance(_instance("two", HostStatus.Booting()))
    var listed = fake.list_instances()
    assert_equal(len(listed), 2)
    assert_equal(String(listed[0].id), "one")
    assert_equal(String(listed[1].id), "two")
    assert_true(fake.get_instance(InstanceId.new("two")).status == HostStatus.Booting())


def test_an_instance_it_does_not_hold_fails_as_the_real_api_does() raises:
    """A read of an instance the account does not hold is the documented
    404, `global/object-does-not-exist`, which reads as absent."""
    var fake = FakeLambda()
    var err = _get_error(fake, InstanceId.new("gone"))
    assert_true(Bool(err))
    assert_true(err.value().is_absent())
    assert_true(err.value() == ApiError.Api(404, ErrorCode.ObjectDoesNotExist(), Optional[String]()))


def test_scripted_failures_are_used_once_each_in_order_per_call() raises:
    """A failure set for a call is raised by that call once, in the order set,
    and the other calls are not touched."""
    var fake = FakeLambda()
    fake.add_instance(_instance("one", HostStatus.Active()))
    fake.fail_next(Call.ListInstances, ApiError.Transport("first"))
    fake.fail_next(Call.ListInstances, ApiError.Incomplete())
    fake.fail_next(Call.InstanceTypes, ApiError.Malformed("types"))
    fake.fail_next(Call.GetInstance, ApiError.Transport("get"))
    assert_true(_list_error(fake).value() == ApiError.Transport("first"))
    assert_true(_list_error(fake).value() == ApiError.Incomplete())
    assert_equal(len(fake.list_instances()), 1)
    assert_true(_types_error(fake).value() == ApiError.Malformed("types"))
    assert_false(Bool(_types_error(fake)))
    var id = InstanceId.new("one")
    assert_true(_get_error(fake, id).value() == ApiError.Transport("get"))
    assert_false(Bool(_get_error(fake, id)))


def test_every_call_is_recorded_failed_ones_included() raises:
    """Each call is recorded in order, a scripted failure among them, and
    `count` counts one kind."""
    var fake = FakeLambda()
    fake.fail_next(Call.ListInstances, ApiError.Incomplete())
    _ = _list_error(fake)
    _ = _types_error(fake)
    _ = _get_error(fake, InstanceId.new("x"))
    var calls = fake.calls()
    assert_equal(len(calls), 3)
    assert_true(calls[0] == Call.ListInstances)
    assert_true(calls[1] == Call.InstanceTypes)
    assert_true(calls[2] == Call.GetInstance)
    assert_equal(fake.count(Call.ListInstances), 1)
    assert_equal(fake.count(Call.Terminate), 0)
    assert_equal(fake.count(Call.Launch), 0)


def test_terminate_of_an_unknown_instance_is_a_404() raises:
    """A terminate of an instance the account does not hold is the documented
    404."""
    var fake = FakeLambda()
    var err = _terminate_error(fake, InstanceId.new("nope"))
    assert_true(err.value().is_absent())
    assert_equal(fake.count(Call.Terminate), 1)


def test_scripted_outcomes_apply_in_order_and_a_pass_lets_one_call_through() raises:
    """A pass lets one call through before the failure set after it; editing
    or removing an instance the account does not hold changes nothing; one it
    holds is dropped and a read of it is the 404."""
    var fake = FakeLambda()
    fake.pass_next(Call.ListInstances)
    fake.fail_next(Call.ListInstances, ApiError.Incomplete())
    assert_false(Bool(_list_error(fake)))
    assert_true(_list_error(fake).value() == ApiError.Incomplete())
    assert_false(Bool(_list_error(fake)))
    var nope = InstanceId.new("nope")
    fake.set_status(nope, HostStatus.Active())
    fake.remove_instance(nope)
    assert_equal(len(fake.instances()), 0)
    fake.add_instance(_instance("held", HostStatus.Active()))
    var held = InstanceId.new("held")
    fake.remove_instance(held)
    assert_true(_get_error(fake, held).value().is_absent())


def test_a_terminate_has_the_effect_set_for_it() raises:
    """By default a terminate makes the instance `Terminating` and answers its
    id; `Removed` drops it; `Nothing` answers no id and leaves it as it was."""
    var fake = FakeLambda()
    fake.add_instance(_instance("one", HostStatus.Active()))
    var one = InstanceId.new("one")
    var ids = fake.terminate(one)
    assert_equal(len(ids), 1)
    assert_equal(String(ids[0]), "one")
    assert_true(fake.get_instance(one).status == HostStatus.Terminating())
    fake.set_status(one, HostStatus.Active())
    fake.set_terminate_effect(TerminateEffect.Nothing)
    assert_equal(len(fake.terminate(one)), 0)
    assert_true(fake.get_instance(one).status == HostStatus.Active())
    fake.set_terminate_effect(TerminateEffect.Removed)
    assert_equal(len(fake.terminate(one)), 1)
    assert_equal(len(fake.instances()), 0)


def test_a_copy_of_the_account_is_the_same_account() raises:
    """A copy of the handle shares the instances and the record of calls, as
    two holders of one account do."""
    var fake = FakeLambda()
    var copy = fake.copy()
    copy.add_instance(_instance("one", HostStatus.Active()))
    assert_equal(len(fake.instances()), 1)
    _ = fake.list_instances()
    assert_equal(copy.count(Call.ListInstances), 1)


def test_the_calls_compare_by_kind() raises:
    """The nine calls are distinct values, the launch ones included, so a
    count of a call this slice never makes reads 0."""
    var all = List[Call]()
    all.append(Call.InstanceTypes)
    all.append(Call.ListInstances)
    all.append(Call.GetInstance)
    all.append(Call.Launch)
    all.append(Call.Terminate)
    all.append(Call.ListFirewallRulesets)
    all.append(Call.CreateFirewallRuleset)
    all.append(Call.ListSshKeys)
    all.append(Call.CreateSshKey)
    for i in range(len(all)):
        for j in range(len(all)):
            assert_equal(all[i] == all[j], i == j)


def main() raises:
    test_a_new_account_is_empty()
    test_offers_come_back_ordered_by_name()
    test_instances_are_listed_in_the_order_added_and_read_by_id()
    test_an_instance_it_does_not_hold_fails_as_the_real_api_does()
    test_scripted_failures_are_used_once_each_in_order_per_call()
    test_every_call_is_recorded_failed_ones_included()
    test_terminate_of_an_unknown_instance_is_a_404()
    test_scripted_outcomes_apply_in_order_and_a_pass_lets_one_call_through()
    test_a_terminate_has_the_effect_set_for_it()
    test_a_copy_of_the_account_is_the_same_account()
    test_the_calls_compare_by_kind()
    print("test_fake: PASS")
