# =============================================================================
# test_fixtures_provider.mojo: the provider over the documented answers (the
# files under tests/fixtures/api): acquire, list, observe and release, with the
# real client over the scripted transport.
#
# The port of the three tests of crates/js-provider-ec2/tests/fixtures_parse/
# provider.rs. The API these tests assume is that of test_fixtures_catalog.mojo
# (the support module js_provider_ec2.script: ok_fixture, failing_fixture,
# client_in) and of the provider as test_acquire.mojo and test_lifecycle.mojo
# state it: Ec2Provider[A, K, V](api, clock, catalog, config, verifier) with
# acquire, list, observe and release; Ec2Config.new(scheduler, region, images,
# max_machines).enable().live(); FakeIdentityVerifier.new(key). The client is
# Copyable and a copy shares the script, so the provider holds a copy of it and
# the test keeps its own to read what was sent.
# =============================================================================

from std.testing import assert_equal, assert_true

from clock import ManualClock

from js_elastic import (
    AcquireId,
    AcquireRequest,
    Acquired,
    BootPayload,
    Extra,
    Held,
    HostName,
    HostRef,
    HostStatus,
    Observed,
    Offer,
    PriceUnit,
    Purchase,
    Reason,
    Refusal,
    RefusalCode,
    Released,
    SchedulerId,
)
from js_types import ExecMode

from js_provider_ec2.catalog import Ec2CatalogSettings
from js_provider_ec2.config import Ec2Config, Images
from js_provider_ec2.http_api import HttpEc2
from js_provider_ec2.identity import FakeIdentityVerifier
from js_provider_ec2.launch import ImageId
from js_provider_ec2.model import Region
from js_provider_ec2.provider import Ec2Provider
from js_provider_ec2.script import (
    Answer,
    Client,
    Script,
    WallClock,
    client_in,
    failing_fixture,
    ok_fixture,
    param_is,
    has_param,
)

comptime _REGION: String = "us-east-1"
comptime _SCHEDULER: String = "sched-one"
# The page token the first page of each paged fixture carries.
comptime _TOKEN: String = "EXAMPLE-PAGE-TOKEN-1"
comptime _Api = HttpEc2[Script, WallClock]
comptime _Provider = Ec2Provider[_Api, ManualClock, FakeIdentityVerifier]


def _answers(*items: Answer) -> List[Answer]:
    var out = List[Answer]()
    for item in items:
        out.append(item.copy())
    return out^


struct _Over(Movable):
    """A provider over the real client, and the client's own copy."""

    var provider: _Provider
    var client: Client

    def __init__(out self, var provider: _Provider, var client: Client):
        self.provider = provider^
        self.client = client^


def _provider(var answers: List[Answer]) raises -> _Over:
    """The provider of the fixtures' scheduler and region over `answers`: live,
    enabled, and with room for five machines."""
    var c = client_in(_REGION, answers^)
    var images = Images.new(Optional[ImageId](), ImageId.new("ami-0123456789abcdef0"))
    var config = Ec2Config.new(SchedulerId.new(_SCHEDULER), Region.new(_REGION), images^, 5).enable().live()
    var purchase: List[String] = ["on-demand"]
    var settings = Ec2CatalogSettings.new(_REGION, purchase, Optional[List[String]](), Optional[UInt32]())
    var provider = _Provider(
        c.api.copy(),
        ManualClock(),
        settings^,
        config^,
        FakeIdentityVerifier.new("test-key"),
    )
    return _Over(provider^, c^)


def _offer() -> Offer:
    """`m7i.large` on demand in `us-east-1a` for 11 cents an hour."""
    return Offer(
        id="m7i.large/on-demand",
        zone=Optional[String]("us-east-1a"),
        cpu_millis=2000,
        memory_bytes=UInt64(8192) << 20,
        disk_bytes=0,
        accelerator=None,
        os="linux",
        arch="x86_64",
        isa_level=None,
        exec=ExecMode.Container,
        price_cents_per_hour=Optional[UInt64](11),
        price_unit=PriceUnit.UsCents,
        available=True,
        purchase=Optional[Purchase](Purchase.OnDemand()),
        quota=None,
        block=None,
    )


def _acquire_request(acquire_text: String) raises -> AcquireRequest:
    """An acquire of the scheduler's `m7i.large` on demand in `us-east-1a`."""
    var acquire = AcquireId.new(acquire_text)
    var labels = List[Tuple[String, String]]()
    labels.append(("validation-run", "run-1"))
    return AcquireRequest(
        acquire=acquire.copy(),
        pool="pool-a",
        name=HostName.derive(SchedulerId.new(_SCHEDULER), acquire.copy()),
        offer=_offer(),
        lifetime_ms=Optional[UInt64](),
        labels=labels^,
        payload=BootPayload("#cloud-config\n"),
    )


def _held(id: String, acquire: String, name: String, offer: String, at: String, status: HostStatus) -> Held:
    return Held(
        id=HostRef(id),
        acquire=acquire.copy(),
        name=Optional[String](name),
        offer=offer,
        zone=Optional[String](at),
        status=status.copy(),
        ends_unix_seconds=Optional[UInt64](),
    )


def test_the_provider_acquires_over_the_documented_answers() raises:
    """An acquire over the documented answers reads the acquire's instances
    first (the empty reservation set), then sends `RunInstances`, and answers a
    booting machine of the instance id the launch answer names; and a launch
    answered with the capacity error fixture is a capacity refusal carrying the
    code. It catches a provider that launches without reading first and a
    refusal that is not the documented constant."""
    var over = _provider(_answers(ok_fixture("describe_instances_empty.xml"), ok_fixture("run_instances.xml")))
    var request = _acquire_request("acq-one")
    var answer = over.provider.acquire(request)
    var expected = Acquired.Accepted(
        _held(
            "i-0123456789abcdef0",
            "acq-one",
            "js-865c0ebee0c3-2ba7a7c4602a",
            "m7i.large/on-demand",
            "us-east-1a",
            HostStatus.Booting(),
        ),
        List[Extra](),
    )
    assert_true(answer == expected, String(answer))
    var sent = over.client.script.sent()
    assert_equal(len(sent), 2)
    assert_true(param_is(sent[0], "Action", "DescribeInstances"))
    assert_true(param_is(sent[0], "Filter.2.Value.1", "acq-one"))
    assert_true(param_is(sent[1], "Action", "RunInstances"))
    assert_true(param_is(sent[1], "TagSpecification.1.Tag.4.Key", "js-label:validation-run"))

    var refusing = _provider(
        _answers(
            ok_fixture("describe_instances_empty.xml"),
            failing_fixture(500, "error_insufficient_instance_capacity.xml"),
        )
    )
    var refused = refusing.provider.acquire(request)
    assert_true(
        refused
        == Acquired.Refused(Refusal(RefusalCode.Capacity, Reason.Api("InsufficientInstanceCapacity"))),
        String(refused),
    )


def test_the_provider_lists_the_machines_of_both_pages() raises:
    """The provider's list over the two documented pages asks for the
    scheduler's mark with the second page's token, and holds the four instances
    of this scheduler that are not terminated or stopped, each with its acquire
    id, name, type, zone and status in the order the cloud gave them. It catches
    a page dropped and a stopped instance counted as held."""
    var over = _provider(
        _answers(
            ok_fixture("describe_instances_by_tags_page1.xml"),
            ok_fixture("describe_instances_by_tags_page2.xml"),
        )
    )
    var listed = over.provider.list()
    var expected = List[Held]()
    expected.append(
        _held("i-0123456789abcdef0", "acq-one", "js-865c0ebee0c3-2ba7a7c4602a", "m7i.large", "us-east-1a", HostStatus.Active())
    )
    expected.append(
        _held("i-0fedcba9876543210", "acq-two", "js-865c0ebee0c3-f1bf74457ee1", "p5.48xlarge", "us-east-1b", HostStatus.Booting())
    )
    expected.append(
        _held("i-00000000000000001", "acq-three", "js-865c0ebee0c3-20af312fcbec", "m7i.large", "us-east-1a", HostStatus.Terminating())
    )
    expected.append(
        _held("i-00000000000000002", "acq-four", "js-865c0ebee0c3-45ec05fda159", "m7i.large", "us-east-1a", HostStatus.Terminating())
    )
    assert_equal(len(listed), len(expected))
    for i in range(len(expected)):
        assert_true(listed[i] == expected[i], String(listed[i]))
    var sent = over.client.script.sent()
    assert_equal(len(sent), 2)
    assert_true(param_is(sent[0], "Filter.1.Name", "tag:js-scheduler"))
    assert_true(not has_param(sent[0], "Filter.2.Name"))
    assert_true(param_is(sent[1], "NextToken", _TOKEN))


def test_the_provider_observes_and_releases_over_the_documented_answers() raises:
    """The provider observes an instance by id from the by-id fixture as present
    and active, observes the not-found fixture as absent, and releases an
    instance it launched by reading it, terminating it and reading it again,
    which the not-found fixture answers as gone. It catches a not-found taken for
    unknown and a terminate sent for an instance the read did not show as ours."""
    var id = HostRef("i-0123456789abcdef0")
    var over = _provider(
        _answers(
            ok_fixture("describe_instances_by_ids.xml"),
            failing_fixture(400, "error_invalid_instance_id_not_found.xml"),
            ok_fixture("describe_instances_by_ids.xml"),
            ok_fixture("terminate_instances.xml"),
            failing_fixture(400, "error_invalid_instance_id_not_found.xml"),
        )
    )
    assert_true(over.provider.observe(id) == Observed.Present(HostStatus.Active()))
    assert_true(over.provider.observe(id) == Observed.Absent())
    assert_true(over.provider.release(id) == Released.Gone())
    var actions: List[String] = [
        "DescribeInstances",
        "DescribeInstances",
        "DescribeInstances",
        "TerminateInstances",
        "DescribeInstances",
    ]
    var sent = over.client.script.sent()
    assert_equal(len(sent), len(actions))
    for i in range(len(actions)):
        assert_true(param_is(sent[i], "Action", actions[i]), String(i))


def main() raises:
    test_the_provider_acquires_over_the_documented_answers()
    test_the_provider_lists_the_machines_of_both_pages()
    test_the_provider_observes_and_releases_over_the_documented_answers()
    print("test_fixtures_provider: PASS")
