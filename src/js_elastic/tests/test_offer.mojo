# =============================================================================
# test_offer.mojo: what one launchable thing would give (`Offer`), whether it
# fits a job (`Offer.fit`, `Dimension`), and the purchase, quota and block
# facts an offer carries.
#
# The port of the tests of crates/js-elastic/src/offer.rs, with the tests that
# run every function and branch of offer.mojo: each `Dimension` of `fit` in
# its order, `Dimension.of_miss` for every `AcceleratorMiss`, and the
# `write_to` text of every type. `fit` raises its `Dimension`, so a helper
# turns it into the text of the dimension (`Ok` when the offer fits).
# =============================================================================

from std.testing import (
    assert_equal,
    assert_false,
    assert_not_equal,
    assert_true,
)

from js_elastic import (
    BlockTerms,
    Demand,
    Dimension,
    Offer,
    Purchase,
    PriceUnit,
    Quota,
    QuotaLimit,
)
from js_types import (
    Accelerator,
    AcceleratorMiss,
    AcceleratorNeed,
    Arch,
    ExecMode,
    FormFactor,
    Interconnect,
    IsaLevel,
    JobNetwork,
    Model,
    Os,
    Resources,
    Vendor,
    accelerator_of,
)

comptime GIB: UInt64 = 1 << 30


def _accelerators(name: String, count: UInt32) raises -> Optional[Accelerator]:
    """`count` accelerators of the model `name`, as an offer states them."""
    return Optional[Accelerator](
        accelerator_of(Model.parse(name), count, Optional[UInt64]())
    )


def _need(name: String, count: UInt32) raises -> Optional[AcceleratorNeed]:
    """A need for `count` accelerators of the model `name`."""
    var need = AcceleratorNeed.default()
    need.model = Optional[Model](Model.parse(name))
    need.count = count
    return Optional[AcceleratorNeed](need^)


def _offer() raises -> Offer:
    return Offer(
        id="gpu_1x_sample",
        zone=Optional[String]("zone-a"),
        cpu_millis=UInt64(8000),
        memory_bytes=UInt64(64) * GIB,
        disk_bytes=UInt64(512) * GIB,
        accelerator=_accelerators("nvidia-sample", UInt32(2)),
        os="linux",
        arch="x86_64",
        isa_level=None,
        exec=ExecMode.Container,
        price_cents_per_hour=Optional[UInt64](UInt64(75)),
        price_unit=PriceUnit.UsCents,
        available=True,
        purchase=None,
        quota=None,
        block=None,
    )


def _demand_of(
    resources: Resources, need: Optional[AcceleratorNeed]
) -> Demand:
    return Demand(
        resources=resources.copy(),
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


def _demand() raises -> Demand:
    var wanted = _demand_of(
        Resources.new(
            UInt64(8000), UInt64(64) * GIB, UInt64(2), Optional[String]("nvidia-sample")
        ),
        _need("nvidia-sample", UInt32(2)),
    )
    wanted.disk_bytes = Optional[UInt64](UInt64(512) * GIB)
    wanted.os = Optional[String]("linux")
    wanted.arch = Optional[String]("x86_64")
    wanted.exec = Optional[ExecMode](ExecMode.Container)
    return wanted^


def _nothing() raises -> Demand:
    return _demand_of(
        Resources.new(UInt64(0), UInt64(0), UInt64(0), None),
        Optional[AcceleratorNeed](),
    )


def _fit(offer: Offer, demand: Demand) -> String:
    """The dimension `offer` fails for `demand`, or `Ok`."""
    try:
        offer.fit(demand)
    except miss:
        return String(miss)
    return "Ok"


def test_an_offer_fits_what_it_meets() raises:
    """An offer fits a demand it exactly meets, one that asks for nothing and one that asks for less, whether or not it is available. Catches a fit that refuses an exact fit or counts availability."""
    assert_equal(_fit(_offer(), _demand()), "Ok")
    assert_equal(_fit(_offer(), _nothing()), "Ok")
    var small = _demand()
    small.resources = Resources.new(
        UInt64(1000), GIB, UInt64(1), Optional[String]("nvidia-sample")
    )
    small.accelerator = _need("nvidia-sample", UInt32(1))
    assert_equal(_fit(_offer(), small), "Ok")
    var gone = _offer()
    gone.available = False
    assert_equal(_fit(gone, _demand()), "Ok")


def test_an_offer_of_another_os_or_arch_is_refused() raises:
    """An offer of another operating system or architecture is refused naming that dimension, and a demand naming neither fits any platform. Catches a fit that ignores the platform or checks one only when the other is unset."""
    var mac = _offer()
    mac.os = "macos"
    assert_equal(_fit(mac, _demand()), "Os")
    var arm = _offer()
    arm.arch = "arm64"
    assert_equal(_fit(arm, _demand()), "Arch")
    var any = _demand()
    any.os = None
    any.arch = None
    assert_equal(_fit(mac, any), "Ok")
    assert_equal(_fit(arm, any), "Ok")
    var os_only = _demand()
    os_only.arch = None
    assert_equal(_fit(arm, os_only), "Ok")
    var arch_only = _demand()
    arch_only.os = None
    assert_equal(_fit(mac, arch_only), "Ok")


def test_purchase_round_trips_and_defaults_to_none() raises:
    """An offer holds no purchase by default, each option reads back from it and its copy, compares equal to itself and to no other, and is not part of the fit. Catches a copy that drops the field, options equal across kinds, or a fit that refuses for how it is bought."""
    assert_false(Bool(_offer().purchase))
    var options = List[Purchase]()
    options.append(Purchase.OnDemand())
    options.append(Purchase.Spot())
    options.append(Purchase.CapacityBlock())
    options.append(Purchase.Reserved())
    options.append(Purchase.Other("savings-plan"))
    options.append(Purchase.Other("preemptible"))
    for index in range(len(options)):
        var bought = _offer()
        bought.purchase = Optional[Purchase](options[index].copy())
        var copy = bought.copy()
        assert_equal(copy.purchase.value(), options[index])
        assert_equal(copy, bought)
        assert_not_equal(copy, _offer())
        assert_equal(_fit(bought, _demand()), "Ok")
        for other in range(len(options)):
            assert_equal(
                options[index] == options[other], index == other
            )
            assert_equal(
                options[index] != options[other], index != other
            )


def test_the_image_platform_of_a_job_reaches_the_fit() raises:
    """A job whose image is built for macos and arm64 fails a Linux x86_64 offer on the operating system, a Linux arm64 one on the operating system, a macOS x86_64 one on the architecture and meets a macOS arm64 one. Catches an image platform that never reaches the fit."""
    var any = _demand()
    any.os = None
    any.arch = None
    var mac_job = any.with_image_platform(Os.Macos, Arch.Arm64)
    var linux_x86 = _offer()
    var linux_arm = _offer()
    linux_arm.arch = "arm64"
    var mac_x86 = _offer()
    mac_x86.os = "macos"
    var mac_arm = _offer()
    mac_arm.os = "macos"
    mac_arm.arch = "arm64"
    assert_equal(_fit(linux_x86, mac_job), "Os")
    assert_equal(_fit(linux_arm, mac_job), "Os")
    assert_equal(_fit(mac_x86, mac_job), "Arch")
    assert_equal(_fit(mac_arm, mac_job), "Ok")


def _level(name: String) raises -> IsaLevel:
    return IsaLevel.parse(name)


def _at(name: Optional[String]) raises -> Offer:
    """The test offer stating `name` as its level (None: stating none)."""
    var offer = _offer()
    if name:
        offer.isa_level = Optional[IsaLevel](_level(name.value()))
    return offer^


def _at_level(name: String) raises -> Offer:
    return _at(Optional[String](name))


def _asking(name: Optional[String]) raises -> Demand:
    """The test demand asking for the level `name` (None: asking for none)."""
    var wanted = _demand()
    if name:
        wanted.isa_level = Optional[IsaLevel](_level(name.value()))
    return wanted^


def _asking_level(name: String) raises -> Demand:
    return _asking(Optional[String](name))


def test_an_isa_level_request_matches_at_least_within_the_family() raises:
    """An ISA level is met at least within the family, a demand with a level fails an offer stating none, and a demand without one fits an offer stating one. Catches a fit that compares levels for equality, ignores the field or counts an offer that has not said its level."""
    var v3 = _asking_level("x86-64-v3")
    assert_equal(_fit(_at_level("x86-64-v3"), v3), "Ok")
    assert_equal(_fit(_at_level("x86-64-v4"), v3), "Ok")
    assert_equal(_fit(_at_level("x86-64-v2"), v3), "IsaLevel")
    var arm = _asking_level("armv8.2-a")
    arm.arch = Optional[String]("arm64")
    for name in ["armv8.2-a", "armv8.4-a", "armv8.0-a"]:
        var offer = _at_level(String(name))
        offer.arch = "arm64"
        var want = String("Ok")
        if name == "armv8.0-a":
            want = String("IsaLevel")
        assert_equal(_fit(offer, arm), want)
    assert_equal(_fit(_at(None), v3), "IsaLevel")
    assert_equal(_fit(_at_level("x86-64-v1"), _asking(None)), "Ok")
    assert_equal(_fit(_at(None), _asking(None)), "Ok")


def test_an_isa_request_does_not_cross_families() raises:
    """A level of one family never serves a demand for the other, by the level dimension, when the demands name no architecture. Catches levels ranked on one scale."""
    var v3 = _asking_level("x86-64-v3")
    v3.arch = None
    var a82 = _asking_level("armv8.2-a")
    a82.arch = None
    assert_equal(_fit(_at_level("armv8.4-a"), v3), "IsaLevel")
    assert_equal(_fit(_at_level("x86-64-v4"), a82), "IsaLevel")


def test_the_arch_is_named_before_the_level_and_the_level_before_the_size() raises:
    """A wrong architecture is named before the ISA level and a level miss before any size. Catches a dimension order that reports a level miss for a machine of the wrong architecture."""
    var arm = _at_level("armv8.4-a")
    arm.arch = "arm64"
    assert_equal(_fit(arm, _asking_level("x86-64-v3")), "Arch")
    var small = _at_level("x86-64-v2")
    small.cpu_millis = UInt64(1)
    assert_equal(_fit(small, _asking_level("x86-64-v3")), "IsaLevel")


def _ask(
    cpu: UInt64, memory: UInt64, gpus: UInt64, class_name: Optional[String]
) raises -> Demand:
    var wanted = _demand()
    wanted.resources = Resources.new(cpu, memory, gpus, class_name)
    if class_name:
        wanted.accelerator = _need(class_name.value(), UInt32(gpus))
    else:
        wanted.accelerator = Optional[AcceleratorNeed]()
    return wanted^


def test_each_dimension_refuses_by_name() raises:
    """Each size and mode dimension refuses on its own by name, and a demand that leaves disk or mode unset ignores the offer's. Catches a dimension that is never checked or mislabelled."""
    var sandbox = _offer()
    sandbox.exec = ExecMode.SandboxExec
    assert_equal(_fit(sandbox, _demand()), "Exec")
    var either = _demand()
    either.exec = None
    assert_equal(_fit(sandbox, either), "Ok")
    var sample = Optional[String]("nvidia-sample")
    assert_equal(
        _fit(_offer(), _ask(UInt64(8001), UInt64(0), UInt64(0), None)),
        "CpuMillis",
    )
    assert_equal(
        _fit(
            _offer(),
            _ask(UInt64(0), UInt64(64) * GIB + 1, UInt64(0), None),
        ),
        "MemoryBytes",
    )
    assert_equal(
        _fit(_offer(), _ask(UInt64(0), UInt64(0), UInt64(3), sample)),
        "AcceleratorCount",
    )
    assert_equal(
        _fit(
            _offer(),
            _ask(UInt64(0), UInt64(0), UInt64(1), Optional[String]("nvidia-other")),
        ),
        "AcceleratorModel",
    )
    var disk = _demand()
    disk.disk_bytes = Optional[UInt64](UInt64(512) * GIB + 1)
    assert_equal(_fit(_offer(), disk), "DiskBytes")
    disk.disk_bytes = None
    assert_equal(_fit(_offer(), disk), "Ok")


def _books(bytes: UInt64) raises -> Demand:
    var wanted = _demand()
    wanted.disk_bytes = None
    wanted.resources = Resources.new(
        UInt64(1000), GIB, UInt64(0), None
    ).with_disk_bytes(bytes)
    return wanted^


def test_the_scratch_disk_a_request_books_is_judged_against_the_offer() raises:
    """The scratch disk a request books is judged against the offer's disk: the exact edge fits, one byte more is refused by disk, and booking none fits an offer with none. Catches a fit that reads only the `disk-gib` requirement."""
    assert_equal(_fit(_offer(), _books(UInt64(512) * GIB)), "Ok")
    assert_equal(_fit(_offer(), _books(UInt64(512) * GIB + 1)), "DiskBytes")
    var none = _offer()
    none.disk_bytes = UInt64(0)
    assert_equal(_fit(none, _books(UInt64(0))), "Ok")
    assert_equal(_fit(none, _books(UInt64(1))), "DiskBytes")


def test_a_classless_offer_fails_a_gpu_demand_and_the_platform_is_named_first() raises:
    """An offer with no accelerator fails a GPU demand by model, and when several dimensions fail the platform is named before the size. Catches a CPU-only offer counted for a GPU job or a size named before the platform."""
    var cpu_only = _offer()
    cpu_only.accelerator = None
    assert_equal(_fit(cpu_only, _demand()), "AcceleratorModel")
    var worse = _offer()
    worse.os = "macos"
    worse.cpu_millis = UInt64(1)
    assert_equal(_fit(worse, _demand()), "Os")


def _failing_everything() raises -> Offer:
    var offer = _offer()
    offer.os = "macos"
    offer.arch = "arm64"
    offer.isa_level = None
    offer.exec = ExecMode.SandboxExec
    offer.cpu_millis = UInt64(1)
    offer.memory_bytes = UInt64(1)
    offer.disk_bytes = UInt64(1)
    return offer^


def test_every_platform_and_size_dimension_is_named_in_order() raises:
    """An offer that fails every dimension is named by each in turn, as each is repaired: os, arch, ISA level, exec, CPU, memory, disk. Catches a changed order, which is reported to clients."""
    var wanted = _demand()
    wanted.isa_level = Optional[IsaLevel](_level("x86-64-v3"))
    var offer = _failing_everything()
    assert_equal(_fit(offer, wanted), "Os")
    offer.os = "linux"
    assert_equal(_fit(offer, wanted), "Arch")
    offer.arch = "x86_64"
    assert_equal(_fit(offer, wanted), "IsaLevel")
    offer.isa_level = Optional[IsaLevel](_level("x86-64-v3"))
    assert_equal(_fit(offer, wanted), "Exec")
    offer.exec = ExecMode.Container
    assert_equal(_fit(offer, wanted), "CpuMillis")
    offer.cpu_millis = UInt64(8000)
    assert_equal(_fit(offer, wanted), "MemoryBytes")
    offer.memory_bytes = UInt64(64) * GIB
    assert_equal(_fit(offer, wanted), "DiskBytes")
    offer.disk_bytes = UInt64(512) * GIB
    assert_equal(_fit(offer, wanted), "Ok")


def _gpu_offer(
    vendor: String,
    model: String,
    count: UInt32,
    memory_gib: UInt64,
    link: Optional[Interconnect],
    form_factor: FormFactor,
) raises -> Offer:
    var offer = _offer()
    offer.accelerator = Optional[Accelerator](
        Accelerator(
            vendor=Vendor.parse(vendor),
            model=Model.parse(model),
            variant=Optional[Model](),
            count=count,
            memory_per_device=Optional[UInt64](memory_gib * GIB),
            form_factor=Optional[FormFactor](form_factor),
            interconnect=link.copy(),
        )
    )
    return offer^


def test_every_accelerator_dimension_is_named_in_order() raises:
    """An offer wrong in every accelerator dimension is named by vendor, model, count, memory, interconnect and form factor in turn, as each is repaired. Catches a changed order or a dimension that maps to another name."""
    var need = AcceleratorNeed(
        vendor=Optional[Vendor](Vendor.parse("amd")),
        model=Optional[Model](Model.parse("nvidia-a100")),
        count=UInt32(8),
        memory_per_device=Optional[UInt64](UInt64(80) * GIB),
        interconnect=Optional[Interconnect](
            Interconnect.new("nvlink-domain", UInt32(72))
        ),
        form_factor=Optional[FormFactor](FormFactor.Sxm),
    )
    var wanted = _demand_of(
        Resources.new(UInt64(1000), GIB, UInt64(0), None),
        Optional[AcceleratorNeed](need^),
    )
    var link = Optional[Interconnect](
        Interconnect.new("nvlink-domain", UInt32(72))
    )
    var no_link = Optional[Interconnect]()
    assert_equal(
        _fit(_gpu_offer("nvidia", "nvidia-h100", UInt32(1), UInt64(40), no_link, FormFactor.Pcie), wanted),
        "AcceleratorVendor",
    )
    assert_equal(
        _fit(_gpu_offer("amd", "nvidia-h100", UInt32(1), UInt64(40), no_link, FormFactor.Pcie), wanted),
        "AcceleratorModel",
    )
    assert_equal(
        _fit(_gpu_offer("amd", "nvidia-a100", UInt32(1), UInt64(40), no_link, FormFactor.Pcie), wanted),
        "AcceleratorCount",
    )
    assert_equal(
        _fit(_gpu_offer("amd", "nvidia-a100", UInt32(8), UInt64(40), no_link, FormFactor.Pcie), wanted),
        "AcceleratorMemory",
    )
    assert_equal(
        _fit(_gpu_offer("amd", "nvidia-a100", UInt32(8), UInt64(80), no_link, FormFactor.Pcie), wanted),
        "AcceleratorInterconnect",
    )
    assert_equal(
        _fit(_gpu_offer("amd", "nvidia-a100", UInt32(8), UInt64(80), link, FormFactor.Pcie), wanted),
        "AcceleratorFormFactor",
    )
    assert_equal(
        _fit(_gpu_offer("amd", "nvidia-a100", UInt32(8), UInt64(80), link, FormFactor.Sxm), wanted),
        "Ok",
    )


def test_a_dimension_of_every_accelerator_miss() raises:
    """Each accelerator miss becomes the accelerator dimension of its name and the six are distinct. Catches a miss mapped to a neighbour."""
    assert_equal(
        Dimension.of_miss(AcceleratorMiss.Vendor), Dimension.AcceleratorVendor
    )
    assert_equal(
        Dimension.of_miss(AcceleratorMiss.Model), Dimension.AcceleratorModel
    )
    assert_equal(
        Dimension.of_miss(AcceleratorMiss.Count), Dimension.AcceleratorCount
    )
    assert_equal(
        Dimension.of_miss(AcceleratorMiss.Memory), Dimension.AcceleratorMemory
    )
    assert_equal(
        Dimension.of_miss(AcceleratorMiss.Interconnect),
        Dimension.AcceleratorInterconnect,
    )
    assert_equal(
        Dimension.of_miss(AcceleratorMiss.FormFactor),
        Dimension.AcceleratorFormFactor,
    )
    assert_true(
        Dimension.of_miss(AcceleratorMiss.Vendor)
        != Dimension.of_miss(AcceleratorMiss.Model)
    )


def test_every_dimension_writes_its_name() raises:
    """Each of the thirteen dimensions writes its variant name and compares equal only to itself. Catches a name that is wrong or shared."""
    var names: List[String] = [
        "Os",
        "Arch",
        "IsaLevel",
        "Exec",
        "CpuMillis",
        "MemoryBytes",
        "DiskBytes",
        "AcceleratorVendor",
        "AcceleratorModel",
        "AcceleratorCount",
        "AcceleratorMemory",
        "AcceleratorInterconnect",
        "AcceleratorFormFactor",
    ]
    var all = List[Dimension]()
    all.append(Dimension.Os)
    all.append(Dimension.Arch)
    all.append(Dimension.IsaLevel)
    all.append(Dimension.Exec)
    all.append(Dimension.CpuMillis)
    all.append(Dimension.MemoryBytes)
    all.append(Dimension.DiskBytes)
    all.append(Dimension.AcceleratorVendor)
    all.append(Dimension.AcceleratorModel)
    all.append(Dimension.AcceleratorCount)
    all.append(Dimension.AcceleratorMemory)
    all.append(Dimension.AcceleratorInterconnect)
    all.append(Dimension.AcceleratorFormFactor)
    assert_equal(len(all), len(names))
    for i in range(len(all)):
        assert_equal(String(all[i]), names[i])
        for j in range(len(all)):
            assert_equal(all[i] == all[j], i == j)
            assert_equal(all[i] != all[j], i != j)


def test_a_purchase_writes_its_debug_text() raises:
    """Each purchase option writes its variant name and an `Other` its spelling in quotes. Catches a text that hides which option it is."""
    assert_equal(String(Purchase.OnDemand()), "OnDemand")
    assert_equal(String(Purchase.Spot()), "Spot")
    assert_equal(String(Purchase.CapacityBlock()), "CapacityBlock")
    assert_equal(String(Purchase.Reserved()), "Reserved")
    assert_equal(String(Purchase.Other("savings-plan")), 'Other("savings-plan")')
    assert_equal(String(PriceUnit.UsCents), "UsCents")


def test_a_quota_compares_and_writes_its_limits() raises:
    """A quota and its limits compare by every field and write their Debug text. Catches an equality that ignores the in-use count or a text that drops a limit."""
    var limit = QuotaLimit(UInt32(8), Optional[UInt32](UInt32(2)))
    assert_equal(limit, QuotaLimit(UInt32(8), Optional[UInt32](UInt32(2))))
    assert_true(limit != QuotaLimit(UInt32(9), Optional[UInt32](UInt32(2))))
    assert_true(limit != QuotaLimit(UInt32(8), Optional[UInt32]()))
    assert_true(limit != QuotaLimit(UInt32(8), Optional[UInt32](UInt32(3))))
    assert_equal(
        String(limit), "QuotaLimit { limit: 8, in_use: Some(2) }"
    )
    assert_equal(
        String(QuotaLimit(UInt32(8), Optional[UInt32]())),
        "QuotaLimit { limit: 8, in_use: None }",
    )
    var quota = Quota(Optional[QuotaLimit](limit.copy()), Optional[QuotaLimit]())
    assert_equal(quota, Quota(Optional[QuotaLimit](limit.copy()), Optional[QuotaLimit]()))
    assert_true(quota != Quota(Optional[QuotaLimit](), Optional[QuotaLimit]()))
    assert_true(quota != Quota(Optional[QuotaLimit](limit.copy()), Optional[QuotaLimit](limit.copy())))
    assert_equal(
        String(quota),
        "Quota { vcpus: Some(QuotaLimit { limit: 8, in_use: Some(2) }), accelerators: None }",
    )


def test_block_terms_compare_and_write_every_field() raises:
    """Block terms compare by each field and write them all. Catches an equality that ignores one field."""
    var terms = BlockTerms("cb-1", UInt64(10), UInt64(60), UInt64(500), UInt32(2))
    assert_equal(terms, BlockTerms("cb-1", UInt64(10), UInt64(60), UInt64(500), UInt32(2)))
    assert_true(terms != BlockTerms("cb-2", UInt64(10), UInt64(60), UInt64(500), UInt32(2)))
    assert_true(terms != BlockTerms("cb-1", UInt64(11), UInt64(60), UInt64(500), UInt32(2)))
    assert_true(terms != BlockTerms("cb-1", UInt64(10), UInt64(61), UInt64(500), UInt32(2)))
    assert_true(terms != BlockTerms("cb-1", UInt64(10), UInt64(60), UInt64(501), UInt32(2)))
    assert_true(terms != BlockTerms("cb-1", UInt64(10), UInt64(60), UInt64(500), UInt32(3)))
    assert_equal(
        String(terms),
        'BlockTerms { offering: "cb-1", start_unix_seconds: 10, duration_minutes: 60, upfront_cents: 500, instances: 2 }',
    )


def test_an_offer_compares_by_every_field() raises:
    """Changing any one field of an offer makes it unequal to the original. Catches an equality that skips a field."""
    var base = _offer()
    assert_equal(base, _offer())
    var changed = List[Offer]()
    var o = _offer()
    o.id = "other"
    changed.append(o.copy())
    o = _offer()
    o.zone = None
    changed.append(o.copy())
    o = _offer()
    o.cpu_millis += 1
    changed.append(o.copy())
    o = _offer()
    o.memory_bytes += 1
    changed.append(o.copy())
    o = _offer()
    o.disk_bytes += 1
    changed.append(o.copy())
    o = _offer()
    o.accelerator = None
    changed.append(o.copy())
    o = _offer()
    o.os = "macos"
    changed.append(o.copy())
    o = _offer()
    o.arch = "arm64"
    changed.append(o.copy())
    o = _offer()
    o.isa_level = Optional[IsaLevel](_level("x86-64-v3"))
    changed.append(o.copy())
    o = _offer()
    o.exec = ExecMode.SandboxExec
    changed.append(o.copy())
    o = _offer()
    o.price_cents_per_hour = None
    changed.append(o.copy())
    o = _offer()
    o.available = False
    changed.append(o.copy())
    o = _offer()
    o.purchase = Optional[Purchase](Purchase.Spot())
    changed.append(o.copy())
    o = _offer()
    o.quota = Optional[Quota](Quota(Optional[QuotaLimit](), Optional[QuotaLimit]()))
    changed.append(o.copy())
    o = _offer()
    o.block = Optional[BlockTerms](
        BlockTerms("cb-1", UInt64(1), UInt64(1), UInt64(1), UInt32(1))
    )
    changed.append(o.copy())
    for i in range(len(changed)):
        assert_true(base != changed[i], String(i))
        assert_false(base == changed[i], String(i))


def test_an_offer_writes_its_id_zone_platform_and_accelerator() raises:
    """An offer writes its id, zone, platform and accelerator, `Some` and `None` alike. Catches a text that hides the zone or the accelerator."""
    var text = String(_offer())
    assert_true(text.startswith("Offer {"))
    assert_true('id: "gpu_1x_sample"' in text)
    assert_true('zone: Some("zone-a")' in text)
    assert_true('os: "linux"' in text)
    assert_true('arch: "x86_64"' in text)
    assert_true("accelerator: Some(" in text)
    assert_true("nvidia-sample" in text)
    var bare = _offer()
    bare.zone = None
    bare.accelerator = None
    var bare_text = String(bare)
    assert_true("zone: None" in bare_text)
    assert_true("accelerator: None" in bare_text)


def test_price_units_and_purchases_answer_every_predicate_and_inequality() raises:
    """Each purchase answers only its own predicate and a price unit differs from none but itself. Catches a predicate that answers for another option."""
    assert_false(PriceUnit.UsCents != PriceUnit.UsCents)
    var all = List[Purchase]()
    all.append(Purchase.OnDemand())
    all.append(Purchase.Spot())
    all.append(Purchase.CapacityBlock())
    all.append(Purchase.Reserved())
    all.append(Purchase.Other("x"))
    for i in range(len(all)):
        assert_equal(all[i].is_on_demand(), i == 0)
        assert_equal(all[i].is_spot(), i == 1)
        assert_equal(all[i].is_capacity_block(), i == 2)
        assert_equal(all[i].is_reserved(), i == 3)
        assert_equal(all[i].is_other(), i == 4)


def test_an_offer_writes_each_optional_field_it_holds() raises:
    """An offer with its ISA level, purchase, quota and block set writes each as `Some(...)`. Catches a text that shows `None` for a field that is set."""
    var o = _offer()
    o.isa_level = Optional[IsaLevel](_level("x86-64-v3"))
    o.purchase = Optional[Purchase](Purchase.Spot())
    o.quota = Optional[Quota](Quota(Optional[QuotaLimit](), Optional[QuotaLimit]()))
    o.block = Optional[BlockTerms](
        BlockTerms("cb-1", UInt64(1), UInt64(2), UInt64(3), UInt32(4))
    )
    var text = String(o)
    assert_true(", isa_level: Some(" + String(_level("x86-64-v3")) + "), exec: " in text)
    assert_true(", purchase: Some(Spot), quota: Some(Quota { vcpus: None, accelerators: None }), block: Some(" in text)
    assert_true(
        'BlockTerms { offering: "cb-1", start_unix_seconds: 1, duration_minutes: 2, upfront_cents: 3, instances: 4 }) }'
        in text
    )


def main() raises:
    test_an_offer_fits_what_it_meets()
    test_an_offer_of_another_os_or_arch_is_refused()
    test_purchase_round_trips_and_defaults_to_none()
    test_the_image_platform_of_a_job_reaches_the_fit()
    test_an_isa_level_request_matches_at_least_within_the_family()
    test_an_isa_request_does_not_cross_families()
    test_the_arch_is_named_before_the_level_and_the_level_before_the_size()
    test_each_dimension_refuses_by_name()
    test_the_scratch_disk_a_request_books_is_judged_against_the_offer()
    test_a_classless_offer_fails_a_gpu_demand_and_the_platform_is_named_first()
    test_every_platform_and_size_dimension_is_named_in_order()
    test_every_accelerator_dimension_is_named_in_order()
    test_a_dimension_of_every_accelerator_miss()
    test_every_dimension_writes_its_name()
    test_a_purchase_writes_its_debug_text()
    test_a_quota_compares_and_writes_its_limits()
    test_block_terms_compare_and_write_every_field()
    test_an_offer_compares_by_every_field()
    test_an_offer_writes_its_id_zone_platform_and_accelerator()
    test_price_units_and_purchases_answer_every_predicate_and_inequality()
    test_an_offer_writes_each_optional_field_it_holds()
    print("test_offer: PASS")
