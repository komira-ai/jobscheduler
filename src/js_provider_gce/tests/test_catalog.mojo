# =============================================================================
# test_catalog.mojo: the catalog against the in-memory project, the part that is
# about what an offer states and which machine types have one: a failure is an
# error (never an empty or partial list), the architecture, the vocabulary of
# one offer, an accelerator name the table does not know, the offers of a type
# by zone and provisioning model, and the accelerators attached to an N1 type.
#
# The port of the first eight tests of crates/js-provider-gce/tests/catalog.rs:
# catalog_failure_is_an_error_not_an_empty_list, arch_is_stated_on_every_offer,
# an_offer_states_the_type_in_the_vocabulary,
# an_unknown_accelerator_name_passes_through_unchanged,
# an_accelerator_with_no_name_has_no_offer,
# one_offer_per_type_zone_and_provisioning_model, a_type_with_no_zone_has_no_offer
# and an_attachable_accelerator_offered_in_one_zone_only_offers_there. The other
# eight are test_catalog_prices.mojo. The fixtures of that Rust file are made up
# by hand, the made-up machine types (`q9-*`) are not Compute Engine's.
#
# The API these tests assume (js_provider_gce/catalog.mojo):
#   GceCatalogSettings.new(project: String, zones: List[String], purchase:
#     List[String], allowed_machine_types: Optional[List[String]]) raises
#     SettingsError; Copyable, Equatable (test_settings.mojo).
#   CatalogNote(region: Region, error: ApiError), Equatable;
#   CatalogAnswer(offers: List[Offer], notes: List[CatalogNote]), Copyable.
#   GceCatalog[A: GceApi](api: A, settings: GceCatalogSettings, log: GceLog)
#     with catalog(self) raises ProviderError -> CatalogAnswer: the message of
#     the error is the text of the `CallError` of the call that failed
#     (`<method> failed: <error>`). The catalog keeps the api it is given (a
#     `FakeGce` copy shares the project, so the test keeps the fake and gives the
#     catalog a copy) and the log (a copy of a `GceLog` is the same log).
# What the catalog says to its log, one line at the level WARN each, in the
# format of log.mojo (`<LEVEL> <message> name=value ...`):
#   an accelerator with no name: `WARN an accelerator with no name: no offer
#     machine_type=<type>`, once for each machine type and zone that has one;
#   an accelerator name the table does not know: `WARN an accelerator name the
#     translation does not know passes through as its spelling spelling=<name>`,
#     once for each spelling in one catalog call;
#   machine types with no architecture: `WARN machine types whose architecture
#     cannot be determined have no offer count=<n>`, once, when n is not zero.
# The fit of an offer is `Offer.fit(Demand)` of js_elastic.
#
# Catches: a failure collapsed to an empty list or to a partial answer, an
# architecture that is defaulted or copied as the cloud spells it, an unknown
# accelerator dropped or mapped to the nearest known model, a panic on a name
# with no word, models emitted unasked or collapsed, zones merged, a type
# listed as available in no configured zone, and an accelerator attached where
# the zone does not list it or past the zone's maximum.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Demand, Dimension, Offer, Purchase
from js_types import AcceleratorNeed, ExecMode, JobNetwork, Model, Resources

from js_provider_gce.api import Method
from js_provider_gce.catalog import CatalogAnswer, GceCatalog, GceCatalogSettings
from js_provider_gce.error import ApiError
from js_provider_gce.fake import FakeGce
from js_provider_gce.log import GceLog
from js_provider_gce.model import (
    AcceleratorTypeName,
    ArchName,
    AttachedAccelerator,
    MachineTypeInfo,
    MachineTypeName,
    Money,
    PricedItem,
    Region,
    SeriesName,
    SkuPrice,
    UsageType,
    Zone,
)


comptime PROJECT = "sample-project"
comptime ZONE_A = "region-one-a"
comptime ZONE_B = "region-one-b"
comptime ZONE_C = "region-one-c"
comptime OTHER_ZONE = "region-two-a"


def _list(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item)
    return out^


def _zones() -> List[String]:
    return _list(ZONE_A, ZONE_B, ZONE_C)


def _zone(name: String) raises -> Zone:
    return Zone.new(name)


def _region() raises -> Region:
    return _zone(ZONE_A).region()


def _attached(name: String, count: UInt32) -> AttachedAccelerator:
    return AttachedAccelerator(type_name=AcceleratorTypeName(name), count=count)


def _built_in(name: String, count: UInt32) -> List[AttachedAccelerator]:
    var out = List[AttachedAccelerator]()
    out.append(_attached(name, count))
    return out^


def _machine(
    name: String,
    in_zone: String,
    vcpus: UInt32,
    var accelerators: List[AttachedAccelerator],
    arch: Optional[String],
) raises -> MachineTypeInfo:
    """A machine type in `in_zone` with `vcpus` vCPUs and 4 GiB per vCPU, the
    built-in `accelerators` and the stated `arch`."""
    var stated = Optional[ArchName]()
    if arch:
        stated = Optional[ArchName](ArchName(arch.value()))
    return MachineTypeInfo(
        name=MachineTypeName(name),
        zone=_zone(in_zone),
        vcpus=vcpus,
        memory_mib=UInt64(vcpus) * 4096,
        accelerators=accelerators^,
        arch=stated^,
    )


def _plain(name: String, in_zone: String, vcpus: UInt32, arch: Optional[String]) raises -> MachineTypeInfo:
    return _machine(name, in_zone, vcpus, List[AttachedAccelerator](), arch)


def _a2(in_zone: String) raises -> MachineTypeInfo:
    """An A2 Standard type with two built-in A100 40GB in `in_zone`."""
    return _machine("a2-highgpu-2g", in_zone, 24, _built_in("nvidia-tesla-a100", 2), Optional[String]("X86_64"))


def _n1(in_zone: String) raises -> MachineTypeInfo:
    """An N1 type of 8 vCPUs and 30 GiB in `in_zone`, which takes attached
    accelerators."""
    var info = _plain("n1-standard-8", in_zone, 8, Optional[String]())
    info.memory_mib = UInt64(30) * 1024
    return info^


def _sku(var item: PricedItem, usage: UsageType, units: String, nanos: Int32) -> SkuPrice:
    return SkuPrice(item=item^, usage=usage, unit_price=Money(currency="USD", units=units, nanos=nanos))


def _cores(series: String) -> PricedItem:
    return PricedItem.Cores(SeriesName(series))


def _memory(series: String) -> PricedItem:
    return PricedItem.Memory(SeriesName(series))


def _gpu(name: String) -> PricedItem:
    return PricedItem.Accelerator(AcceleratorTypeName(name))


def _settings(purchase: List[String]) raises -> GceCatalogSettings:
    return GceCatalogSettings.new(PROJECT, _zones(), purchase, Optional[List[String]]())


def _allowing(purchase: List[String], names: List[String]) raises -> GceCatalogSettings:
    return GceCatalogSettings.new(PROJECT, _zones(), purchase, Optional[List[String]](names.copy()))


def _catalog(fake: FakeGce, settings: GceCatalogSettings, log: GceLog) raises -> CatalogAnswer:
    return GceCatalog[FakeGce](fake.copy(), settings.copy(), log.copy()).catalog()


def _answer(fake: FakeGce, settings: GceCatalogSettings) raises -> CatalogAnswer:
    return _catalog(fake, settings, GceLog.silent())


def _offers(fake: FakeGce, purchase: List[String]) raises -> List[Offer]:
    return _answer(fake, _settings(purchase)).offers.copy()


def _failure_text(fake: FakeGce, settings: GceCatalogSettings) -> String:
    try:
        _ = GceCatalog[FakeGce](fake.copy(), settings.copy(), GceLog.silent()).catalog()
    except e:
        return String(e)
    return "no failure"


def _add_a2_prices(fake: FakeGce) raises:
    """The A2 prices of the region: $0.50 a vCPU-hour, $0.05 a GiB-hour and
    $0.90 an A100 on demand, a tenth of each on Spot."""
    var usages = List[UsageType]()
    usages.append(UsageType.OnDemand)
    usages.append(UsageType.Preemptible)
    var shares: List[Int32] = [1, 10]
    for i in range(2):
        var usage = usages[i]
        var share = shares[i]
        fake.add_price(_region(), _sku(_cores("a2"), usage, "0", Int32(500000000) // share))
        fake.add_price(_region(), _sku(_memory("a2"), usage, "0", Int32(50000000) // share))
        fake.add_price(_region(), _sku(_gpu("nvidia-tesla-a100"), usage, "0", Int32(900000000) // share))


def _priced() raises -> FakeGce:
    """A fake with one A2 type offered in every zone, priced on demand and on
    Spot."""
    var fake = FakeGce()
    for in_zone in _zones():
        fake.add_machine_type(_a2(in_zone))
    _add_a2_prices(fake)
    return fake^


def _ids(offers: List[Offer]) -> List[String]:
    var out = List[String]()
    for offer in offers:
        out.append(offer.id)
    return out^


def _is(got: List[String], *want: String) -> Bool:
    if len(got) != len(want):
        return False
    for i in range(len(want)):
        if got[i] != want[i]:
            return False
    return True


def _find(offers: List[Offer], id: String, in_zone: String) -> Optional[Offer]:
    """The offer `id` in `in_zone`, none when there is none; an empty zone
    matches any."""
    for offer in offers:
        if offer.id == id and (in_zone == "" or (Bool(offer.zone) and offer.zone.value() == in_zone)):
            return Optional[Offer](offer.copy())
    return Optional[Offer]()


def _keys(offers: List[Offer]) -> List[String]:
    """Each offer as `<id>@<zone>`."""
    var out = List[String]()
    for offer in offers:
        out.append(offer.id + "@" + offer.zone.value())
    return out^


def _wanting(model: String, count: UInt32) raises -> Demand:
    """A demand for `count` accelerators of `model`, as a request that books
    them states it."""
    var need = AcceleratorNeed.default()
    need.model = Optional[Model](Model.parse(model))
    need.count = count
    return Demand(
        resources=Resources.new(UInt64(1000), UInt64(1) << 30, UInt64(count), Optional[String](model)),
        disk_bytes=None,
        os=Optional[String]("linux"),
        arch=None,
        isa_level=None,
        os_version=None,
        exec=None,
        accelerator=Optional[AcceleratorNeed](need^),
        network=JobNetwork.None_,
        host_ports=List[UInt16](),
        layered_rootfs=False,
        vm_mounts=False,
        mount_providers=List[String](),
    )


def _miss(offer: Offer, demand: Demand) -> Optional[Dimension]:
    try:
        offer.fit(demand)
    except miss:
        return Optional[Dimension](miss)
    return Optional[Dimension]()


def test_catalog_failure_is_an_error_not_an_empty_list() raises:
    """A failure of each read the catalog cannot do without (machine types,
    accelerator types, prices), made to fail in turn with a throttle and then a
    denial, fails the whole catalog with an error naming the method and the
    cloud's reason; a good call before it does not stand in; the other kinds of
    failure (transport, unreadable, incomplete, another reason) are errors too;
    and a project empty on purpose answers an empty catalog."""
    var fake = _priced()
    var settings = _settings(_list("on-demand", "spot"))
    assert_equal(len(_answer(fake, settings).offers), 6)
    var methods = List[Method]()
    methods.append(Method.MachineTypes)
    methods.append(Method.AcceleratorTypes)
    methods.append(Method.Prices)
    var reasons = _list("rateLimitExceeded", "forbidden")
    var kinds = _list("throttled", "denied")
    for method in methods:
        for i in range(2):
            fake.fail_next(method, ApiError.answered(reasons[i]))
            assert_equal(
                _failure_text(fake, settings),
                String(method) + " failed: " + kinds[i] + " (" + reasons[i] + ")",
            )
    var errors = List[ApiError]()
    errors.append(ApiError.Transport("timed out"))
    errors.append(ApiError.Unreadable("no items"))
    errors.append(ApiError.Incomplete())
    errors.append(ApiError.answered("backendError"))
    var texts = _list(
        "cannot talk to the cloud: timed out",
        "the answer cannot be read: no items",
        "the answer is not complete",
        "refused (backendError)",
    )
    for i in range(len(errors)):
        fake.fail_next(Method.AcceleratorTypes, errors[i].copy())
        assert_equal(_failure_text(fake, settings), "acceleratorTypes.aggregatedList failed: " + texts[i])
    assert_equal(len(_answer(fake, settings).offers), 6)
    var empty = FakeGce()
    var answer = _answer(empty, settings)
    assert_equal(len(answer.offers), 0)
    assert_equal(len(answer.notes), 0)


def test_arch_is_stated_on_every_offer() raises:
    """Every offer states an architecture, `x86_64` or `arm64` and nothing
    else: a stated `X86_64` and `ARM64` are read in lower case, a stated
    `AARCH64` is `arm64`, a type that states none takes its series' row (C4A
    and T2A are `arm64`, N2 `x86_64`), and a type whose architecture is
    unspecified or unstated with no row has no offer and is warned of once with
    the count."""
    var fake = FakeGce()
    var names = _list(
        "q9-x86", "q9-arm", "q9-alias", "c4a-standard-8", "t2a-standard-4", "n2-standard-4", "q9-unstated", "q9-unspecified"
    )
    fake.add_machine_type(_plain("q9-x86", ZONE_A, 4, Optional[String]("X86_64")))
    fake.add_machine_type(_plain("q9-arm", ZONE_A, 4, Optional[String]("ARM64")))
    fake.add_machine_type(_plain("q9-alias", ZONE_A, 4, Optional[String]("AARCH64")))
    fake.add_machine_type(_plain("c4a-standard-8", ZONE_A, 4, Optional[String]()))
    fake.add_machine_type(_plain("t2a-standard-4", ZONE_A, 4, Optional[String]()))
    fake.add_machine_type(_plain("n2-standard-4", ZONE_A, 4, Optional[String]()))
    fake.add_machine_type(_plain("q9-unstated", ZONE_A, 4, Optional[String]()))
    fake.add_machine_type(_plain("q9-unspecified", ZONE_A, 4, Optional[String]("ARCHITECTURE_UNSPECIFIED")))
    var log = GceLog.capturing()
    var offers = _catalog(fake, _allowing(_list("on-demand"), names), log).offers.copy()
    for offer in offers:
        assert_true(offer.arch == "x86_64" or offer.arch == "arm64", offer.id + ": " + offer.arch)
    assert_equal(_find(offers, "q9-x86/on-demand", "").value().arch, "x86_64")
    assert_equal(_find(offers, "q9-arm/on-demand", "").value().arch, "arm64")
    assert_equal(_find(offers, "q9-alias/on-demand", "").value().arch, "arm64")
    assert_equal(_find(offers, "c4a-standard-8/on-demand", "").value().arch, "arm64")
    assert_equal(_find(offers, "t2a-standard-4/on-demand", "").value().arch, "arm64")
    assert_equal(_find(offers, "n2-standard-4/on-demand", "").value().arch, "x86_64")
    assert_false(Bool(_find(offers, "q9-unstated/on-demand", "")))
    assert_false(Bool(_find(offers, "q9-unspecified/on-demand", "")))
    assert_equal(len(offers), 6)
    var lines = log.lines()
    assert_equal(len(lines), 1)
    assert_equal(lines[0], "WARN machine types whose architecture cannot be determined have no offer count=2")


def test_an_offer_states_the_type_in_the_vocabulary() raises:
    """One offer states the id of type and provisioning model, the zone as its
    own field, whole vCPUs as thousandths, memory in bytes, no disk, the A100's
    canonical accelerator with its count and memory, Linux, containers, no ISA
    level, available, no block and its purchase option; a type with no
    accelerator states none."""
    var fake = _priced()
    fake.add_machine_type(_plain("n2-standard-2", ZONE_A, 2, Optional[String]()))
    var offers = _answer(fake, _allowing(_list("on-demand"), _list("a2-highgpu-2g", "n2-standard-2"))).offers.copy()
    var found = _find(offers, "a2-highgpu-2g/on-demand", ZONE_A)
    assert_true(Bool(found))
    var a100 = found.value().copy()
    assert_equal(a100.zone.value(), ZONE_A)
    assert_equal(a100.cpu_millis, UInt64(24000))
    assert_equal(a100.memory_bytes, UInt64(24 * 4096) << 20)
    assert_equal(a100.disk_bytes, UInt64(0))
    var accelerator = a100.accelerator.value().copy()
    assert_equal(accelerator.model.as_str(), "nvidia-a100")
    assert_equal(accelerator.vendor.as_str(), "nvidia")
    assert_equal(accelerator.count, UInt32(2))
    assert_equal(accelerator.memory_per_device.value(), UInt64(40) << 30)
    assert_equal(a100.os, "linux")
    assert_true(a100.exec == ExecMode.Container)
    assert_false(Bool(a100.isa_level))
    assert_true(a100.available)
    assert_false(Bool(a100.block))
    assert_true(a100.purchase.value() == Purchase.OnDemand())
    var cpu = _find(offers, "n2-standard-2/on-demand", ZONE_A).value().copy()
    assert_false(Bool(cpu.accelerator))
    assert_equal(cpu.disk_bytes, UInt64(0))


def test_an_unknown_accelerator_name_passes_through_unchanged() raises:
    """A type whose accelerator name is in no row of the table has offers whose
    accelerator model is its own spelling in the lower-case `-` form, with no
    variant and no memory (the API states none) and the vendor its first word,
    in each zone that lists it; a request for exactly that spelling fits the
    offer and a request for a canonical model does not; the spelling is warned
    of once for the whole catalog call."""
    var fake = FakeGce()
    for in_zone in _list(ZONE_A, ZONE_B):
        fake.add_machine_type(_machine("g2-standard-8", in_zone, 8, _built_in("nvidia-l4", 1), Optional[String]()))
    var log = GceLog.capturing()
    var offers = _catalog(fake, _settings(_list("on-demand")), log).offers.copy()
    assert_equal(len(offers), 2)
    for offer in offers:
        var accelerator = offer.accelerator.value().copy()
        assert_equal(accelerator.model.as_str(), "nvidia-l4")
        assert_false(Bool(accelerator.variant))
        assert_equal(accelerator.vendor.as_str(), "nvidia")
        assert_equal(accelerator.count, UInt32(1))
        assert_false(Bool(accelerator.memory_per_device))
        assert_false(Bool(_miss(offer, _wanting("nvidia-l4", UInt32(1)))))
        var canonical = _list("nvidia-a100", "nvidia-h100", "nvidia-b200", "nvidia-a10")
        for model in canonical:
            var miss = _miss(offer, _wanting(model, UInt32(1)))
            assert_true(Bool(miss), model)
            assert_true(miss.value() == Dimension.AcceleratorModel, model)
    var lines = log.lines()
    assert_equal(len(lines), 1)
    assert_equal(
        lines[0],
        "WARN an accelerator name the translation does not know passes through as its spelling spelling=nvidia-l4",
    )


def test_an_accelerator_with_no_name_has_no_offer() raises:
    """A type whose built-in accelerator name has no letter or digit has no
    offer and is warned of by its name, while the catalog still holds the
    others."""
    var fake = _priced()
    fake.add_machine_type(_machine("q9-nameless", ZONE_A, 4, _built_in("--", 1), Optional[String]("X86_64")))
    var log = GceLog.capturing()
    var offers = _catalog(fake, _settings(_list("on-demand")), log).offers.copy()
    assert_equal(len(offers), 3)
    for offer in offers:
        assert_equal(offer.id, "a2-highgpu-2g/on-demand")
    var lines = log.lines()
    assert_equal(len(lines), 1)
    assert_equal(lines[0], "WARN an accelerator with no name: no offer machine_type=q9-nameless")


def test_one_offer_per_type_zone_and_provisioning_model() raises:
    """A type offered in three zones with `purchase = ["on-demand", "spot"]`
    has six offers with distinct (id, zone) pairs, a standard and a Spot one per
    zone; with `["on-demand"]` three and no Spot offer; and with `["spot"]`
    three Spot offers."""
    var fake = _priced()
    var both = _offers(fake, _list("on-demand", "spot"))
    assert_equal(len(both), 6)
    var keys = _keys(both)
    for i in range(len(keys)):
        for j in range(i + 1, len(keys)):
            assert_true(keys[i] != keys[j], keys[i])
    for in_zone in _zones():
        var standard = _find(both, "a2-highgpu-2g/on-demand", in_zone)
        var spot = _find(both, "a2-highgpu-2g/spot", in_zone)
        assert_true(Bool(standard), in_zone)
        assert_true(Bool(spot), in_zone)
        assert_true(standard.value().purchase.value() == Purchase.OnDemand())
        assert_true(spot.value().purchase.value() == Purchase.Spot())
    var standard_only = _offers(fake, _list("on-demand"))
    assert_equal(len(standard_only), 3)
    for offer in standard_only:
        assert_true(offer.purchase.value() == Purchase.OnDemand())
    var spot_only = _offers(fake, _list("spot"))
    assert_equal(len(spot_only), 3)
    for offer in spot_only:
        assert_true(offer.purchase.value() == Purchase.Spot())


def test_a_type_with_no_zone_has_no_offer() raises:
    """A type the answer lists only in a zone the configuration does not name,
    and an accelerator type offered only there, give no offer, while the type of
    a named zone keeps its offers."""
    var fake = _priced()
    fake.add_machine_type(_a2("region-one-z"))
    fake.add_machine_type(
        _machine("a3-megagpu-8g", "region-one-z", 208, _built_in("nvidia-h100-mega-80gb", 8), Optional[String]())
    )
    fake.add_machine_type(_n1(ZONE_C))
    fake.add_accelerator_type("nvidia-tesla-t4", _zone("region-one-z"), UInt32(4))
    var offers = _offers(fake, _list("on-demand", "spot"))
    assert_equal(len(offers), 6)
    for offer in offers:
        assert_true(offer.id.startswith("a2-highgpu-2g/"), offer.id)
        assert_true(offer.zone.value() != "region-one-z", offer.id)


def test_an_attachable_accelerator_offered_in_one_zone_only_offers_there() raises:
    """An N1 type in two zones, with the T4 offered only in the first and the
    V100 (at most two per machine) only in the second, has T4 offers of 1, 2 and
    4 in the first zone only and V100 offers of 1 and 2 in the second only, each
    stating the attached accelerator; without an allow list the N1 type has no
    offer of its own, and with one it has one in each zone."""
    var fake = FakeGce()
    fake.add_machine_type(_n1(ZONE_A))
    fake.add_machine_type(_n1(ZONE_B))
    fake.add_accelerator_type("nvidia-tesla-t4", _zone(ZONE_A), UInt32(4))
    fake.add_accelerator_type("nvidia-tesla-v100", _zone(ZONE_B), UInt32(2))
    var attached = _offers(fake, _list("on-demand"))
    assert_true(
        _is(
            _keys(attached),
            "n1-standard-8+nvidia-tesla-t4x1/on-demand@" + ZONE_A,
            "n1-standard-8+nvidia-tesla-t4x2/on-demand@" + ZONE_A,
            "n1-standard-8+nvidia-tesla-t4x4/on-demand@" + ZONE_A,
            "n1-standard-8+nvidia-tesla-v100x1/on-demand@" + ZONE_B,
            "n1-standard-8+nvidia-tesla-v100x2/on-demand@" + ZONE_B,
        )
    )
    var t4x2 = attached[1].accelerator.value().copy()
    assert_equal(t4x2.model.as_str(), "nvidia-tesla-t4")
    assert_equal(t4x2.count, UInt32(2))
    var listed = _answer(fake, _allowing(_list("on-demand"), _list("n1-standard-8"))).offers.copy()
    assert_true(
        _is(
            _keys(listed),
            "n1-standard-8/on-demand@" + ZONE_A,
            "n1-standard-8+nvidia-tesla-t4x1/on-demand@" + ZONE_A,
            "n1-standard-8+nvidia-tesla-t4x2/on-demand@" + ZONE_A,
            "n1-standard-8+nvidia-tesla-t4x4/on-demand@" + ZONE_A,
            "n1-standard-8/on-demand@" + ZONE_B,
            "n1-standard-8+nvidia-tesla-v100x1/on-demand@" + ZONE_B,
            "n1-standard-8+nvidia-tesla-v100x2/on-demand@" + ZONE_B,
        )
    )
    assert_false(Bool(listed[0].accelerator))


def main() raises:
    test_catalog_failure_is_an_error_not_an_empty_list()
    test_arch_is_stated_on_every_offer()
    test_an_offer_states_the_type_in_the_vocabulary()
    test_an_unknown_accelerator_name_passes_through_unchanged()
    test_an_accelerator_with_no_name_has_no_offer()
    test_one_offer_per_type_zone_and_provisioning_model()
    test_a_type_with_no_zone_has_no_offer()
    test_an_attachable_accelerator_offered_in_one_zone_only_offers_there()
    print("test_catalog: PASS")
