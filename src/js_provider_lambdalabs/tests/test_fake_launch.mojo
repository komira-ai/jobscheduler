# =============================================================================
# test_fake_launch.mojo: the launch side of the in-memory account: launches,
# firewall rulesets and ssh keys, and the knobs that script their failures.
#
# The port of the tests of crates/js-provider-lambdalabs/tests/offline/fake.rs
# that test_fake.mojo does not hold: a_launch_starts_a_booting_instance_with_
# the_name_and_tags_asked_for, a_launch_the_real_api_would_refuse_fails_here_
# too, a_ruleset_is_made_with_no_rules_once_per_name_and_region, a_key_is_made_
# once_per_name, a_launch_may_attach_only_rulesets_the_region_holds_and_the_
# log_hides_the_user_data and the_new_calls_are_recorded_and_can_be_scripted_
# to_fail; with a test for each knob the Rust fake has and the Rust tests use
# through a provider: `fail_next_call`, `lose_response`, `launch_creates`,
# `update_instance` and the ids of a launch. Rust's `update_instance` takes a
# closure; here it takes the two edits any test makes, the status and the
# public address. The text form of a `LaunchRecord` is
# `LaunchRecord { ..., user_data_bytes: Some(<n>) }` or `None`, never the text.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import HostStatus, Secret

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
)
from js_provider_lambdalabs.model import LaunchRequest


def _repeat(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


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


def _request(name: String, region: String) -> LaunchRequest:
    return LaunchRequest(
        region=region,
        instance_type="gpu_1x_h100_sxm5",
        ssh_key="key",
        name=name,
        tags=List[Tag](),
        user_data=Optional[Secret](),
        firewall_ruleset_ids=List[String](),
    )


def _stocked() -> FakeLambda:
    var fake = FakeLambda()
    fake.set_offers([_offer("gpu_1x_h100_sxm5")])
    return fake^


def _launch_error(fake: FakeLambda, request: LaunchRequest) -> ApiError:
    """The error a launch fails with; a launch that works is an error of the
    test, shown as a transport failure naming it."""
    try:
        _ = fake.launch(request)
    except e:
        return e^
    return ApiError.Transport("the launch worked")


def _ruleset_error(fake: FakeLambda, region: String, name: String) -> ApiError:
    try:
        _ = fake.create_firewall_ruleset(region, name)
    except e:
        return e^
    return ApiError.Transport("the ruleset was made")


def _key_error(fake: FakeLambda, name: String) -> ApiError:
    try:
        _ = fake.create_ssh_key(name)
    except e:
        return e^
    return ApiError.Transport("the key was made")


def _is(err: ApiError, status: Int, code: ErrorCode) -> Bool:
    return err.kind == ApiError.API and err.status == status and err.code == code


def test_a_launch_starts_a_booting_instance_with_the_name_and_tags_asked_for() raises:
    """A launch answers the id of a new instance that is booting, has the name
    and the tags asked for, and is in the region and of the type asked for;
    the launch and its call are counted once."""
    var fake = _stocked()
    var request = _request("box", "region-a")
    request.tags.append(Tag("k", "v"))
    var ids = fake.launch(request)
    assert_equal(len(ids), 1)
    var held = fake.get_instance(ids[0])
    assert_true(held.status == HostStatus.Booting())
    assert_equal(held.name.value(), "box")
    assert_equal(held.region, "region-a")
    assert_equal(held.instance_type, "gpu_1x_h100_sxm5")
    assert_equal(len(held.tags), 1)
    assert_true(held.tags[0] == Tag("k", "v"))
    assert_equal(fake.launched(), 1)
    assert_equal(fake.count(Call.Launch), 1)


def test_the_ids_of_a_launch_are_fake_numbers_in_order() raises:
    """Instances launched one after another are `fake0001`, `fake0002`, ..."""
    var fake = _stocked()
    assert_equal(fake.launch(_request("one", "region-a"))[0].as_str(), "fake0001")
    assert_equal(fake.launch(_request("two", "region-a"))[0].as_str(), "fake0002")
    assert_equal(fake.launched(), 2)
    assert_equal(len(fake.instances()), 2)


def test_a_launch_the_real_api_would_refuse_fails_here_too() raises:
    """A region without capacity is 400 insufficient-capacity, an empty name
    and one of 65 bytes are 400 invalid-parameters, a type the account does not
    offer is 404 object-does-not-exist, and a ruleset id the account does not
    hold, or holds in another region, is that 404; none of them launches. A
    name of 64 bytes launches."""
    var fake = _stocked()
    assert_true(
        _is(_launch_error(fake, _request("box", "region-z")), 400, ErrorCode.InsufficientCapacity())
    )
    assert_true(_is(_launch_error(fake, _request("", "region-a")), 400, ErrorCode.InvalidParameters()))
    assert_true(
        _is(_launch_error(fake, _request(_repeat("n", 65), "region-a")), 400, ErrorCode.InvalidParameters())
    )
    var unknown = _request("box", "region-a")
    unknown.instance_type = "gpu_9x_none"
    assert_true(_is(_launch_error(fake, unknown), 404, ErrorCode.ObjectDoesNotExist()))
    var there = fake.add_firewall_ruleset("js-x-noinbound", "region-b", 0)
    var unheld: List[String] = ["nope", there]
    for id in unheld:
        var attached = _request("box", "region-a")
        attached.firewall_ruleset_ids = [id]
        var err = _launch_error(fake, attached)
        assert_true(_is(err, 404, ErrorCode.ObjectDoesNotExist()), id)
        assert_true(err.is_absent(), id)
    assert_equal(fake.launched(), 0)
    assert_equal(len(fake.launches()), 0)
    assert_equal(len(fake.launch(_request(_repeat("n", 64), "region-a"))), 1)


def test_a_ruleset_is_made_with_no_rules_once_per_name_and_region() raises:
    """A ruleset is made with no rule in the region asked for and listed; the
    same name in the same region is 409, in another region a new ruleset; an
    empty name and one of 65 bytes are 400; the account holds the two made."""
    var fake = FakeLambda()
    var made = fake.create_firewall_ruleset("region-a", "js-x-noinbound")
    assert_equal(made.rules, 0)
    assert_equal(made.region, "region-a")
    assert_equal(made.name, "js-x-noinbound")
    var listed = fake.list_firewall_rulesets()
    assert_equal(len(listed), 1)
    assert_true(listed[0] == made)
    assert_true(fake.firewall_rulesets()[0] == made)
    var again = _ruleset_error(fake, "region-a", "js-x-noinbound")
    assert_true(_is(again, 409, ErrorCode.InvalidParameters()))
    _ = fake.create_firewall_ruleset("region-b", "js-x-noinbound")
    var bad: List[String] = ["", _repeat("n", 65)]
    for name in bad:
        var err = _ruleset_error(fake, "region-a", name)
        assert_true(_is(err, 400, ErrorCode.InvalidParameters()), name)
    assert_equal(len(fake.firewall_rulesets()), 2)


def test_a_key_is_made_once_per_name() raises:
    """A key is made with the name asked for and listed; the same name again,
    an empty name and one of 65 bytes are 400; the account holds the one
    made."""
    var fake = FakeLambda()
    var made = fake.create_ssh_key("js-x")
    assert_equal(made.name, "js-x")
    var listed = fake.list_ssh_keys()
    assert_equal(len(listed), 1)
    assert_true(listed[0] == made)
    assert_true(fake.ssh_keys()[0] == made)
    var bad: List[String] = ["js-x", "", _repeat("n", 65)]
    for name in bad:
        assert_true(_is(_key_error(fake, name), 400, ErrorCode.InvalidParameters()), name)
    assert_equal(len(fake.ssh_keys()), 1)


def test_a_launch_may_attach_only_rulesets_the_region_holds_and_the_log_hides_the_user_data() raises:
    """A launch that names a ruleset of its region is recorded with the id and
    the user data it carried, which comes out through `user_data()` alone; the
    text form of the record, of the request and of the call log hold none of
    it and say how many bytes it was."""
    var fake = _stocked()
    var here = fake.add_firewall_ruleset("js-x-noinbound", "region-a", 0)
    _ = fake.add_firewall_ruleset("js-x-noinbound", "region-b", 0)
    var request = _request("box", "region-a")
    request.firewall_ruleset_ids = [here]
    request.user_data = Optional[Secret](Secret("TOKEN-CANARY"))
    _ = fake.launch(request)
    var launches = fake.launches()
    assert_equal(len(launches), 1)
    assert_equal(len(launches[0].firewall_ruleset_ids), 1)
    assert_equal(launches[0].firewall_ruleset_ids[0], here)
    assert_equal(launches[0].user_data().value(), "TOKEN-CANARY")
    assert_equal(launches[0].region, "region-a")
    assert_equal(launches[0].instance_type, "gpu_1x_h100_sxm5")
    assert_equal(launches[0].ssh_key, "key")
    assert_equal(launches[0].name, "box")
    var shown = String(launches[0]) + String(request)
    for call in fake.calls():
        shown += String(call)
    assert_equal(shown.find("TOKEN-CANARY").or_else(-1), -1, shown)
    assert_true(shown.find("user_data_bytes: Some(12)").or_else(-1) >= 0, shown)
    _ = fake.launch(_request("plain", "region-a"))
    assert_true(String(fake.launches()[1]).find("user_data_bytes: None").or_else(-1) >= 0)


def test_the_new_calls_are_recorded_and_can_be_scripted_to_fail() raises:
    """The four calls of rulesets and keys are recorded in order, failed ones
    included, and a failure scripted for one is used once."""
    var fake = FakeLambda()
    fake.add_ssh_key("k")
    fake.fail_next(Call.ListSshKeys, ApiError.Incomplete())
    var first = False
    try:
        _ = fake.list_ssh_keys()
    except e:
        first = e == ApiError.Incomplete()
    assert_true(first)
    _ = fake.list_ssh_keys()
    _ = fake.list_firewall_rulesets()
    _ = fake.create_firewall_ruleset("r", "n")
    _ = fake.create_ssh_key("m")
    var calls = fake.calls()
    var expected: List[Call] = [
        Call.ListSshKeys,
        Call.ListSshKeys,
        Call.ListFirewallRulesets,
        Call.CreateFirewallRuleset,
        Call.CreateSshKey,
    ]
    assert_equal(len(calls), len(expected))
    for i in range(len(expected)):
        assert_true(calls[i] == expected[i], String(i))


def test_fail_next_call_fails_the_next_call_of_any_kind_before_the_per_call_script() raises:
    """The next call, whatever its kind, fails with the error given and takes
    no effect; a failure scripted for its kind is not used up by it and falls on
    the call after; the call after that works."""
    var fake = FakeLambda()
    fake.fail_next(Call.CreateSshKey, ApiError.Incomplete())
    fake.fail_next_call(ApiError.Transport("any"))
    assert_true(_key_error(fake, "a") == ApiError.Transport("any"))
    assert_equal(len(fake.ssh_keys()), 0)
    assert_true(_key_error(fake, "a") == ApiError.Incomplete())
    assert_equal(len(fake.ssh_keys()), 0)
    assert_equal(fake.create_ssh_key("a").name, "a")
    assert_equal(fake.count(Call.CreateSshKey), 3)
    fake.fail_next_call(ApiError.Malformed("later"))
    var failed = False
    try:
        _ = fake.list_instances()
    except e:
        failed = e == ApiError.Malformed("later")
    assert_true(failed)
    assert_equal(len(fake.list_instances()), 0)


def test_lose_response_takes_effect_and_answers_the_error() raises:
    """A launch whose response is lost starts the instance and answers the
    error; the next launch answers normally. A terminate whose response is lost
    ends the instance and answers the error; the next terminate answers the
    id."""
    var fake = _stocked()
    fake.lose_response(Call.Launch, ApiError.Transport("lost"))
    assert_true(_launch_error(fake, _request("box", "region-a")) == ApiError.Transport("lost"))
    assert_equal(fake.launched(), 1)
    assert_equal(len(fake.launches()), 1)
    assert_equal(len(fake.instances()), 1)
    assert_equal(len(fake.launch(_request("again", "region-a"))), 1)
    assert_equal(len(fake.instances()), 2)
    var id = fake.instances()[0].id.copy()
    fake.lose_response(Call.Terminate, ApiError.Transport("gone quiet"))
    var lost = False
    try:
        _ = fake.terminate(id)
    except e:
        lost = e == ApiError.Transport("gone quiet")
    assert_true(lost)
    assert_true(fake.get_instance(id).status == HostStatus.Terminating())
    var ids = fake.terminate(id)
    assert_equal(len(ids), 1)
    assert_true(ids[0] == id)


def test_launch_creates_starts_that_many_instances_and_the_next_one() raises:
    """`launch_creates(2)` makes the next launch start two instances and answer
    both ids, `launch_creates(0)` one that starts none (and is still
    recorded); the launch after them starts one."""
    var fake = _stocked()
    fake.launch_creates(2)
    fake.launch_creates(0)
    var two = fake.launch(_request("two", "region-a"))
    assert_equal(len(two), 2)
    assert_equal(two[0].as_str(), "fake0001")
    assert_equal(two[1].as_str(), "fake0002")
    assert_equal(len(fake.launch(_request("none", "region-a"))), 0)
    assert_equal(fake.launched(), 2)
    assert_equal(len(fake.launches()), 2)
    assert_equal(len(fake.launch(_request("one", "region-a"))), 1)
    assert_equal(fake.launched(), 3)
    assert_equal(len(fake.instances()), 3)


def test_update_instance_edits_status_and_ip() raises:
    """An edit sets the status, the public address or both of an instance the
    account holds, as an edit made in the provider's console would, and leaves
    a field given as none; an instance it does not hold changes nothing."""
    var fake = FakeLambda()
    fake.add_instance(_instance("held", HostStatus.Booting()))
    var id = InstanceId.new("held")
    fake.update_instance(id, Optional[HostStatus](HostStatus.Active()), Optional[String]("203.0.113.5"))
    var edited = fake.get_instance(id)
    assert_true(edited.status == HostStatus.Active())
    assert_equal(edited.ip.value(), "203.0.113.5")
    fake.update_instance(id, Optional[HostStatus](), Optional[String]("203.0.113.6"))
    var moved = fake.get_instance(id)
    assert_true(moved.status == HostStatus.Active())
    assert_equal(moved.ip.value(), "203.0.113.6")
    fake.update_instance(id, Optional[HostStatus](HostStatus.Unhealthy()), Optional[String]())
    var sick = fake.get_instance(id)
    assert_true(sick.status == HostStatus.Unhealthy())
    assert_equal(sick.ip.value(), "203.0.113.6")
    fake.update_instance(InstanceId.new("nope"), Optional[HostStatus](HostStatus.Active()), Optional[String]())
    assert_equal(len(fake.instances()), 1)


def main() raises:
    test_a_launch_starts_a_booting_instance_with_the_name_and_tags_asked_for()
    test_the_ids_of_a_launch_are_fake_numbers_in_order()
    test_a_launch_the_real_api_would_refuse_fails_here_too()
    test_a_ruleset_is_made_with_no_rules_once_per_name_and_region()
    test_a_key_is_made_once_per_name()
    test_a_launch_may_attach_only_rulesets_the_region_holds_and_the_log_hides_the_user_data()
    test_the_new_calls_are_recorded_and_can_be_scripted_to_fail()
    test_fail_next_call_fails_the_next_call_of_any_kind_before_the_per_call_script()
    test_lose_response_takes_effect_and_answers_the_error()
    test_launch_creates_starts_that_many_instances_and_the_next_one()
    test_update_instance_edits_status_and_ip()
    print("test_fake_launch: PASS")
