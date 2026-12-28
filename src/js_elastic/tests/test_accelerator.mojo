# =============================================================================
# test_accelerator.mojo: `Offer.fit` on the accelerator: offers built the one
# way an offer's accelerator is built (`accelerator_of`), against needs as a
# request states them.
#
# The port of crates/js-elastic/tests/accelerator.rs. `fit` raises its
# `Dimension`, so a helper turns it into the text of the dimension (`Ok` when
# the offer fits).
# =============================================================================

from std.testing import assert_equal

from js_elastic import Demand, Offer, PriceUnit
from js_types import (
    Accelerator,
    AcceleratorNeed,
    ExecMode,
    FormFactor,
    Interconnect,
    JobNetwork,
    Model,
    Resources,
    Vendor,
    accelerator_of,
)

comptime GIB: UInt64 = 1 << 30


def _model(name: String) raises -> Model:
    return Model.parse(name)


def _offer(accelerator: Optional[Accelerator]) -> Offer:
    """A Linux offer with ample CPU, memory and disk and these accelerators."""
    return Offer(
        id="gpu_8x",
        zone=Optional[String]("zone-a"),
        cpu_millis=UInt64(64_000),
        memory_bytes=UInt64(512) * GIB,
        disk_bytes=UInt64(1024) * GIB,
        accelerator=accelerator.copy(),
        os="linux",
        arch="x86_64",
        isa_level=None,
        exec=ExecMode.Container,
        price_cents_per_hour=Optional[UInt64](UInt64(100)),
        price_unit=PriceUnit.UsCents,
        available=True,
        purchase=None,
        quota=None,
        block=None,
    )


def _offer_of(
    spelling: String, count: UInt32, measured: Optional[UInt64]
) raises -> Offer:
    """An offer of `count` devices spelt `spelling`, with `measured` memory per device."""
    return _offer(
        Optional[Accelerator](accelerator_of(_model(spelling), count, measured))
    )


def _offer_count(spelling: String, count: UInt32) raises -> Offer:
    return _offer_of(spelling, count, Optional[UInt64]())


def _demand(need: Optional[AcceleratorNeed]) raises -> Demand:
    """A demand for one core and `need`, booking no GPU."""
    return Demand(
        resources=Resources.new(UInt64(1000), GIB, UInt64(0), None),
        disk_bytes=None,
        os=None,
        arch=None,
        isa_level=None,
        os_version=None,
        exec=None,
        accelerator=need.copy(),
        network=JobNetwork.None_,
        host_ports=List[UInt16](),
        layered_rootfs=False,
        vm_mounts=False,
        mount_providers=List[String](),
    )


def _asking(name: String, count: UInt32) raises -> Demand:
    """A need for `count` devices of the model `name`."""
    var need = AcceleratorNeed.default()
    need.model = Optional[Model](_model(name))
    need.count = count
    return _demand(Optional[AcceleratorNeed](need^))


def _memory_need(bytes: UInt64) raises -> Demand:
    var need = AcceleratorNeed.default()
    need.memory_per_device = Optional[UInt64](bytes)
    return _demand(Optional[AcceleratorNeed](need^))


def _count_need(count: UInt32) raises -> Demand:
    var need = AcceleratorNeed.default()
    need.count = count
    return _demand(Optional[AcceleratorNeed](need^))


def _fit(offer: Offer, demand: Demand) -> String:
    """The dimension `offer` fails for `demand`, or `Ok`."""
    try:
        offer.fit(demand)
    except miss:
        return String(miss)
    return "Ok"


def _nvidia() raises -> Vendor:
    return Vendor.parse("nvidia")


def _pcie(memory_gib: UInt64) raises -> Offer:
    """A PCIe A100 offer of 8 devices with `memory_gib` per device, built by
    hand as a provider states it when it gives the family and the facts
    without a variant spelling."""
    return _offer(
        Optional[Accelerator](
            Accelerator(
                vendor=_nvidia(),
                model=_model("nvidia-a100"),
                variant=Optional[Model](),
                count=UInt32(8),
                memory_per_device=Optional[UInt64](memory_gib * GIB),
                form_factor=Optional[FormFactor](FormFactor.Pcie),
                interconnect=Optional[Interconnect](),
            )
        )
    )


def _a100s() raises -> List[Offer]:
    """The three A100 offers: 80 GB SXM4 and 40 GB SXM4 by their agent
    spellings, and a 40 GB PCIe one."""
    var out = List[Offer]()
    out.append(_offer_count("nvidia-a100-sxm4-80gb", UInt32(8)))
    out.append(_offer_count("nvidia-a100-sxm4-40gb", UInt32(8)))
    out.append(_pcie(UInt64(40)))
    return out^


def test_a_family_request_matches_every_variant() raises:
    """Offers for the 80 GB SXM4, the 40 GB SXM4 and the 40 GB PCIe A100 all fit a request for the family `nvidia-a100`. Catches a fit that compares the spelling for equality or a table row without its family link."""
    var family = _asking("nvidia-a100", UInt32(8))
    var offers = _a100s()
    for i in range(len(offers)):
        assert_equal(_fit(offers[i], family), "Ok", String(i))


def test_a_full_spelling_matches_only_that_variant() raises:
    """A request for `nvidia-a100-sxm4-80gb` fits that offer, fails the 40 GB SXM4 and PCIe offers by memory, and fails a PCIe offer of 80 GB by form factor. Catches a full spelling widened to its family."""
    var full = _asking("nvidia-a100-sxm4-80gb", UInt32(8))
    var offers = _a100s()
    assert_equal(_fit(offers[0], full), "Ok")
    assert_equal(_fit(offers[1], full), "AcceleratorMemory")
    assert_equal(_fit(offers[2], full), "AcceleratorMemory")
    assert_equal(_fit(_pcie(UInt64(80)), full), "AcceleratorFormFactor")


def test_an_unknown_name_matches_only_an_identical_one() raises:
    """A request for `nvidia-gb300` fits an offer of the identical unknown name and fails `nvidia-a100` by model, and an unknown name never fits a known family nor one that starts like it. Catches unknown names dropped, rewritten or matched by prefix."""
    var gb300 = _asking("nvidia-gb300", UInt32(4))
    assert_equal(_fit(_offer_count("nvidia-gb300", UInt32(4)), gb300), "Ok")
    assert_equal(
        _fit(_offer_count("nvidia-a100-sxm4-80gb", UInt32(4)), gb300),
        "AcceleratorModel",
    )
    assert_equal(
        _fit(_offer_count("nvidia-gb300-x", UInt32(4)), gb300),
        "AcceleratorModel",
    )
    assert_equal(
        _fit(
            _offer_count("nvidia-a100x", UInt32(4)),
            _asking("nvidia-a100", UInt32(4)),
        ),
        "AcceleratorModel",
    )


def test_count_and_memory_are_at_least() raises:
    """Count and memory per device are at least at the exact boundary, and an offer whose memory is not known fails a request that fixes memory. Catches `==`, a reversed comparison or an off-by-one at the boundary."""
    var four = _asking("nvidia-gb300", UInt32(4))
    assert_equal(_fit(_offer_count("nvidia-gb300", UInt32(4)), four), "Ok")
    assert_equal(_fit(_offer_count("nvidia-gb300", UInt32(8)), four), "Ok")
    assert_equal(
        _fit(_offer_count("nvidia-gb300", UInt32(3)), four), "AcceleratorCount"
    )
    assert_equal(
        _fit(_offer_count("nvidia-gb300", UInt32(2)), four), "AcceleratorCount"
    )
    var eighty = _memory_need(UInt64(80) * GIB)
    var fits: List[UInt64] = [UInt64(80) * GIB, UInt64(141) * GIB]
    for i in range(len(fits)):
        assert_equal(
            _fit(
                _offer_of("nvidia-gb300", UInt32(1), Optional[UInt64](fits[i])),
                eighty,
            ),
            "Ok",
        )
    var short: List[UInt64] = [UInt64(40) * GIB, UInt64(80) * GIB - 1]
    for i in range(len(short)):
        assert_equal(
            _fit(
                _offer_of("nvidia-gb300", UInt32(1), Optional[UInt64](short[i])),
                eighty,
            ),
            "AcceleratorMemory",
        )
    assert_equal(
        _fit(_offer_count("nvidia-gb300", UInt32(1)), eighty),
        "AcceleratorMemory",
    )


def test_a_known_variant_is_compared_by_its_nominal_memory() raises:
    """An H100 80GB HBM3 whose devices measure 81559 MiB fits `memory >= 80 GiB` by its nominal memory, while an unknown name is held to the bytes measured. Catches a measured compare that refuses the named device or nominal memory invented for an unknown name."""
    var measured = Optional[UInt64](UInt64(81_559 << 20))
    var eighty = _memory_need(UInt64(80) * GIB)
    assert_equal(
        _fit(_offer_of("nvidia-h100-80gb-hbm3", UInt32(8), measured), eighty),
        "Ok",
    )
    assert_equal(
        _fit(_offer_of("nvidia-gb300", UInt32(8), measured), eighty),
        "AcceleratorMemory",
    )


def test_an_omitted_field_matches_anything() raises:
    """An omitted field matches anything: a count-only request fits any model, vendor and memory, a vendor-only request fits any NVIDIA model and fails an Apple offer, and a request with no accelerator fits a CPU-only and a GPU offer. Catches an omitted field read as must-be-absent or as a default value."""
    var count_only = _count_need(UInt32(2))
    var spellings: List[String] = [
        "nvidia-a100-sxm4-80gb",
        "nvidia-gb300",
        "apple-m",
        "amd-mi300x",
    ]
    for i in range(len(spellings)):
        assert_equal(
            _fit(_offer_count(spellings[i], UInt32(2)), count_only),
            "Ok",
            spellings[i],
        )
    var vendor_need = AcceleratorNeed.default()
    vendor_need.vendor = Optional[Vendor](_nvidia())
    var nvidia = _demand(Optional[AcceleratorNeed](vendor_need^))
    assert_equal(
        _fit(_offer_count("nvidia-h100-80gb-hbm3", UInt32(1)), nvidia), "Ok"
    )
    assert_equal(_fit(_offer_count("nvidia-gb300", UInt32(1)), nvidia), "Ok")
    assert_equal(
        _fit(_offer_count("apple-m", UInt32(1)), nvidia), "AcceleratorVendor"
    )
    var none = _demand(Optional[AcceleratorNeed]())
    assert_equal(_fit(_offer(Optional[Accelerator]()), none), "Ok")
    assert_equal(
        _fit(_offer_count("nvidia-a100-sxm4-80gb", UInt32(8)), none), "Ok"
    )


def test_a_count_only_need_is_judged_on_the_count() raises:
    """A count-only need is met by an offer with enough devices of any model and missed by count on one with fewer and on a CPU-only offer. Catches a fit that requires a model whenever a count is asked."""
    var count_only = _count_need(UInt32(4))
    assert_equal(
        _fit(_offer_count("nvidia-gb300", UInt32(4)), count_only), "Ok"
    )
    assert_equal(
        _fit(_offer_count("nvidia-gb300", UInt32(3)), count_only),
        "AcceleratorCount",
    )
    assert_equal(
        _fit(_offer(Optional[Accelerator]()), count_only), "AcceleratorCount"
    )


def _with(
    name: String, count: UInt32, memory: UInt64, form_factor: FormFactor
) raises -> Offer:
    return _offer(
        Optional[Accelerator](
            Accelerator(
                vendor=_nvidia(),
                model=_model(name),
                variant=Optional[Model](),
                count=count,
                memory_per_device=Optional[UInt64](memory),
                form_factor=Optional[FormFactor](form_factor),
                interconnect=Optional[Interconnect](),
            )
        )
    )


def test_fit_checks_model_then_count_then_memory_then_form_factor() raises:
    """An offer wrong in model, count, memory and form factor fails by model, then by count, then by memory, then by form factor, and a vendor miss comes before them all. Catches a changed order, which is reported to clients."""
    var need = AcceleratorNeed(
        vendor=Optional[Vendor](),
        model=Optional[Model](_model("nvidia-a100")),
        count=UInt32(8),
        memory_per_device=Optional[UInt64](UInt64(80) * GIB),
        interconnect=Optional[Interconnect](),
        form_factor=Optional[FormFactor](FormFactor.Sxm),
    )
    var want = _demand(Optional[AcceleratorNeed](need.copy()))
    var forty = UInt64(40) * GIB
    var eighty = UInt64(80) * GIB
    assert_equal(
        _fit(_with("nvidia-h100", UInt32(1), forty, FormFactor.Pcie), want),
        "AcceleratorModel",
    )
    assert_equal(
        _fit(_with("nvidia-a100", UInt32(1), forty, FormFactor.Pcie), want),
        "AcceleratorCount",
    )
    assert_equal(
        _fit(_with("nvidia-a100", UInt32(8), forty, FormFactor.Pcie), want),
        "AcceleratorMemory",
    )
    assert_equal(
        _fit(_with("nvidia-a100", UInt32(8), eighty, FormFactor.Pcie), want),
        "AcceleratorFormFactor",
    )
    assert_equal(
        _fit(_with("nvidia-a100", UInt32(8), eighty, FormFactor.Sxm), want),
        "Ok",
    )
    var by_vendor_need = need.copy()
    by_vendor_need.vendor = Optional[Vendor](Vendor.parse("amd"))
    var by_vendor = _demand(Optional[AcceleratorNeed](by_vendor_need^))
    assert_equal(
        _fit(_with("nvidia-h100", UInt32(1), forty, FormFactor.Pcie), by_vendor),
        "AcceleratorVendor",
    )


def test_the_booked_gpus_are_held_to_the_offers_count() raises:
    """More GPUs booked than the offer has fails by count even when the need asks for fewer, and a booked class that is not a model name fits no offer, by model. Catches a fit that books more devices than the machine has."""
    var booked = _asking("nvidia-gb300", UInt32(1))
    booked.resources = Resources.new(
        UInt64(1000), GIB, UInt64(8), Optional[String]("nvidia-gb300")
    )
    assert_equal(_fit(_offer_count("nvidia-gb300", UInt32(8)), booked), "Ok")
    assert_equal(
        _fit(_offer_count("nvidia-gb300", UInt32(4)), booked),
        "AcceleratorCount",
    )
    var odd = _demand(Optional[AcceleratorNeed]())
    odd.resources = Resources.new(
        UInt64(1000), GIB, UInt64(1), Optional[String]("A100_X")
    )
    assert_equal(
        _fit(_offer_count("nvidia-gb300", UInt32(8)), odd), "AcceleratorModel"
    )


def _linked(
    kind: Optional[String], size: UInt32, form_factor: FormFactor
) raises -> Offer:
    var link = Optional[Interconnect]()
    if kind:
        link = Optional[Interconnect](Interconnect.new(kind.value(), size))
    return _offer(
        Optional[Accelerator](
            Accelerator(
                vendor=_nvidia(),
                model=_model("nvidia-gb300"),
                variant=Optional[Model](),
                count=UInt32(72),
                memory_per_device=Optional[UInt64](),
                form_factor=Optional[FormFactor](form_factor),
                interconnect=link^,
            )
        )
    )


def test_an_interconnect_is_at_least_and_named_before_the_form_factor() raises:
    """The same interconnect kind with a domain of the size asked or larger fits, a smaller domain, none and another kind fail by interconnect, and a miss in both interconnect and form factor is named by interconnect. Catches an interconnect miss mapped to another dimension or form factor checked first."""
    var need = AcceleratorNeed.default()
    need.interconnect = Optional[Interconnect](
        Interconnect.new("nvlink-domain", UInt32(72))
    )
    need.form_factor = Optional[FormFactor](FormFactor.Sxm)
    var want = _demand(Optional[AcceleratorNeed](need^))
    var nvlink = Optional[String]("nvlink-domain")
    assert_equal(_fit(_linked(nvlink, UInt32(72), FormFactor.Sxm), want), "Ok")
    assert_equal(_fit(_linked(nvlink, UInt32(144), FormFactor.Sxm), want), "Ok")
    assert_equal(
        _fit(_linked(nvlink, UInt32(71), FormFactor.Sxm), want),
        "AcceleratorInterconnect",
    )
    assert_equal(
        _fit(_linked(Optional[String](), UInt32(0), FormFactor.Sxm), want),
        "AcceleratorInterconnect",
    )
    assert_equal(
        _fit(
            _linked(Optional[String]("infiniband"), UInt32(72), FormFactor.Sxm),
            want,
        ),
        "AcceleratorInterconnect",
    )
    assert_equal(
        _fit(_linked(nvlink, UInt32(8), FormFactor.Pcie), want),
        "AcceleratorInterconnect",
    )
    assert_equal(
        _fit(_linked(nvlink, UInt32(72), FormFactor.Pcie), want),
        "AcceleratorFormFactor",
    )


def main() raises:
    test_a_family_request_matches_every_variant()
    test_a_full_spelling_matches_only_that_variant()
    test_an_unknown_name_matches_only_an_identical_one()
    test_count_and_memory_are_at_least()
    test_a_known_variant_is_compared_by_its_nominal_memory()
    test_an_omitted_field_matches_anything()
    test_a_count_only_need_is_judged_on_the_count()
    test_fit_checks_model_then_count_then_memory_then_form_factor()
    test_the_booked_gpus_are_held_to_the_offers_count()
    test_an_interconnect_is_at_least_and_named_before_the_form_factor()
    print("test_accelerator: PASS")
