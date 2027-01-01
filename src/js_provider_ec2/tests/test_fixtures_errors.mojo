# =============================================================================
# test_fixtures_errors.mojo: the error answers of the API (the files under
# tests/fixtures/api) and how each is classed, read by the real client.
#
# The port of the four tests of crates/js-provider-ec2/tests/fixtures_parse/
# errors.rs. The API these tests assume is that of test_fixtures_catalog.mojo
# (the support module js_provider_ec2.script: ok_fixture, failing_fixture,
# client_in) and of js_provider_ec2.refusal.launch_answer(error: ApiError) ->
# Acquired (test_config.mojo). The three classes of a cloud error are
# ApiError.Throttled(code), ApiError.Denied(code) and ApiError.Refused(code),
# each over an ErrorCode.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import AcquireId, Acquired, Reason, Refusal, RefusalCode, SchedulerId

from js_provider_ec2.api import PurchaseKind
from js_provider_ec2.error import ApiError, ErrorCode
from js_provider_ec2.launch import (
    ClientToken,
    DescribeFilter,
    ImageId,
    InstanceId,
    LaunchPurchase,
    RunRequest,
    Tag,
    UserData,
)
from js_provider_ec2.model import InstanceType, Region, Zone
from js_provider_ec2.quota import QuotaFamily
from js_provider_ec2.refusal import launch_answer
from js_provider_ec2.script import Answer, client_in, failing_fixture

comptime _REGION: String = "us-east-1"


def _answers(*items: Answer) -> List[Answer]:
    var out = List[Answer]()
    for item in items:
        out.append(item.copy())
    return out^


def _region() raises -> Region:
    return Region.new(_REGION)


def _refused(code: String) -> ApiError:
    return ApiError.Refused(ErrorCode.new(code))


def _denied(code: String) -> ApiError:
    return ApiError.Denied(ErrorCode.new(code))


def _throttled(code: String) -> ApiError:
    return ApiError.Throttled(ErrorCode.new(code))


def _of_class(class_name: String, code: String) -> ApiError:
    if class_name == "R":
        return _refused(code)
    if class_name == "D":
        return _denied(code)
    return _throttled(code)


def _launch_refusal(constant: RefusalCode, code: String) -> Acquired:
    return Acquired.Refused(Refusal(constant, Reason.Api(code)))


def _run_request(var purchase: LaunchPurchase) raises -> RunRequest:
    var tags = List[Tag]()
    tags.append(Tag("js-scheduler", "sched-one"))
    tags.append(Tag("js-acquire-id", "acq-one"))
    var bytes = List[UInt8]()
    bytes.extend(Span("#cloud-config\n".as_bytes()))
    return RunRequest(
        image=ImageId.new("ami-0123456789abcdef0").value(),
        instance_type=InstanceType("m7i.large"),
        zone=Zone("us-east-1a"),
        purchase=purchase^,
        user_data=UserData.new(bytes^),
        tags=tags^,
        client_token=ClientToken.derive(AcquireId.new("acq-one"), SchedulerId.new("sched-one")),
    )


def _run_error(file: String, status: Int) raises -> ApiError:
    var c = client_in(_REGION, _answers(failing_fixture(status, file)))
    var launch = _run_request(LaunchPurchase.OnDemand())
    try:
        _ = c.api.run_instances(launch)
    except e:
        assert_equal(len(c.script.sent()), 1, file)
        return e^
    raise Error("the launch should fail: " + file)


def test_every_launch_error_fixture_is_its_error_and_its_launch_answer() raises:
    """Each error answer a launch can meet is the exact error its code names
    (throttled, denied or refused, with the code), and the launch answer is the
    documented one: a capacity, quota, shape or denied refusal carrying the code,
    and unknown for a throttle, a transient server error and a code the table
    does not list. It catches a code classed into the wrong error, a launch
    mapped to the wrong constant, and a transient failure taken for a refusal."""
    var files: List[String] = [
        "error_insufficient_instance_capacity.xml",
        "error_spot_max_price_too_low.xml",
        "error_instance_limit_exceeded.xml",
        "error_vcpu_limit_exceeded.xml",
        "error_max_spot_instance_count_exceeded.xml",
        "error_invalid_ami_id_not_found.xml",
        "error_invalid_parameter_value.xml",
        "error_unsupported.xml",
        "error_insufficient_free_addresses_in_subnet.xml",
        "error_unauthorized_operation.xml",
        "error_auth_failure.xml",
        "error_opt_in_required.xml",
        "error_blocked.xml",
        "error_request_limit_exceeded.xml",
        "error_internal_error.xml",
        "error_service_unavailable.xml",
        "error_unavailable.xml",
    ]
    var statuses: List[Int] = [500, 400, 400, 400, 400, 400, 400, 400, 400, 403, 401, 401, 400, 503, 500, 503, 503]
    var codes: List[String] = [
        "InsufficientInstanceCapacity",
        "SpotMaxPriceTooLow",
        "InstanceLimitExceeded",
        "VcpuLimitExceeded",
        "MaxSpotInstanceCountExceeded",
        "InvalidAMIID.NotFound",
        "InvalidParameterValue",
        "Unsupported",
        "InsufficientFreeAddressesInSubnet",
        "UnauthorizedOperation",
        "AuthFailure",
        "OptInRequired",
        "Blocked",
        "RequestLimitExceeded",
        "InternalError",
        "ServiceUnavailable",
        "Unavailable",
    ]
    # R refused, D denied, T throttled.
    var classes: List[String] = ["R", "R", "R", "R", "R", "R", "R", "R", "R", "D", "D", "D", "D", "T", "R", "R", "R"]
    var refusals: List[RefusalCode] = [
        RefusalCode.Capacity,
        RefusalCode.Capacity,
        RefusalCode.Quota,
        RefusalCode.Quota,
        RefusalCode.Quota,
        RefusalCode.Shape,
        RefusalCode.Shape,
        RefusalCode.Shape,
        RefusalCode.Shape,
        RefusalCode.Denied,
        RefusalCode.Denied,
        RefusalCode.Denied,
        RefusalCode.Denied,
        RefusalCode.Denied,
        RefusalCode.Denied,
        RefusalCode.Denied,
        RefusalCode.Denied,
    ]
    # Whether the launch answer is a refusal; the rest are unknown.
    var listed: List[Bool] = [
        True, True, True, True, True, True, True, True, True, True, True, True, False, False, False, False, False
    ]
    for i in range(len(files)):
        var error = _run_error(files[i], statuses[i])
        assert_true(error == _of_class(classes[i], codes[i]), files[i])
        if listed[i]:
            assert_true(launch_answer(error) == _launch_refusal(refusals[i], codes[i]), files[i])
        else:
            assert_true(launch_answer(error) == Acquired.Unknown(), files[i])


def test_the_not_found_fixture_is_a_not_found_on_a_read_and_a_terminate() raises:
    """The not-found answer is `Refused` with the code `InvalidInstanceID.NotFound`
    and is a not-found, from a read by id and from a terminate; and a launch
    given the same answer is `Unknown`, since the table lists no refusal for it.
    It catches a not-found that is not recognised and one that refuses a launch."""
    var id = InstanceId.new("i-00000000000000001").value()
    var c = client_in(
        _REGION,
        _answers(
            failing_fixture(400, "error_invalid_instance_id_not_found.xml"),
            failing_fixture(400, "error_invalid_instance_id_not_found.xml"),
            failing_fixture(400, "error_invalid_instance_id_not_found.xml"),
        ),
    )
    var ids = List[InstanceId]()
    ids.append(id.copy())
    var errors = List[ApiError]()
    try:
        _ = c.api.describe_instances(DescribeFilter.Ids(ids.copy()))
    except e:
        errors.append(e^)
    try:
        c.api.terminate_instances(ids)
    except e:
        errors.append(e^)
    var launch = _run_request(LaunchPurchase.OnDemand())
    try:
        _ = c.api.run_instances(launch)
    except e:
        errors.append(e^)
    assert_equal(len(errors), 3)
    for error in errors:
        assert_true(error == _refused("InvalidInstanceID.NotFound"))
        assert_true(error.is_not_found())
    assert_true(launch_answer(errors[2]) == Acquired.Unknown())


def test_the_read_calls_class_error_fixtures_by_their_code() raises:
    """The other EC2 calls class the error fixtures by their code too, whichever
    call fails: instance types throttled, zone offerings denied, spot prices
    refused by a transient server error, Capacity Blocks denied, a read by tags
    refused by an invalid parameter. It catches a call that reads an error answer
    on a path of its own."""
    var c = client_in(
        _REGION,
        _answers(
            failing_fixture(503, "error_request_limit_exceeded.xml"),
            failing_fixture(403, "error_unauthorized_operation.xml"),
            failing_fixture(500, "error_internal_error.xml"),
            failing_fixture(401, "error_auth_failure.xml"),
            failing_fixture(400, "error_invalid_parameter_value.xml"),
        ),
    )
    var region = _region()
    var errors = List[ApiError]()
    try:
        _ = c.api.instance_types(region)
    except e:
        errors.append(e^)
    try:
        _ = c.api.zone_offerings(region)
    except e:
        errors.append(e^)
    try:
        _ = c.api.spot_prices(region)
    except e:
        errors.append(e^)
    try:
        _ = c.api.capacity_block_offerings(region, 24)
    except e:
        errors.append(e^)
    try:
        _ = c.api.describe_instances(DescribeFilter.Tags(List[Tag]()))
    except e:
        errors.append(e^)
    assert_equal(len(errors), 5)
    assert_true(errors[0] == _throttled("RequestLimitExceeded"))
    assert_true(errors[1] == _denied("UnauthorizedOperation"))
    assert_true(errors[2] == _refused("InternalError"))
    assert_true(errors[3] == _denied("AuthFailure"))
    assert_true(errors[4] == _refused("InvalidParameterValue"))


def test_json_error_fixtures_are_classed_by_their_type() raises:
    """The JSON error fixtures: Pricing throttling is `Throttled`, its access
    denial is `Denied` and its internal error is `Refused`; Service Quotas'
    too-many-requests is `Throttled`, its access denial `Denied`, and a
    namespaced `NoSuchResourceException` (the account has no entry for the
    quota) is no quota rather than an error. It catches the part of `__type`
    before `#` kept in the code and a missing quota taken for a failure."""
    var prices = client_in(
        _REGION,
        _answers(
            failing_fixture(400, "error_pricing_throttling_exception.json"),
            failing_fixture(400, "error_pricing_access_denied_exception.json"),
            failing_fixture(500, "error_pricing_internal_error_exception.json"),
        ),
    )
    var region = _region()
    var errors = List[ApiError]()
    for _ in range(3):
        try:
            _ = prices.api.on_demand_prices(region)
        except e:
            errors.append(e^)
    assert_equal(len(errors), 3)
    assert_true(errors[0] == _throttled("ThrottlingException"))
    assert_true(errors[1] == _denied("AccessDeniedException"))
    assert_true(errors[2] == _refused("InternalErrorException"))

    var quotas = client_in(
        _REGION,
        _answers(
            failing_fixture(400, "error_quotas_too_many_requests_exception.json"),
            failing_fixture(400, "error_quotas_access_denied_exception.json"),
            failing_fixture(400, "error_quotas_no_such_resource_exception.json"),
        ),
    )
    var quota_errors = List[ApiError]()
    for _ in range(2):
        try:
            _ = quotas.api.vcpu_quota(region, QuotaFamily.Standard, PurchaseKind.OnDemand)
        except e:
            quota_errors.append(e^)
    assert_equal(len(quota_errors), 2)
    assert_true(quota_errors[0] == _throttled("TooManyRequestsException"))
    assert_true(quota_errors[1] == _denied("AccessDeniedException"))
    var none = quotas.api.vcpu_quota(region, QuotaFamily.Standard, PurchaseKind.OnDemand)
    assert_false(Bool(none))


def main() raises:
    test_every_launch_error_fixture_is_its_error_and_its_launch_answer()
    test_the_not_found_fixture_is_a_not_found_on_a_read_and_a_terminate()
    test_the_read_calls_class_error_fixtures_by_their_code()
    test_json_error_fixtures_are_classed_by_their_type()
    print("test_fixtures_errors: PASS")
