# =============================================================================
# test_provider_catalog.mojo: the choice of where to launch and the catalog of
# the provider over the in-memory account.
#
# The port of the second half of crates/js-provider-lambdalabs/tests/offline/
# release.rs (candidates_come_cheapest_first_then_fewest_gpus_then_name_then_
# region ... the_provider_is_usable_through_the_trait_object). The catalog of
# the provider makes its API call when it is awaited, so the Rust helper that
# awaited it on a runtime is `block_on(provider.catalog(), CancellationToken.
# never())`. The Rust trait object is a generic function over
# `CapacityProvider`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from async_api.token import CancellationToken

from js_elastic import (
    CapacityProvider,
    Demand,
    HostStatus,
    ProviderError,
    Purchase,
    Released,
    block_on,
)
from js_types import AcceleratorNeed, JobNetwork, Model, Resources

from js_provider_lambdalabs import ApiError, Architecture, Call, InstanceTypeOffer, Region
from js_provider_lambdalabs.provider import PAYLOAD_LIMIT
from js_provider_lambdalabs.rig import (
    H100,
    INTERVAL_MS,
    Rig,
    ask,
    candidate,
    h100,
    live,
    offer,
    rig,
    rig_with,
)

comptime _GIB: UInt64 = 1 << 30
comptime _MS: UInt64 = 1_000_000

def _ties() -> String:
    """Four types of the one model of the rig, the H100: two of one GPU, one of
    two and one of eight."""
    return String(
        '[[option]]\ninstance_type = "gpu_1x_h100_pcie"\n\n'
    ) + String('[[option]]\ninstance_type = "gpu_1x_h100_sxm5"\n\n') + String(
        '[[option]]\ninstance_type = "gpu_2x_h100_sxm5"\n\n'
    ) + String('[[option]]\ninstance_type = "gpu_8x_h100_sxm5"\n')


def _booked(gpu_class: String, gpus: UInt64) raises -> Optional[AcceleratorNeed]:
    """The need a request that books `gpus` GPUs of `gpu_class` states."""
    var need = AcceleratorNeed.default()
    need.model = Optional[Model](Model.parse(gpu_class))
    need.count = UInt32(gpus)
    return Optional[AcceleratorNeed](need^)


def _demand(resources: Resources, accelerator: Optional[AcceleratorNeed]) -> Demand:
    return Demand(
        resources=resources.copy(),
        disk_bytes=None,
        os=None,
        arch=Optional[String]("x86_64"),
        isa_level=None,
        os_version=None,
        exec=None,
        accelerator=accelerator.copy(),
        network=JobNetwork.None_,
        host_ports=List[UInt16](),
        layered_rootfs=False,
        vm_mounts=False,
        mount_providers=List[String](),
    )


def _request(gpus: UInt64) raises -> Demand:
    """What the first-launch runner and the pools ask for: x86_64, this many
    GPUs of the rig's class."""
    return _demand(Resources.new(4000, UInt64(16) * _GIB, gpus, Optional[String](H100)), _booked(H100, gpus))


def _places(r: Rig, wanted: Demand) raises -> List[String]:
    """What the provider would try, in order, as `<type> <region>`."""
    var out = List[String]()
    for candidate_offer in r.provider.launch_options(wanted):
        out.append(candidate_offer.id + " " + candidate_offer.zone.value())
    return out^


def _same(found: List[String], want: List[String]) -> Bool:
    if len(found) != len(want):
        return False
    for i in range(len(want)):
        if found[i] != want[i]:
            return False
    return True


def _one(r: Rig, kind: InstanceTypeOffer) raises:
    var types = List[InstanceTypeOffer]()
    types.append(kind.copy())
    r.fake.set_offers(types^)


def test_candidates_come_cheapest_first_then_fewest_gpus_then_name_then_region() raises:
    """The candidates for one GPU are the cheapest first (one type in two
    regions, then the 8-GPU type); two GPUs leave the big type only; nine leave
    none; at one price, fewer GPUs come first."""
    var r = rig(live(5))
    var one: List[String] = ["gpu_1x_h100_sxm5 region-a", "gpu_1x_h100_sxm5 region-b", "gpu_8x_h100_sxm5 region-a"]
    assert_true(_same(_places(r, _request(1)), one))
    var two: List[String] = ["gpu_8x_h100_sxm5 region-a"]
    assert_true(_same(_places(r, _request(2)), two))
    assert_equal(len(_places(r, _request(9))), 0)
    var tied = List[InstanceTypeOffer]()
    tied.append(offer("gpu_8x_h100_sxm5", 100, 8, Architecture.X86_64(), ["region-a"]))
    tied.append(offer("gpu_1x_h100_sxm5", 100, 1, Architecture.X86_64(), ["region-a"]))
    r.fake.set_offers(tied^)
    var order: List[String] = ["gpu_1x_h100_sxm5 region-a", "gpu_8x_h100_sxm5 region-a"]
    assert_true(_same(_places(r, _request(1)), order))


def test_the_choice_is_the_same_whatever_order_the_api_lists_in() raises:
    """Four types of one model, two at one price and one cheaper, listed in
    every rotation and the reverse of every rotation, give one order: the
    cheapest, then fewer GPUs, then name, then region, a region listed twice
    once."""
    var r = rig_with(live(5), _ties())
    var listed = List[InstanceTypeOffer]()
    listed.append(offer("gpu_1x_h100_sxm5", 80, 1, Architecture.X86_64(), ["r2", "r1", "r1"]))
    listed.append(offer("gpu_8x_h100_sxm5", 80, 8, Architecture.X86_64(), ["r1"]))
    listed.append(offer("gpu_1x_h100_pcie", 80, 1, Architecture.X86_64(), ["r1"]))
    listed.append(offer("gpu_2x_h100_sxm5", 70, 2, Architecture.X86_64(), ["r9"]))
    var want: List[String] = [
        "gpu_2x_h100_sxm5 r9",
        "gpu_1x_h100_pcie r1",
        "gpu_1x_h100_sxm5 r1",
        "gpu_1x_h100_sxm5 r2",
        "gpu_8x_h100_sxm5 r1",
    ]
    for _ in range(len(listed)):
        var rotated = List[InstanceTypeOffer]()
        for i in range(1, len(listed)):
            rotated.append(listed[i].copy())
        rotated.append(listed[0].copy())
        listed = rotated^
        r.fake.set_offers(listed.copy())
        assert_true(_same(_places(r, _request(1)), want))
        var reversed = List[InstanceTypeOffer]()
        for i in range(len(listed)):
            reversed.append(listed[len(listed) - 1 - i].copy())
        listed = reversed^
        r.fake.set_offers(listed.copy())
        assert_true(_same(_places(r, _request(1)), want))


def test_a_type_that_does_not_fit_or_has_no_capacity_is_left_out() raises:
    """A type left out of the choice: an arm64 one (not released for), one of an
    architecture nobody knows, one with no region with capacity, one whose GPU
    count the API gives differently from the catalog table, and one that is not
    on the allow list."""
    var r = rig(live(5))
    var arm = offer("gpu_1x_h100_sxm5", 10, 1, Architecture.Arm64(), ["region-a"])
    _one(r, arm)
    assert_equal(len(_places(r, _request(1))), 0)
    arm.architecture = Architecture.Other("riscv")
    _one(r, arm)
    assert_equal(len(_places(r, _request(1))), 0)
    arm.architecture = Architecture.X86_64()
    arm.regions = List[Region]()
    _one(r, arm)
    assert_equal(len(_places(r, _request(1))), 0)
    _one(r, offer("gpu_1x_h100_sxm5", 10, 2, Architecture.X86_64(), ["region-a"]))
    assert_equal(len(_places(r, _request(1))), 0)
    _one(r, offer("gpu_9x_unlisted", 10, 1, Architecture.X86_64(), ["region-a"]))
    assert_equal(len(_places(r, _request(1))), 0)


def _sized(cpu_millis: UInt64, memory_bytes: UInt64) raises -> Demand:
    return _demand(Resources.new(cpu_millis, memory_bytes, 1, Optional[String](H100)), _booked(H100, 1))


def _lacks_small(r: Rig, wanted: Demand) raises -> Bool:
    for place in _places(r, wanted):
        if place.startswith("gpu_1x_h100_sxm5"):
            return False
    return True


def test_cpu_memory_and_class_must_fit() raises:
    """The rig's 1-GPU type has 8 vCPUs and 64 GiB: a request for exactly that
    fits, one for a millicore more CPU or a byte more memory leaves the type
    out, and a request for another GPU class gets nothing."""
    var r = rig(live(5))
    assert_true(len(_places(r, _sized(8000, 64 * _GIB))) > 0)
    assert_true(_lacks_small(r, _sized(8001, 64 * _GIB)))
    assert_true(_lacks_small(r, _sized(8000, 64 * _GIB + 1)))
    var other = _demand(
        Resources.new(4000, UInt64(16) * _GIB, 1, Optional[String]("nvidia-other")), _booked("nvidia-other", 1)
    )
    assert_equal(len(_places(r, other)), 0)


def test_a_failed_read_of_the_types_is_an_error_and_not_an_empty_choice() raises:
    """When the types call fails the choice raises the API's error; it is not
    an empty list."""
    var r = rig(live(5))
    r.fake.fail_next(Call.InstanceTypes, ApiError.Transport("down"))
    var failed = False
    try:
        _ = r.provider.launch_options(_request(1))
    except:
        failed = True
    assert_true(failed)


def test_the_catalog_has_one_offer_per_region_with_capacity_and_the_facts_of_the_type() raises:
    """The catalog holds one offer per type and region with capacity, in type
    then region order; the first is the rig's candidate (8 vCPUs, 64 GiB, 100
    GiB of storage, one GPU, 75 cents an hour); the 8-GPU offer is eight H100
    SXM5 on one NVLink fabric at 1200 cents."""
    var r = rig(live(5))
    var found = block_on(r.provider.catalog(), CancellationToken.never())
    assert_equal(len(found), 3)
    assert_equal(found[0].id, "gpu_1x_h100_sxm5")
    assert_equal(found[0].zone.value(), "region-a")
    assert_equal(found[1].id, "gpu_1x_h100_sxm5")
    assert_equal(found[1].zone.value(), "region-b")
    assert_equal(found[2].id, "gpu_8x_h100_sxm5")
    assert_equal(found[2].zone.value(), "region-a")
    assert_true(found[0] == candidate("region-a"))
    assert_true(found[2].accelerator.value() == h100(8))
    assert_equal(found[2].price_cents_per_hour.value(), 1200)


def test_lambda_offers_still_state_on_demand_and_no_quota() raises:
    """Every offer of the catalog states that it is bought on demand, has no
    quota (Lambda reports none) and no reserved block."""
    var r = rig(live(5))
    var found = block_on(r.provider.catalog(), CancellationToken.never())
    assert_equal(len(found), 3)
    for each in found:
        assert_true(each.purchase.value() == Purchase.OnDemand(), each.id)
        assert_false(Bool(each.quota), each.id)
        assert_false(Bool(each.block), each.id)


def _arch_case(architecture: Architecture, name: String) raises:
    var r = rig(live(5))
    _one(r, offer("gpu_1x_h100_sxm5", 10, 1, architecture.copy(), ["region-a"]))
    var found = block_on(r.provider.catalog(), CancellationToken.never())
    assert_equal(len(found), 1)
    assert_equal(found[0].arch, name)
    assert_equal(found[0].os, "linux")
    # Whatever architecture the catalog carried, the capabilities cover its offer.
    assert_true(r.provider.capabilities().covers(found[0]), name)


def test_the_catalog_carries_every_architecture_and_leaves_the_choice_to_the_demand() raises:
    """The catalog spells x86_64 as `x86_64`, arm64 and `aarch64` as `arm64`,
    and one it does not know as it was given, always on Linux, and the provider's
    capabilities cover each of those offers."""
    _arch_case(Architecture.X86_64(), "x86_64")
    _arch_case(Architecture.Arm64(), "arm64")
    _arch_case(Architecture.Other("aarch64"), "arm64")
    _arch_case(Architecture.Other("riscv"), "riscv")


def test_a_catalog_that_cannot_be_read_is_an_error_and_not_an_empty_catalog() raises:
    """A failed types call makes the catalog a `ProviderError` carrying the
    API's words, never an empty list."""
    var r = rig(live(5))
    var down = ApiError.Transport("down")
    r.fake.fail_next(Call.InstanceTypes, down.copy())
    var failed = Optional[ProviderError]()
    try:
        _ = block_on(r.provider.catalog(), CancellationToken.never())
    except e:
        failed = Optional[ProviderError](e^)
    assert_true(failed.value() == ProviderError(String(down)))


def test_the_provider_prepares_the_host_and_names_its_payload_limit() raises:
    """A machine whose disk holds the image and the reserve gets the nine
    boot steps of the host preparation, and the payload limit is the
    package's."""
    var r = rig(live(5))
    var roomy = candidate("region-a")
    roomy.disk_bytes = UInt64(512) * _GIB
    assert_equal(len(r.provider.host_prep(roomy)), 9)
    assert_equal(r.provider.payload_limit(), PAYLOAD_LIMIT)


def _through_the_trait[P: CapacityProvider](provider: P) raises:
    var held = provider.list()
    assert_equal(len(held), 1)
    assert_equal(provider.release(held[0].id.copy()), Released.Terminating(HostStatus.Terminating()))


def test_the_provider_is_usable_through_the_capacity_provider_trait() raises:
    """A function generic over `CapacityProvider` lists the one machine the
    provider launched and releases it, with the answer the provider gives."""
    var r = rig(live(5))
    _ = r.provider.acquire(ask("a"))
    r.clock.advance_ns(INTERVAL_MS * _MS)
    _through_the_trait(r.provider.copy())


def main() raises:
    test_candidates_come_cheapest_first_then_fewest_gpus_then_name_then_region()
    test_the_choice_is_the_same_whatever_order_the_api_lists_in()
    test_a_type_that_does_not_fit_or_has_no_capacity_is_left_out()
    test_cpu_memory_and_class_must_fit()
    test_a_failed_read_of_the_types_is_an_error_and_not_an_empty_choice()
    test_the_catalog_has_one_offer_per_region_with_capacity_and_the_facts_of_the_type()
    test_lambda_offers_still_state_on_demand_and_no_quota()
    test_the_catalog_carries_every_architecture_and_leaves_the_choice_to_the_demand()
    test_a_catalog_that_cannot_be_read_is_an_error_and_not_an_empty_catalog()
    test_the_provider_prepares_the_host_and_names_its_payload_limit()
    test_the_provider_is_usable_through_the_capacity_provider_trait()
    print("test_provider_catalog: PASS")
