# =============================================================================
# test_http_launch.mojo: the launch side of the real client over the scripted
# transport: `RunInstances`, `DescribeInstances` and `TerminateInstances`, the
# request each makes and the records each answer is read into.
#
# The port of the eight tests of crates/js-provider-ec2/tests/http/launch.rs.
# The API these tests assume is that of test_http_wire.mojo (the support module
# js_provider_ec2.script and HttpEc2) and of the launch records as
# test_ids.mojo and test_fake.mojo use them: Tag(key, value) with `.key` and
# `.value`; Instance(id, state, tags, instance_type, zone, image) with
# tag(key) -> Optional[String]; RunRequest(image, instance_type, zone,
# purchase, user_data, tags, client_token); ClientToken.as_str();
# DescribeFilter.Tags / DescribeFilter.Ids; InstanceId.new(text) ->
# Optional[InstanceId] with as_str().
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from aws_core import CredentialHttpRequest

from js_elastic import AcquireId, SchedulerId

from js_provider_ec2.error import ApiError
from js_provider_ec2.http_api import EC2_API_VERSION
from js_provider_ec2.launch import (
    ClientToken,
    DescribeFilter,
    ImageId,
    Instance,
    InstanceId,
    InstanceState,
    LaunchPurchase,
    RunRequest,
    Tag,
    UserData,
)
from js_provider_ec2.model import InstanceType, Zone
from js_provider_ec2.script import (
    REGION,
    Answer,
    client,
    form,
    has_param,
    param_is,
    url_of,
    xml,
)

comptime _IMAGE: String = "ami-0123456789abcdef0"


def _answers(*items: Answer) -> List[Answer]:
    var out = List[Answer]()
    for item in items:
        out.append(item.copy())
    return out^


def _id(text: String) raises -> InstanceId:
    return InstanceId.new(text).value()


def _tag(key: String, value: String) -> Tag:
    return Tag(key, value)


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _request(var purchase: LaunchPurchase, user_data: String, var tags: List[Tag]) raises -> RunRequest:
    return RunRequest(
        image=ImageId.new(_IMAGE).value(),
        instance_type=InstanceType("p5.48xlarge"),
        zone=Zone("zone-a1"),
        purchase=purchase^,
        user_data=UserData.new(_bytes(user_data)),
        tags=tags^,
        client_token=ClientToken.derive(AcquireId.new("acquire-1"), SchedulerId.new("scheduler-1")),
    )


def _run_answer(ids: List[String]) -> String:
    var items = String("")
    for id in ids:
        items += "<item><instanceId>" + id + "</instanceId><imageId>" + _IMAGE + "</imageId></item>"
    return xml(
        "RunInstancesResponse",
        "<reservationId>r-0123456789abcdef0</reservationId><instancesSet>" + items + "</instancesSet>",
    )


def _same_form(request: CredentialHttpRequest, names: List[String], values: List[String]) raises:
    """The form of `request` holds exactly the pairs `names` and `values`, in
    any order."""
    var pairs = form(request)
    assert_equal(len(pairs), len(names))
    for i in range(len(names)):
        var found = False
        for pair in pairs:
            if pair.key == names[i] and pair.value == values[i]:
                found = True
        assert_true(found, names[i] + "=" + values[i])


def _run_error(api_answers: List[Answer], request: RunRequest) raises -> Optional[ApiError]:
    var c = client(api_answers.copy())
    try:
        _ = c.api.run_instances(request)
    except e:
        return Optional[ApiError](e^)
    return Optional[ApiError]()


def test_an_on_demand_launch_is_one_run_instances_with_its_tags_and_user_data() raises:
    """An on-demand `run_instances` sends one `RunInstances` for one instance
    with the image, type, zone, client token, the user data in base64 and every
    tag under the instance resource type, and no market option, and answers the
    id in the reply. It catches a launch that leaves a tag off, sends the user
    data as it is, or buys spot."""
    var tags = List[Tag]()
    tags.append(_tag("js-scheduler", "scheduler-1"))
    tags.append(_tag("Name", "a b&c=d"))
    var launch = _request(LaunchPurchase.OnDemand(), "join=secret-join-token\n", tags^)
    var c = client(_answers(Answer.ok(_run_answer(["i-0123456789abcdef0"]))))
    var ids = c.api.run_instances(launch)
    assert_equal(len(ids), 1)
    assert_equal(ids[0].as_str(), "i-0123456789abcdef0")
    var sent = c.script.sent()
    assert_equal(len(sent), 1)
    assert_equal(url_of(sent[0]), "https://ec2." + REGION + ".amazonaws.com/")
    var names: List[String] = [
        "Action",
        "ClientToken",
        "ImageId",
        "InstanceType",
        "MaxCount",
        "MinCount",
        "Placement.AvailabilityZone",
        "TagSpecification.1.ResourceType",
        "TagSpecification.1.Tag.1.Key",
        "TagSpecification.1.Tag.1.Value",
        "TagSpecification.1.Tag.2.Key",
        "TagSpecification.1.Tag.2.Value",
        "UserData",
        "Version",
    ]
    var values: List[String] = [
        "RunInstances",
        launch.client_token.as_str(),
        _IMAGE,
        "p5.48xlarge",
        "1",
        "1",
        "zone-a1",
        "instance",
        "js-scheduler",
        "scheduler-1",
        "Name",
        "a b&c=d",
        "am9pbj1zZWNyZXQtam9pbi10b2tlbgo=",
        EC2_API_VERSION,
    ]
    _same_form(sent[0], names, values)


def test_a_spot_launch_names_the_market_and_empty_user_data_is_left_out() raises:
    """A spot launch adds the spot market type and nothing else, and a launch
    with no user data and no tags sends neither a `UserData` nor a tag
    specification entry. It catches an empty `UserData` parameter, which the
    cloud may refuse."""
    var c = client(_answers(Answer.ok(_run_answer(["i-0123456789abcdef0"]))))
    _ = c.api.run_instances(_request(LaunchPurchase.Spot(), "", List[Tag]()))
    var sent = c.script.sent()
    assert_true(param_is(sent[0], "InstanceMarketOptions.MarketType", "spot"))
    assert_false(has_param(sent[0], "UserData"))
    assert_false(has_param(sent[0], "TagSpecification.1.Tag.1.Key"))


def test_run_instances_answers_every_id_the_cloud_names() raises:
    """An answer naming no instance is an empty list (the caller decides what
    that means), an answer naming two gives both in order, and an id that is not
    an instance id is unreadable. It catches a launch that reads only the first
    instance."""
    var launch = _request(LaunchPurchase.OnDemand(), "", List[Tag]())
    var none = client(_answers(Answer.ok(_run_answer(List[String]()))))
    assert_equal(len(none.api.run_instances(launch)), 0)
    var both = client(_answers(Answer.ok(_run_answer(["i-0123456789abcdef0", "i-0123abcd"]))))
    var ids = both.api.run_instances(launch)
    assert_equal(len(ids), 2)
    assert_equal(ids[0].as_str(), "i-0123456789abcdef0")
    assert_equal(ids[1].as_str(), "i-0123abcd")
    var bad = _run_error(_answers(Answer.ok(_run_answer(["not-an-id"]))), launch)
    assert_true(bad.value() == ApiError.Unreadable("instanceId is not an instance id"))


def test_a_refused_launch_is_the_cloud_code_without_its_message() raises:
    """A refusal of the launch comes back as the cloud's error code, and the
    message of the answer is not in the error. It catches an error that keeps the
    cloud's text, which may echo the request."""
    var body = String(
        "<Response><Errors><Error><Code>InsufficientInstanceCapacity</Code>"
        "<Message>no capacity for join=secret-join-token</Message></Error></Errors>"
        "<RequestID>0000</RequestID></Response>"
    )
    var launch = _request(LaunchPurchase.OnDemand(), "", List[Tag]())
    var found = _run_error(_answers(Answer.status(500, body)), launch)
    assert_true(found.value() == ApiError.answered("InsufficientInstanceCapacity"))
    assert_false(String(found.value()).find("secret-join-token").or_else(-1) >= 0)


def _instance_xml(id: String, state: String, tags: String) -> String:
    return (
        "<item><instanceId>"
        + id
        + "</instanceId><imageId>"
        + _IMAGE
        + "</imageId><instanceState><code>16</code><name>"
        + state
        + "</name></instanceState><instanceType>p5.48xlarge</instanceType>"
        "<placement><availabilityZone>zone-a1</availabilityZone></placement><tagSet>"
        + tags
        + "</tagSet></item>"
    )


def _described(reservations: List[String], next: String) -> String:
    var sets = String("")
    for instances in reservations:
        sets += "<item><reservationId>r-1</reservationId><instancesSet>" + instances + "</instancesSet></item>"
    return xml("DescribeInstancesResponse", "<reservationSet>" + sets + "</reservationSet>" + next)


def _is_row(row: Instance, id: String, state: InstanceState, tag_count: Int) raises:
    assert_equal(row.id.as_str(), id)
    assert_true(row.state == state, id)
    assert_equal(len(row.tags), tag_count, id)
    assert_equal(row.instance_type.as_str(), "p5.48xlarge")
    assert_equal(row.zone.as_str(), "zone-a1")
    assert_equal(row.image.as_str(), _IMAGE)


def test_a_describe_by_tags_filters_pages_and_reads_every_instance() raises:
    """A describe by tags sends a filter per tag (`tag:<key>` and its value) and
    a page size, reads the instances of every reservation of every page with
    their states and tags (a tag with no value has an empty one, text with
    entities and CDATA is read as written), and sends the token of the first page
    with the second. It catches a filter on the wrong name and a read of the
    first reservation only."""
    var first = _instance_xml(
        "i-0123456789abcdef0",
        "running",
        "<item><key>js-scheduler</key><value>scheduler-1</value></item>"
        "<item><key>note</key><value>a &amp; b &#33; <![CDATA[<c>]]></value></item>"
        "<!-- a comment --><item><key>empty</key></item>",
    )
    var second = _instance_xml("i-0123abcd", "terminated", "")
    var c = client(
        _answers(
            Answer.ok(_described([first, second], "<nextToken>page-two</nextToken>")),
            Answer.ok(_described([_instance_xml("i-0fedcba987654321f", "shutting-down", "")], "<nextToken></nextToken>")),
        )
    )
    var filter = List[Tag]()
    filter.append(_tag("js-scheduler", "scheduler-1"))
    filter.append(_tag("a", "b"))
    var rows = c.api.describe_instances(DescribeFilter.Tags(filter^))
    assert_equal(len(rows), 3)
    _is_row(rows[0], "i-0123456789abcdef0", InstanceState.Running, 3)
    assert_equal(rows[0].tags[0].key, "js-scheduler")
    assert_equal(rows[0].tags[0].value, "scheduler-1")
    assert_equal(rows[0].tags[1].key, "note")
    assert_equal(rows[0].tags[1].value, "a & b ! <c>")
    assert_equal(rows[0].tags[2].key, "empty")
    assert_equal(rows[0].tags[2].value, "")
    _is_row(rows[1], "i-0123abcd", InstanceState.Terminated, 0)
    _is_row(rows[2], "i-0fedcba987654321f", InstanceState.ShuttingDown, 0)
    var sent = c.script.sent()
    assert_equal(len(sent), 2)
    var names: List[String] = [
        "Action",
        "Filter.1.Name",
        "Filter.1.Value.1",
        "Filter.2.Name",
        "Filter.2.Value.1",
        "MaxResults",
        "Version",
    ]
    var values: List[String] = [
        "DescribeInstances",
        "tag:js-scheduler",
        "scheduler-1",
        "tag:a",
        "b",
        "500",
        EC2_API_VERSION,
    ]
    _same_form(sent[0], names, values)
    assert_true(param_is(sent[1], "NextToken", "page-two"))


def test_a_describe_by_ids_names_the_ids_and_not_found_is_an_error() raises:
    """A describe by ids sends one `InstanceId.N` per id and no page size (the
    cloud refuses both together), an empty answer is an empty list, and the
    cloud's `InvalidInstanceID.NotFound` is an error that says so. It catches a
    page size sent with ids."""
    var ids = List[InstanceId]()
    ids.append(_id("i-0123456789abcdef0"))
    ids.append(_id("i-0123abcd"))
    var c = client(
        _answers(
            Answer.ok(_described([_instance_xml("i-0123abcd", "pending", "")], "")),
            Answer.ok(xml("DescribeInstancesResponse", "")),
            Answer.status(
                400,
                "<Response><Errors><Error><Code>InvalidInstanceID.NotFound</Code></Error></Errors></Response>",
            ),
        )
    )
    var found = c.api.describe_instances(DescribeFilter.Ids(ids.copy()))
    assert_equal(len(found), 1)
    _is_row(found[0], "i-0123abcd", InstanceState.Pending, 0)
    var sent = c.script.sent()
    assert_true(param_is(sent[0], "InstanceId.1", "i-0123456789abcdef0"))
    assert_true(param_is(sent[0], "InstanceId.2", "i-0123abcd"))
    assert_false(has_param(sent[0], "MaxResults"))
    assert_equal(len(c.api.describe_instances(DescribeFilter.Ids(ids.copy()))), 0)
    var failed = Optional[ApiError]()
    try:
        _ = c.api.describe_instances(DescribeFilter.Ids(ids.copy()))
    except e:
        failed = e^
    assert_true(failed.value().is_not_found())


def test_an_instance_with_a_missing_or_bad_field_is_unreadable() raises:
    """An instance with a missing field, an id, state or image the crate does not
    know, or a tag with no key is unreadable and names what. It catches a read
    that skips the instance and returns a short list."""
    var good = _instance_xml("i-0123456789abcdef0", "running", "<item><key>k</key><value>v</value></item>")
    var from_text: List[String] = [
        "<instanceId>i-0123456789abcdef0</instanceId>",
        "<instanceId>i-0123456789abcdef0</instanceId>",
        "<name>running</name>",
        "<name>running</name>",
        "<key>k</key>",
        "<instanceType>p5.48xlarge</instanceType>",
        "<availabilityZone>zone-a1</availabilityZone>",
        "<imageId>" + _IMAGE + "</imageId>",
    ]
    var to_text: List[String] = [
        "<instanceId>vm-1</instanceId>",
        "",
        "<name>sleeping</name>",
        "",
        "",
        "",
        "",
        "<imageId>image-1</imageId>",
    ]
    var what: List[String] = [
        "instanceId is not an instance id",
        "instanceId is missing",
        "instanceState/name is not a state",
        "instanceState/name is missing",
        "key is missing",
        "instanceType is missing",
        "placement/availabilityZone is missing",
        "imageId is not an image id",
    ]
    for i in range(len(what)):
        assert_true(good.find(from_text[i]).or_else(-1) >= 0, from_text[i])
        var broken = good.replace(from_text[i], to_text[i])
        var c = client(_answers(Answer.ok(_described([broken], ""))))
        var filter = List[Tag]()
        filter.append(_tag("k", "v"))
        var found = Optional[ApiError]()
        try:
            _ = c.api.describe_instances(DescribeFilter.Tags(filter^))
        except e:
            found = e^
        assert_true(Bool(found), what[i])
        assert_true(found.value() == ApiError.Unreadable(what[i]), what[i])


def test_terminate_names_every_id_and_succeeds_on_a_success_answer() raises:
    """`terminate_instances` sends one `TerminateInstances` naming every id,
    succeeds on any success answer whatever its body, and fails with the cloud's
    code when the cloud refuses. It catches a terminate that reads the answer's
    body and fails on one it does not understand."""
    var ids = List[InstanceId]()
    ids.append(_id("i-0123456789abcdef0"))
    ids.append(_id("i-0123abcd"))
    var c = client(
        _answers(
            Answer.ok("not xml at all <"),
            Answer.status(
                400,
                "<Response><Errors><Error><Code>InvalidInstanceID.NotFound</Code></Error></Errors></Response>",
            ),
        )
    )
    c.api.terminate_instances(ids)
    var failed = Optional[ApiError]()
    try:
        c.api.terminate_instances(ids)
    except e:
        failed = e^
    assert_true(failed.value().is_not_found())
    var sent = c.script.sent()
    assert_true(param_is(sent[0], "Action", "TerminateInstances"))
    assert_true(param_is(sent[0], "InstanceId.1", "i-0123456789abcdef0"))
    assert_true(param_is(sent[0], "InstanceId.2", "i-0123abcd"))


def main() raises:
    test_an_on_demand_launch_is_one_run_instances_with_its_tags_and_user_data()
    test_a_spot_launch_names_the_market_and_empty_user_data_is_left_out()
    test_run_instances_answers_every_id_the_cloud_names()
    test_a_refused_launch_is_the_cloud_code_without_its_message()
    test_a_describe_by_tags_filters_pages_and_reads_every_instance()
    test_a_describe_by_ids_names_the_ids_and_not_found_is_an_error()
    test_an_instance_with_a_missing_or_bad_field_is_unreadable()
    test_terminate_names_every_id_and_succeeds_on_a_success_answer()
    print("test_http_launch: PASS")
