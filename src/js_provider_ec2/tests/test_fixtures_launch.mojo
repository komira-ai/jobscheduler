# =============================================================================
# test_fixtures_launch.mojo: the launch side of the documented answers (the
# files under tests/fixtures/api): `RunInstances`, `DescribeInstances` and
# `TerminateInstances`, read by the real client.
#
# The port of the five tests of crates/js-provider-ec2/tests/fixtures_parse/
# launch.rs. The API these tests assume is that of test_fixtures_catalog.mojo
# (the support module js_provider_ec2.script: ok_fixture, client_in) and of the
# launch records as test_http_launch.mojo states them; InstanceState.status()
# -> js_elastic.HostStatus.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import AcquireId, HostStatus, SchedulerId

from js_provider_ec2.http_api import EC2_API_VERSION
from js_provider_ec2.launch import (
    ClientToken,
    DescribeFilter,
    ImageId,
    InstanceId,
    InstanceState,
    LaunchPurchase,
    RunRequest,
    Tag,
    UserData,
)
from js_provider_ec2.model import InstanceType, Region, Zone
from js_provider_ec2.script import Answer, client_in, has_param, ok_fixture, param_is

comptime _REGION: String = "us-east-1"
comptime _SCHEDULER: String = "sched-one"
# The page token the first page of each paged fixture carries.
comptime _TOKEN: String = "EXAMPLE-PAGE-TOKEN-1"


def _answers(*items: Answer) -> List[Answer]:
    var out = List[Answer]()
    for item in items:
        out.append(item.copy())
    return out^


def _region() raises -> Region:
    return Region.new(_REGION)


def _run_request(var purchase: LaunchPurchase) raises -> RunRequest:
    """The client token and tags of the launch the RunInstances fixture
    answers."""
    var tags = List[Tag]()
    tags.append(Tag("js-scheduler", _SCHEDULER))
    tags.append(Tag("js-acquire-id", "acq-one"))
    tags.append(Tag("Name", "js-865c0ebee0c3-2ba7a7c4602a"))
    tags.append(Tag("js-label:validation-run", "run-1"))
    var bytes = List[UInt8]()
    bytes.extend(Span("#cloud-config\n".as_bytes()))
    return RunRequest(
        image=ImageId.new("ami-0123456789abcdef0").value(),
        instance_type=InstanceType("m7i.large"),
        zone=Zone("us-east-1a"),
        purchase=purchase^,
        user_data=UserData.new(bytes^),
        tags=tags^,
        client_token=ClientToken.derive(AcquireId.new("acq-one"), SchedulerId.new(_SCHEDULER)),
    )


def test_run_instances_sends_the_launch_and_reads_the_instance_id() raises:
    """`RunInstances` sends the image, type, count of one, zone, client token,
    the tags as a tag specification for instances, and the user data in base64
    (and the spot market option only for a spot launch), and the ids of the
    answer's `instancesSet` come back. It catches a launch parameter sent under
    another name and an id read from another element."""
    var c = client_in(_REGION, _answers(ok_fixture("run_instances.xml"), ok_fixture("run_instances.xml")))
    var ids = c.api.run_instances(_run_request(LaunchPurchase.OnDemand()))
    assert_equal(len(ids), 1)
    assert_equal(ids[0].as_str(), "i-0123456789abcdef0")
    var spot = c.api.run_instances(_run_request(LaunchPurchase.Spot()))
    assert_equal(len(spot), 1)
    assert_equal(spot[0].as_str(), "i-0123456789abcdef0")
    var sent = c.script.sent()
    var request = sent[0].copy()
    var token = ClientToken.derive(AcquireId.new("acq-one"), SchedulerId.new(_SCHEDULER))
    var names: List[String] = [
        "Action",
        "Version",
        "ImageId",
        "InstanceType",
        "MinCount",
        "MaxCount",
        "Placement.AvailabilityZone",
        "ClientToken",
        "TagSpecification.1.ResourceType",
        "TagSpecification.1.Tag.1.Key",
        "TagSpecification.1.Tag.1.Value",
        "TagSpecification.1.Tag.2.Key",
        "TagSpecification.1.Tag.2.Value",
        "TagSpecification.1.Tag.3.Key",
        "TagSpecification.1.Tag.3.Value",
        "TagSpecification.1.Tag.4.Key",
        "TagSpecification.1.Tag.4.Value",
        "UserData",
    ]
    var values: List[String] = [
        "RunInstances",
        EC2_API_VERSION,
        "ami-0123456789abcdef0",
        "m7i.large",
        "1",
        "1",
        "us-east-1a",
        token.as_str(),
        "instance",
        "js-scheduler",
        _SCHEDULER,
        "js-acquire-id",
        "acq-one",
        "Name",
        "js-865c0ebee0c3-2ba7a7c4602a",
        "js-label:validation-run",
        "run-1",
        "I2Nsb3VkLWNvbmZpZwo=",
    ]
    for i in range(len(names)):
        assert_true(param_is(request, names[i], values[i]), names[i])
    assert_false(has_param(request, "InstanceMarketOptions.MarketType"))
    assert_true(param_is(sent[1], "InstanceMarketOptions.MarketType", "spot"))


def test_describe_instances_by_id_reads_the_instance_and_its_tags() raises:
    """`DescribeInstances` by id sends the ids and no page size, and reads the
    instance's id, state, type, zone, image and tags (the scheduler, acquire,
    name and label marks) from the reservation set. It catches a tag read back
    under the wrong key and an id filter sent as a tag filter."""
    var c = client_in(_REGION, _answers(ok_fixture("describe_instances_by_ids.xml")))
    var id = InstanceId.new("i-0123456789abcdef0").value()
    var ids = List[InstanceId]()
    ids.append(id.copy())
    var rows = c.api.describe_instances(DescribeFilter.Ids(ids^))
    var sent = c.script.sent()
    assert_equal(len(sent), 1)
    assert_true(param_is(sent[0], "Action", "DescribeInstances"))
    assert_true(param_is(sent[0], "InstanceId.1", id.as_str()))
    assert_false(has_param(sent[0], "MaxResults"))
    assert_false(has_param(sent[0], "Filter.1.Name"))
    assert_equal(len(rows), 1)
    var row = rows[0].copy()
    assert_true(row.id == id)
    assert_true(row.state == InstanceState.Running)
    assert_true(row.instance_type == InstanceType("m7i.large"))
    assert_true(row.zone == Zone("us-east-1a"))
    assert_equal(row.image.as_str(), "ami-0123456789abcdef0")
    assert_equal(row.tag("js-scheduler").value(), _SCHEDULER)
    assert_equal(row.tag("js-acquire-id").value(), "acq-one")
    assert_equal(row.tag("Name").value(), "js-865c0ebee0c3-2ba7a7c4602a")
    assert_equal(row.tag("js-label:validation-run").value(), "run-1")
    assert_false(Bool(row.tag("absent")))


def test_describe_instances_by_tags_merges_pages_and_maps_every_state() raises:
    """`DescribeInstances` by the scheduler's marks is read over two pages: the
    filters name the marks, the second request carries the first answer's token,
    the reservations of both pages are flattened in order, and every state the
    fixtures carry is read as itself and maps to the status the scheduler reads
    it as (pending is booting, running active, shutting-down and stopping
    terminating, stopped and terminated terminated). It catches a reservation
    skipped at a page boundary and a state name that is not mapped."""
    var c = client_in(
        _REGION,
        _answers(
            ok_fixture("describe_instances_by_tags_page1.xml"),
            ok_fixture("describe_instances_by_tags_page2.xml"),
        ),
    )
    var marks = List[Tag]()
    marks.append(Tag("js-scheduler", _SCHEDULER))
    marks.append(Tag("js-acquire-id", "acq-one"))
    var rows = c.api.describe_instances(DescribeFilter.Tags(marks^))
    var sent = c.script.sent()
    assert_equal(len(sent), 2)
    for request in sent:
        assert_true(param_is(request, "MaxResults", "500"))
        assert_true(param_is(request, "Filter.1.Name", "tag:js-scheduler"))
        assert_true(param_is(request, "Filter.1.Value.1", _SCHEDULER))
        assert_true(param_is(request, "Filter.2.Name", "tag:js-acquire-id"))
        assert_true(param_is(request, "Filter.2.Value.1", "acq-one"))
    assert_false(has_param(sent[0], "NextToken"))
    assert_true(param_is(sent[1], "NextToken", _TOKEN))

    var ids: List[String] = [
        "i-0123456789abcdef0",
        "i-0fedcba9876543210",
        "i-00000000000000001",
        "i-00000000000000002",
        "i-00000000000000003",
        "i-00000000000000004",
    ]
    var states: List[InstanceState] = [
        InstanceState.Running,
        InstanceState.Pending,
        InstanceState.ShuttingDown,
        InstanceState.Stopping,
        InstanceState.Stopped,
        InstanceState.Terminated,
    ]
    var statuses: List[HostStatus] = [
        HostStatus.Active(),
        HostStatus.Booting(),
        HostStatus.Terminating(),
        HostStatus.Terminating(),
        HostStatus.Terminated(),
        HostStatus.Terminated(),
    ]
    var kinds: List[String] = ["m7i.large", "p5.48xlarge", "m7i.large", "m7i.large", "m7i.large", "m7i.large"]
    var zones: List[String] = ["us-east-1a", "us-east-1b", "us-east-1a", "us-east-1a", "us-east-1a", "us-east-1a"]
    var acquires: List[String] = ["acq-one", "acq-two", "acq-three", "acq-four", "acq-five", "acq-six"]
    assert_equal(len(rows), len(ids))
    for i in range(len(ids)):
        assert_equal(rows[i].id.as_str(), ids[i])
        assert_true(rows[i].state == states[i], ids[i])
        assert_true(rows[i].state.status() == statuses[i], ids[i])
        assert_equal(rows[i].instance_type.as_str(), kinds[i], ids[i])
        assert_equal(rows[i].zone.as_str(), zones[i], ids[i])
        assert_equal(rows[i].tag("js-acquire-id").value(), acquires[i], ids[i])
    assert_equal(rows[0].tag("js-label:validation-run").value(), "run-1")
    assert_false(Bool(rows[1].tag("js-label:validation-run")))
    assert_equal(rows[1].tag("Name").value(), "js-865c0ebee0c3-f1bf74457ee1")


def test_an_empty_reservation_set_is_no_instances() raises:
    """A `DescribeInstances` answer with an empty reservation set is no instance,
    not an error. It catches an empty list read as an unreadable answer."""
    var c = client_in(_REGION, _answers(ok_fixture("describe_instances_empty.xml")))
    assert_equal(len(c.api.describe_instances(DescribeFilter.Tags(List[Tag]()))), 0)


def test_terminate_instances_sends_the_ids_and_succeeds_on_the_answer() raises:
    """`TerminateInstances` sends the ids and its answer is a success whatever
    its body holds. It catches ids sent under a different parameter name."""
    var c = client_in(_REGION, _answers(ok_fixture("terminate_instances.xml")))
    var id = InstanceId.new("i-0123456789abcdef0").value()
    var ids = List[InstanceId]()
    ids.append(id.copy())
    c.api.terminate_instances(ids)
    var sent = c.script.sent()
    assert_true(param_is(sent[0], "Action", "TerminateInstances"))
    assert_true(param_is(sent[0], "InstanceId.1", id.as_str()))


def main() raises:
    test_run_instances_sends_the_launch_and_reads_the_instance_id()
    test_describe_instances_by_id_reads_the_instance_and_its_tags()
    test_describe_instances_by_tags_merges_pages_and_maps_every_state()
    test_an_empty_reservation_set_is_no_instances()
    test_terminate_instances_sends_the_ids_and_succeeds_on_the_answer()
    print("test_fixtures_launch: PASS")
