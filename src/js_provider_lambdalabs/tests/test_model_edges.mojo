# =============================================================================
# test_model_edges.mojo: how records compare and print when a list in them
# holds more than one element or differs from the other side's.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import HostStatus, Secret

from js_provider_lambdalabs import (
    Architecture,
    FakeLambda,
    Instance,
    InstanceId,
    InstanceTypeOffer,
    Region,
    Tag,
)
from js_provider_lambdalabs.model import LaunchRequest


def _offer(regions: List[Region]) -> InstanceTypeOffer:
    return InstanceTypeOffer(
        name="t",
        description="",
        gpu_description="",
        price_cents_per_hour=UInt64(1),
        vcpus=1,
        memory_gib=1,
        storage_gib=1,
        gpus=1,
        architecture=Architecture.X86_64(),
        regions=regions.copy(),
    )


def _instance(first_healthy: Optional[Int64], tags: List[Tag]) raises -> Instance:
    return Instance(
        id=InstanceId.new("a1b2c3d4e5f60718293a4b5c6d7e8f90"),
        name=Optional[String](),
        status=HostStatus.Active(),
        region="region-a",
        instance_type="gpu_1x_h100_sxm5",
        ip=Optional[String](),
        private_ip=Optional[String](),
        hostname=Optional[String](),
        first_healthy=first_healthy.copy(),
        tags=tags.copy(),
    )


def test_offers_with_other_regions_are_not_equal() raises:
    """Two offers that differ only in the name of a region are not equal, and
    two that list the same regions are."""
    var a = List[Region]()
    a.append(Region("region-a", "A"))
    var b = List[Region]()
    b.append(Region("region-b", "A"))
    assert_true(_offer(a) == _offer(a))
    assert_true(_offer(a) != _offer(b))
    var two = List[Region]()
    two.append(Region("region-a", "A"))
    two.append(Region("region-b", "A"))
    assert_true(_offer(a) != _offer(two))


def test_instances_compare_by_first_healthy_and_by_tag() raises:
    """Two instances differ when only one of them has a first-healthy time,
    when the times differ, or when a tag differs; equal ones are equal."""
    var none = List[Tag]()
    var one = List[Tag]()
    one.append(Tag("k", "v"))
    var other = List[Tag]()
    other.append(Tag("k", "w"))
    var five = Optional[Int64](Int64(5))
    var six = Optional[Int64](Int64(6))
    assert_true(_instance(five, one) == _instance(five, one))
    assert_true(_instance(Optional[Int64](), none) == _instance(Optional[Int64](), none))
    assert_true(_instance(five, none) != _instance(Optional[Int64](), none))
    assert_true(_instance(Optional[Int64](), none) != _instance(five, none))
    assert_true(_instance(five, none) != _instance(six, none))
    assert_true(_instance(five, one) != _instance(five, other))
    assert_true(_instance(five, one) != _instance(five, none))


def test_a_request_prints_every_tag_and_every_ruleset_id() raises:
    """A request with two tags and two rulesets prints both of each, in
    order, separated by a comma, and none of its user data."""
    var request = LaunchRequest(
        region="region-a",
        instance_type="gpu_1x_h100_sxm5",
        ssh_key="key",
        name="box",
        tags=List[Tag](),
        user_data=Optional[Secret](Secret("TOKEN-CANARY")),
        firewall_ruleset_ids=List[String](),
    )
    request.tags.append(Tag("k1", "v1"))
    request.tags.append(Tag("k2", "v2"))
    request.firewall_ruleset_ids.append("fw-1")
    request.firewall_ruleset_ids.append("fw-2")
    var shown = String(request)
    assert_equal(shown.find("TOKEN-CANARY").or_else(-1), -1, shown)
    assert_true(shown.find('firewall_ruleset_ids: ["fw-1", "fw-2"]').or_else(-1) >= 0, shown)
    assert_true(shown.find(", ").or_else(-1) >= 0, shown)
    assert_true(shown.find(String(Tag("k1", "v1")) + ", " + String(Tag("k2", "v2"))).or_else(-1) >= 0, shown)


def test_a_launch_record_prints_every_ruleset_id() raises:
    """A launch that names two rulesets of its region is recorded and printed
    with both ids."""
    var fake = FakeLambda()
    var regions = List[Region]()
    regions.append(Region("region-a", ""))
    var offer = _offer(regions)
    offer.name = "gpu_1x_h100_sxm5"
    fake.set_offers([offer^])
    var first = fake.add_firewall_ruleset("js-x-one", "region-a", 0)
    var second = fake.add_firewall_ruleset("js-x-two", "region-a", 0)
    var request = LaunchRequest(
        region="region-a",
        instance_type="gpu_1x_h100_sxm5",
        ssh_key="key",
        name="box",
        tags=List[Tag](),
        user_data=Optional[Secret](),
        firewall_ruleset_ids=[first, second],
    )
    _ = fake.launch(request)
    var shown = String(fake.launches()[0])
    assert_true(shown.find('firewall_ruleset_ids: ["' + first + '", "' + second + '"]').or_else(-1) >= 0, shown)


def main() raises:
    test_offers_with_other_regions_are_not_equal()
    test_instances_compare_by_first_healthy_and_by_tag()
    test_a_request_prints_every_tag_and_every_ruleset_id()
    test_a_launch_record_prints_every_ruleset_id()
    print("test_model_edges: PASS")
