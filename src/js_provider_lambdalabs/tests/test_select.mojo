# =============================================================================
# test_select.mojo: the instance types as offers, and the choice among offers.
#
# The port of the six tests of crates/js-provider-lambdalabs/src/
# select_tests.rs, with the cases the Rust integration tests run through the
# provider on the pure functions: `row_faults`, `offers` (one offer per type
# and region with capacity, sorted by region, limited by `only`), `candidates`
# (the order to try them in) and `arch_name`. The Rust `offers` logs the
# faults of the allow list; here it returns them in `Offered.faults` and the
# provider logs them. `Offered` has `offers: List[Offer]` and
# `faults: List[String]`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Demand, Offer, PriceUnit, Purchase
from js_types import (
    Arch,
    ExecMode,
    FormFactor,
    JobNetwork,
    NVIDIA_A10,
    NVIDIA_A100,
    Resources,
)

from js_provider_lambdalabs import Architecture, InstanceTypeOffer, Region
from js_provider_lambdalabs.options import OptionTable
from js_provider_lambdalabs.select import (
    OS,
    arch_name,
    candidates,
    capabilities,
    offers,
    row_faults,
)

comptime _GIB: UInt64 = 1 << 30


def _kind(name: String, gpus: Int, regions: List[String], price: UInt64 = 50) -> InstanceTypeOffer:
    var found = List[Region]()
    for region in regions:
        found.append(Region(region, ""))
    return InstanceTypeOffer(
        name=name,
        description="",
        gpu_description="",
        price_cents_per_hour=price,
        vcpus=8,
        memory_gib=64,
        storage_gib=100,
        gpus=gpus,
        architecture=Architecture.X86_64(),
        regions=found^,
    )


def _allow(names: List[String]) raises -> OptionTable:
    var text = String("")
    for name in names:
        text += '[[option]]\ninstance_type = "' + name + '"\n'
    return OptionTable.parse(text)


def _anything() -> Demand:
    return Demand(
        resources=Resources.default(),
        disk_bytes=None,
        os=None,
        arch=None,
        isa_level=None,
        os_version=None,
        exec=None,
        accelerator=None,
        network=JobNetwork.None_,
        host_ports=List[UInt16](),
        layered_rootfs=False,
        vm_mounts=False,
        mount_providers=List[String](),
    )


def _ids(found: List[Offer]) -> List[String]:
    var out = List[String]()
    for offer in found:
        out.append(offer.id)
    return out^


def _same(a: List[String], b: List[String]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _no_limit() -> Optional[List[String]]:
    return None


def test_an_unavailable_offer_is_never_chosen() raises:
    """An offer the catalog marks unavailable is never chosen though it fits,
    and the same offer is chosen when it is available: the choice reads
    availability and the fit separately."""
    var table = _allow(["gpu_1x_a10"])
    var all = offers(table, [_kind("gpu_1x_a10", 1, ["r1", "r2"])], _no_limit()).offers.copy()
    assert_equal(len(candidates(all, _anything())), 2)
    all[0].available = False
    var chosen = candidates(all, _anything())
    assert_equal(len(chosen), 1)
    assert_equal(chosen[0].zone.value(), "r2")


def test_an_unpriced_offer_is_never_chosen_ahead_of_a_priced_one() raises:
    """An offer with no price comes after a priced one, though its id and
    zone sort first and a missing price would read as the smallest."""
    var table = _allow(["gpu_1x_a10", "gpu_1x_a100"])
    var all = offers(
        table,
        [_kind("gpu_1x_a10", 1, ["r1"]), _kind("gpu_1x_a100", 1, ["r1"])],
        _no_limit(),
    ).offers.copy()
    all[0].price_cents_per_hour = None
    var chosen = candidates(all, _anything())
    assert_true(_same(_ids(chosen), ["gpu_1x_a100", "gpu_1x_a10"]), String(len(chosen)))


def test_gpu_facts_come_from_code_not_rows() raises:
    """An offer's accelerator is the catalog table's for its type (the A10
    family, one device, 24 GiB, PCIe), whatever Lambda's free-text GPU
    description says: the same offer comes of a description that names the A10
    and of one that is nonsense."""
    var table = _allow(["gpu_1x_a10"])
    var api = _kind("gpu_1x_a10", 1, ["r1"])
    api.gpu_description = "A10 (24 GB PCIe)"
    var first = offers(table, [api.copy()], _no_limit()).offers.copy()
    var accelerator = first[0].accelerator.value().copy()
    assert_equal(accelerator.model.as_str(), String(NVIDIA_A10))
    assert_equal(accelerator.count, 1)
    assert_equal(accelerator.memory_per_device.value(), 24 * _GIB)
    assert_true(accelerator.form_factor.value() == FormFactor.Pcie)
    api.gpu_description = "Quantum Banana 9000 (3 TB)"
    api.description = "nonsense"
    var second = offers(table, [api.copy()], _no_limit()).offers.copy()
    assert_equal(len(second), 1)
    assert_true(first[0] == second[0])


def test_a_type_not_in_the_catalog_is_skipped() raises:
    """A type on the allow list is skipped, and the others still offered, when
    Lambda offers it and the catalog table does not know it, when the table
    knows it and Lambda does not offer it, and when Lambda's GPU count for it
    is not the table's; each is named in the row faults with its reason, and a
    list with no fault has none."""
    var table = _allow(["gpu_1x_rtx6000", "gpu_1x_a10", "gpu_8x_a100", "gpu_4x_a100"])
    var api: List[InstanceTypeOffer] = [
        _kind("gpu_1x_rtx6000", 1, ["r1"]),
        _kind("gpu_1x_a10", 1, ["r1"]),
        _kind("gpu_4x_a100", 2, ["r1"]),
    ]
    var found = offers(table, api, _no_limit())
    assert_true(_same(_ids(found.offers), ["gpu_1x_a10"]))
    var expected: List[String] = [
        "gpu_1x_rtx6000 is not in the catalog table",
        "gpu_8x_a100 is not offered",
        "gpu_4x_a100 has 2 gpus in the catalog, not 4",
    ]
    assert_true(_same(row_faults(table, api), expected))
    assert_true(_same(found.faults, expected))
    assert_equal(len(row_faults(_allow(["gpu_1x_a10"]), api)), 0)


def test_a_known_type_not_on_the_allow_list_is_not_offered() raises:
    """A type the catalog table knows and Lambda offers is not offered when
    the allow list does not name it, and is once the list does."""
    var api: List[InstanceTypeOffer] = [_kind("gpu_1x_a10", 1, ["r1"]), _kind("gpu_8x_h100_sxm5", 8, ["r1"])]
    var listed = offers(_allow(["gpu_1x_a10"]), api, _no_limit())
    assert_true(_same(_ids(listed.offers), ["gpu_1x_a10"]))
    var both = offers(_allow(["gpu_1x_a10", "gpu_8x_h100_sxm5"]), api, _no_limit())
    assert_true(_same(_ids(both.offers), ["gpu_1x_a10", "gpu_8x_h100_sxm5"]))


def test_the_capabilities_name_the_models_of_the_listed_types() raises:
    """The capabilities name the canonical model of each listed type the
    catalog table knows, once per model, and leave out a listed type the table
    does not know and a type the table knows that is not listed; they say
    linux, both documented architectures, whole hosts and host ports; an empty
    table names no model."""
    var caps = capabilities(_allow(["gpu_1x_a100", "gpu_8x_a100", "gpu_1x_rtx6000"]))
    var models = caps.accelerators()
    assert_equal(len(models), 1)
    assert_equal(models[0].as_str(), String(NVIDIA_A100))
    assert_equal(len(capabilities(OptionTable.empty()).accelerators()), 0)
    assert_true(_same(caps.os(), ["linux"]))
    assert_true(_same(caps.arch(), ["arm64", "x86_64"]))
    assert_true(caps.whole_host)
    assert_true(caps.host_ports)
    assert_equal(String(OS), "linux")


def test_row_faults_names_a_type_not_offered_one_not_in_the_table_and_one_with_another_gpu_count() raises:
    """Each of the three faults on its own, with the sentence of the Rust
    crate; a type that is offered, known and of the table's count has none."""
    var table = _allow(["gpu_1x_a10"])
    var absent = row_faults(table, List[InstanceTypeOffer]())
    assert_true(_same(absent, ["gpu_1x_a10 is not offered"]))
    var unknown = row_faults(_allow(["gpu_1x_rtx6000"]), [_kind("gpu_1x_rtx6000", 1, ["r1"])])
    assert_true(_same(unknown, ["gpu_1x_rtx6000 is not in the catalog table"]))
    var count = row_faults(table, [_kind("gpu_1x_a10", 4, ["r1"])])
    assert_true(_same(count, ["gpu_1x_a10 has 4 gpus in the catalog, not 1"]))
    assert_equal(len(row_faults(table, [_kind("gpu_1x_a10", 1, ["r1"])])), 0)


def test_offers_are_sorted_by_region_with_one_per_region_with_capacity() raises:
    """A type with capacity in `r2`, `r1` and `r1` again gives two offers,
    `r1` then `r2`, with the sizes of the type (8 vCPUs, 64 GiB of memory,
    100 GiB of disk), Linux, x86_64, a container host, the price in US cents,
    on-demand and available; a type with no region with capacity gives none."""
    var table = _allow(["gpu_1x_a10", "gpu_1x_a100"])
    var found = offers(
        table,
        [_kind("gpu_1x_a10", 1, ["r2", "r1", "r1"], 75), _kind("gpu_1x_a100", 1, List[String]())],
        _no_limit(),
    ).offers.copy()
    assert_equal(len(found), 2)
    assert_equal(found[0].zone.value(), "r1")
    assert_equal(found[1].zone.value(), "r2")
    var one = found[0].copy()
    assert_equal(one.id, "gpu_1x_a10")
    assert_equal(one.cpu_millis, 8000)
    assert_equal(one.memory_bytes, 64 * _GIB)
    assert_equal(one.disk_bytes, 100 * _GIB)
    assert_equal(one.os, "linux")
    assert_equal(one.arch, "x86_64")
    assert_false(Bool(one.isa_level))
    assert_true(one.exec == ExecMode.Container)
    assert_equal(one.price_cents_per_hour.value(), 75)
    assert_true(one.price_unit == PriceUnit.UsCents)
    assert_true(one.available)
    assert_true(one.purchase.value() == Purchase.OnDemand())
    assert_false(Bool(one.quota))
    assert_false(Bool(one.block))


def test_only_limits_the_regions_offered() raises:
    """With `only` naming `r2` just that region is offered; naming a region
    no type has gives no offer; naming none (an empty list) gives none."""
    var table = _allow(["gpu_1x_a10"])
    var api: List[InstanceTypeOffer] = [_kind("gpu_1x_a10", 1, ["r1", "r2"])]
    var only_r2 = offers(table, api, Optional[List[String]](["r2"]))
    assert_equal(len(only_r2.offers), 1)
    assert_equal(only_r2.offers[0].zone.value(), "r2")
    assert_equal(len(offers(table, api, Optional[List[String]](["r9"])).offers), 0)
    assert_equal(len(offers(table, api, Optional[List[String]](List[String]())).offers), 0)
    assert_equal(len(offers(table, api, _no_limit()).offers), 2)


def test_candidates_are_ordered_cheapest_first_then_gpus_then_id_then_zone() raises:
    """The price orders first, then the number of GPUs, then the id, then the
    zone; an offer that does not fit the demand is left out."""
    var table = _allow(["gpu_1x_a10", "gpu_1x_a100", "gpu_2x_a100", "gpu_1x_h100_pcie"])
    var all = offers(
        table,
        [
            _kind("gpu_2x_a100", 2, ["r1"], 50),
            _kind("gpu_1x_a100", 1, ["r1", "r2"], 50),
            _kind("gpu_1x_a10", 1, ["r1"], 50),
            _kind("gpu_1x_h100_pcie", 1, ["r1"], 10),
        ],
        _no_limit(),
    ).offers.copy()
    var chosen = candidates(all, _anything())
    assert_equal(len(chosen), 5)
    assert_equal(chosen[0].id, "gpu_1x_h100_pcie")
    assert_equal(chosen[1].id, "gpu_1x_a10")
    assert_equal(chosen[2].id, "gpu_1x_a100")
    assert_equal(chosen[2].zone.value(), "r1")
    assert_equal(chosen[3].id, "gpu_1x_a100")
    assert_equal(chosen[3].zone.value(), "r2")
    assert_equal(chosen[4].id, "gpu_2x_a100")
    var demand = _anything()
    demand.os = Optional[String]("macos")
    assert_equal(len(candidates(all, demand)), 0)


def test_arch_name_spells_the_documented_architectures_and_normalises_the_others() raises:
    """`x86_64` and `arm64` as the one spelling, `aarch64` read as `arm64`,
    and a text no release knows kept as the catalog spells it."""
    assert_equal(arch_name(Architecture.X86_64()), String(Arch.X86_64.name()))
    assert_equal(arch_name(Architecture.X86_64()), "x86_64")
    assert_equal(arch_name(Architecture.Arm64()), "arm64")
    assert_equal(arch_name(Architecture.Other("aarch64")), "arm64")
    assert_equal(arch_name(Architecture.Other("riscv64")), "riscv64")


def main() raises:
    test_an_unavailable_offer_is_never_chosen()
    test_an_unpriced_offer_is_never_chosen_ahead_of_a_priced_one()
    test_gpu_facts_come_from_code_not_rows()
    test_a_type_not_in_the_catalog_is_skipped()
    test_a_known_type_not_on_the_allow_list_is_not_offered()
    test_the_capabilities_name_the_models_of_the_listed_types()
    test_row_faults_names_a_type_not_offered_one_not_in_the_table_and_one_with_another_gpu_count()
    test_offers_are_sorted_by_region_with_one_per_region_with_capacity()
    test_only_limits_the_regions_offered()
    test_candidates_are_ordered_cheapest_first_then_gpus_then_id_then_zone()
    test_arch_name_spells_the_documented_architectures_and_normalises_the_others()
    print("test_select: PASS")
