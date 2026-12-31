# =============================================================================
# test_catalog.mojo: the catalog against the in-memory account, the part that is
# about what the catalog reads, what fails it and in which order it answers: a
# failure is an error (never an empty or partial list), the quota reads, the
# allow list, the purchase options and the settings.
#
# The port of catalog_failure_is_an_error_not_an_empty_list,
# quota_is_read_into_the_offer_and_never_filters_it,
# a_failed_quota_read_keeps_the_offers_without_a_quota,
# the_allow_list_selects_and_the_default_is_gpu_types_only,
# the_purchase_finding_is_enforced, the_configured_block_length_reaches_the_port,
# offer_order_is_stable, fake_and_port_are_read_only and
# settings_are_checked_once_and_name_their_key
# (crates/js-provider-ec2/tests/catalog.rs). The rest of that file, the shape of
# one offer, is test_catalog_offers.mojo. an_error_is_classified_by_its_code is
# part of test_error.mojo and test_model.mojo. The conformance cases that read
# the catalog through the provider (a quota that failed is noted, the catalog
# shape) are part of the provider's tests. The Rust tests that read the log (a
# warning for an unknown GPU) have no Mojo counterpart: the log has no capture
# sink, and the same facts are asserted through `Machine.unknown_gpu`
# (test_translate.mojo) and `CatalogNote`.
#
# The API these tests assume (js_provider_ec2/catalog.mojo):
#   Ec2CatalogSettings.new(region: String, purchase: List[String],
#     allowed_instance_types: Optional[List[String]],
#     capacity_block_hours: Optional[UInt32]) raises SettingsError; region(self)
#     -> Region; purchase(self) -> List[PurchaseKind]; Copyable, Equatable.
#   CatalogNote(family: QuotaFamily, purchase: PurchaseKind, error: ApiError)
#     Equatable; CatalogAnswer(offers: List[Offer], notes: List[CatalogNote]).
#   Ec2Catalog[A: Ec2Api](api: A, settings: Ec2CatalogSettings), with
#     catalog(self) raises ProviderError -> CatalogAnswer: the message of the
#     error is the text of the `CallError` of the call that failed.
# FakeEc2 and its methods are as test_fake.mojo says; a `FakeEc2` copy shares the
# account, so the test keeps the fake and gives the catalog a copy.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Offer, ProviderError, Purchase, Quota, QuotaLimit

from js_provider_ec2.api import Action, PurchaseKind
from js_provider_ec2.catalog import CatalogAnswer, CatalogNote, Ec2Catalog, Ec2CatalogSettings
from js_provider_ec2.error import ApiError, SettingsError
from js_provider_ec2.fake import FakeEc2
from js_provider_ec2.model import (
    ArchName,
    BlockOffering,
    GpuInfo,
    InstanceType,
    InstanceTypeInfo,
    Region,
    VcpuQuota,
    Zone,
)
from js_provider_ec2.quota import QuotaFamily


comptime REGION = "region-one"
comptime ZONE_A = "region-one-a"
comptime ZONE_B = "region-one-b"
comptime ZONE_C = "region-one-c"


def _strs(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item)
    return out^


def _nvidia(name: String, count: UInt32, memory_mib: UInt64) -> GpuInfo:
    return GpuInfo(name=name, manufacturer="NVIDIA", count=count, memory_mib=memory_mib)


def _kind(name: String, vcpus: UInt32, arch: String, var gpus: List[GpuInfo]) -> InstanceTypeInfo:
    """An instance type of `vcpus` vCPUs and 4 GiB per vCPU on `arch`."""
    var arches = List[ArchName]()
    arches.append(ArchName(arch))
    return InstanceTypeInfo(
        name=InstanceType(name),
        vcpus=vcpus,
        memory_mib=UInt64(vcpus) * 4096,
        architectures=arches^,
        gpus=gpus^,
        instance_storage_gb=Optional[UInt64](),
        bare_metal=False,
    )


def _one_gpu(gpu: GpuInfo) -> List[GpuInfo]:
    var out = List[GpuInfo]()
    out.append(gpu.copy())
    return out^


def _a100_type(name: String) -> InstanceTypeInfo:
    """A P-family type with eight 40 GiB A100s, the shape of the p4d row."""
    var info = _kind(name, 96, "x86_64", _one_gpu(_nvidia("A100", 8, 40960)))
    info.instance_storage_gb = Optional[UInt64](8000)
    return info^


def _grace_type(name: String) -> InstanceTypeInfo:
    """A Grace-class type: `arm64`, four GPUs. The GPU name is made up, so it
    passes through."""
    return _kind(name, 144, "arm64", _one_gpu(_nvidia("Sample Grace", 4, 196608)))


def _settings(purchase: List[String]) raises -> Ec2CatalogSettings:
    return Ec2CatalogSettings.new(REGION, purchase, Optional[List[String]](), Optional[UInt32](24))


def _allowing(purchase: List[String], names: List[String]) raises -> Ec2CatalogSettings:
    return Ec2CatalogSettings.new(REGION, purchase, Optional[List[String]](names.copy()), Optional[UInt32](24))


def _catalog(fake: FakeEc2, settings: Ec2CatalogSettings) raises -> CatalogAnswer:
    return Ec2Catalog[FakeEc2](fake.copy(), settings.copy()).catalog()


def _offers(fake: FakeEc2, purchase: List[String]) raises -> List[Offer]:
    return _catalog(fake, _settings(purchase)).offers.copy()


def _failure(fake: FakeEc2, settings: Ec2CatalogSettings) -> Optional[ProviderError]:
    try:
        _ = Ec2Catalog[FakeEc2](fake.copy(), settings.copy()).catalog()
    except e:
        return Optional[ProviderError](e^)
    return Optional[ProviderError]()


def _failure_text(fake: FakeEc2, settings: Ec2CatalogSettings) -> String:
    var found = _failure(fake, settings)
    if not found:
        return "no failure"
    return String(found.value())


def _priced() -> FakeEc2:
    """A fake with one A100 type offered in every zone, priced on demand and on
    spot in each."""
    var fake = FakeEc2()
    fake.add_instance_type(_a100_type("p9.24xlarge"))
    var zones: List[String] = [ZONE_A, ZONE_B, ZONE_C]
    for zone in zones:
        fake.add_zone_offering("p9.24xlarge", zone)
        fake.add_spot_price("p9.24xlarge", zone, "9.8")
    fake.add_on_demand_price("p9.24xlarge", "32.7726")
    return fake^


def _block(id: String, kind: String, zone: String, count: UInt32, fee: String) -> BlockOffering:
    """A block of `count` instances of `kind` in `zone` for a day at `fee`
    dollars."""
    return BlockOffering(
        id=id,
        instance_type=InstanceType(kind),
        zone=Zone(zone),
        instance_count=count,
        start_unix_seconds=1_800_000_000,
        duration_minutes=24 * 60,
        upfront_fee=fee,
        currency="USD",
    )


def _same(a: List[Offer], b: List[Offer]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _ids(offers: List[Offer]) -> List[String]:
    var out = List[String]()
    for offer in offers:
        out.append(offer.id)
    return out^


def _count(fake: FakeEc2, action: Action) -> Int:
    var n = 0
    for call in fake.calls():
        if call.action == action:
            n += 1
    return n


def _refused(purchase: List[String], hours: Optional[UInt32]) -> Optional[SettingsError]:
    try:
        _ = Ec2CatalogSettings.new(REGION, purchase, Optional[List[String]](), hours)
    except e:
        return Optional[SettingsError](e^)
    return Optional[SettingsError]()


def _refused_region(region: String) -> Optional[SettingsError]:
    try:
        _ = Ec2CatalogSettings.new(region, _strs("spot"), Optional[List[String]](), Optional[UInt32]())
    except e:
        return Optional[SettingsError](e^)
    return Optional[SettingsError]()


def test_a_failed_read_fails_the_whole_catalog_naming_the_action_and_the_code() raises:
    """A failure of each read the catalog cannot do without (instance types,
    zone offerings, the on-demand and spot prices, the Capacity Block
    offerings), made to fail in turn with a throttle and then a denial, fails
    the whole catalog with an error naming the action and the cloud's code; the
    catalog that follows is whole again, so the failure is not the last good
    catalog and a good call before it does not stand in. It catches a failure
    collapsed to an empty list or to a partial answer."""
    var fake = _priced()
    fake.add_block_offering(_block("cb-1", "p9.24xlarge", ZONE_A, 1, "100"))
    var all = _settings(_strs("on-demand", "spot", "capacity-block"))
    assert_equal(len(_catalog(fake, all).offers), 7)
    var actions = List[Action]()
    actions.append(Action.DescribeInstanceTypes())
    actions.append(Action.DescribeInstanceTypeOfferings())
    actions.append(Action.GetProducts())
    actions.append(Action.DescribeSpotPriceHistory())
    actions.append(Action.DescribeCapacityBlockOfferings())
    var codes: List[String] = ["RequestLimitExceeded", "UnauthorizedOperation"]
    var kinds: List[String] = ["throttled", "denied"]
    for action in actions:
        for i in range(2):
            fake.fail_next(action, ApiError.answered(codes[i]))
            assert_equal(_failure_text(fake, all), String(action) + " failed: " + kinds[i] + " (" + codes[i] + ")")
            assert_equal(len(_catalog(fake, all).offers), 7)


def test_every_kind_of_failure_is_an_error_with_its_own_words() raises:
    """A transport failure, an unreadable answer, an incomplete one and a
    refusal each fail the catalog with the action and the words of that
    failure, by exact equality. It catches a kind of failure that is read as
    an empty answer."""
    var fake = _priced()
    var all = _settings(_strs("on-demand", "spot"))
    var errors = List[ApiError]()
    errors.append(ApiError.Transport("timed out"))
    errors.append(ApiError.Unreadable("no list"))
    errors.append(ApiError.Incomplete())
    errors.append(ApiError.answered("InternalError"))
    var texts: List[String] = [
        "cannot talk to the cloud: timed out",
        "the answer cannot be read: no list",
        "the answer is not complete",
        "refused (InternalError)",
    ]
    for i in range(len(texts)):
        fake.fail_next(Action.DescribeInstanceTypeOfferings(), errors[i].copy())
        assert_equal(_failure_text(fake, all), "DescribeInstanceTypeOfferings failed: " + texts[i])


def test_a_block_priced_in_another_currency_is_an_answer_that_cannot_be_read() raises:
    """A Capacity Block offering priced in another currency fails the catalog
    as unreadable, naming the call and the offering. It catches a fee read as
    dollars whatever its currency."""
    var foreign = _priced()
    var offering = _block("cb-2", "p9.24xlarge", ZONE_A, 1, "100")
    offering.currency = "EUR"
    foreign.add_block_offering(offering^)
    assert_equal(
        _failure_text(foreign, _settings(_strs("capacity-block"))),
        'DescribeCapacityBlockOfferings failed: the answer cannot be read: capacity block cb-2 is priced in "EUR", not USD',
    )


def test_an_account_empty_on_purpose_answers_an_empty_catalog() raises:
    """An account with nothing in it answers an empty catalog with no note: an
    empty answer is an answer when the cloud said it."""
    var empty = FakeEc2()
    var answer = _catalog(empty, _settings(_strs("on-demand", "spot", "capacity-block")))
    assert_equal(len(answer.offers), 0)
    assert_equal(len(answer.notes), 0)


def test_quota_is_read_into_the_offer_and_never_filters_it() raises:
    """A vCPU limit smaller than the type's vCPUs leaves the offer listed and
    available with that limit in its quota; the on-demand and spot offers of
    one type carry their own quotas; two types of one quota family read it
    once; a family with no quota entry leaves the offers without one and no
    note; a type of no quota family reads none. It catches a quota that
    removes or marks an offer, or one number shared by the two purchase
    options."""
    var fake = _priced()
    fake.add_instance_type(_a100_type("p9.48xlarge"))
    fake.add_zone_offering("p9.48xlarge", ZONE_A)
    fake.add_instance_type(_kind("g9.xlarge", 4, "x86_64", _one_gpu(_nvidia("T4", 1, 16384))))
    fake.add_zone_offering("g9.xlarge", ZONE_A)
    fake.add_instance_type(_kind("q9.large", 2, "x86_64", List[GpuInfo]()))
    fake.add_zone_offering("q9.large", ZONE_A)
    fake.set_quota(QuotaFamily.P, PurchaseKind.OnDemand, VcpuQuota(limit=48, in_use=Optional[UInt32](8)))
    fake.set_quota(QuotaFamily.P, PurchaseKind.Spot, VcpuQuota(limit=32, in_use=Optional[UInt32]()))
    var names = _strs("p9.24xlarge", "p9.48xlarge", "g9.xlarge", "q9.large")
    var answer = _catalog(fake, _allowing(_strs("on-demand", "spot"), names))
    assert_equal(len(answer.notes), 0)
    var on_demand = Quota(
        vcpus=Optional[QuotaLimit](QuotaLimit(limit=48, in_use=Optional[UInt32](8))), accelerators=None
    )
    var spot = Quota(
        vcpus=Optional[QuotaLimit](QuotaLimit(limit=32, in_use=Optional[UInt32]())), accelerators=None
    )
    var seen = 0
    for offer in answer.offers:
        assert_true(offer.available)
        if offer.id == "p9.24xlarge/on-demand" or offer.id == "p9.48xlarge/on-demand":
            assert_true(offer.quota.value() == on_demand, offer.id)
            seen += 1
        elif offer.id == "p9.24xlarge/spot":
            assert_true(offer.quota.value() == spot, offer.id)
            seen += 1
        elif offer.id == "p9.48xlarge/spot":
            assert_true(offer.quota.value() == spot, offer.id)
            seen += 1
        else:
            assert_false(Bool(offer.quota), offer.id)
    assert_equal(seen, 3 + 1 + 3 + 1)
    assert_equal(len(answer.offers), 12)
    assert_equal(_count(fake, Action.GetServiceQuota()), 4)


def test_a_failed_quota_read_keeps_the_offers_without_a_quota() raises:
    """When only the quota reads fail the catalog is still whole: every offer
    is listed with no quota, and each failed read is a note naming its family,
    purchase option and error, in the order the reads were made. It catches a
    quota failure that empties or fails the catalog, or one that is dropped in
    silence."""
    var fake = _priced()
    fake.set_quota(QuotaFamily.P, PurchaseKind.OnDemand, VcpuQuota(limit=1, in_use=Optional[UInt32]()))
    var throttled = ApiError.answered("TooManyRequestsException")
    fake.fail_always(Action.GetServiceQuota(), throttled.copy())
    var answer = _catalog(fake, _settings(_strs("on-demand", "spot")))
    assert_equal(len(answer.offers), 6)
    for offer in answer.offers:
        assert_false(Bool(offer.quota), offer.id)
    assert_equal(len(answer.notes), 2)
    assert_true(answer.notes[0] == CatalogNote(QuotaFamily.P, PurchaseKind.OnDemand, throttled.copy()))
    assert_true(answer.notes[1] == CatalogNote(QuotaFamily.P, PurchaseKind.Spot, throttled.copy()))
    assert_true(answer.notes[0] != answer.notes[1])


def test_the_allow_list_selects_and_the_default_is_gpu_types_only() raises:
    """With an allow list of two types exactly those appear, a CPU type among
    them, and a listed type the region lacks adds nothing; with no allow list
    only the types with a GPU appear. It catches an allow list ignored, or a
    default that lists every type."""
    var fake = FakeEc2()
    var infos = List[InstanceTypeInfo]()
    infos.append(_kind("g9.one", 4, "x86_64", _one_gpu(_nvidia("T4", 1, 16384))))
    infos.append(_kind("g9.two", 8, "x86_64", _one_gpu(_nvidia("T4", 2, 16384))))
    infos.append(_kind("c9.one", 2, "x86_64", List[GpuInfo]()))
    infos.append(_kind("c9.two", 4, "arm64", List[GpuInfo]()))
    for info in infos:
        fake.add_zone_offering(info.name.as_str(), ZONE_A)
        fake.add_instance_type(info.copy())
    var listed = _ids(_catalog(fake, _allowing(_strs("on-demand"), _strs("g9.one", "c9.one", "x9.absent"))).offers)
    assert_equal(len(listed), 2)
    assert_equal(listed[0], "c9.one/on-demand")
    assert_equal(listed[1], "g9.one/on-demand")
    var default = _ids(_offers(fake, _strs("on-demand")))
    assert_equal(len(default), 2)
    assert_equal(default[0], "g9.one/on-demand")
    assert_equal(default[1], "g9.two/on-demand")


def test_a_type_sold_only_as_a_capacity_block_has_block_offers_with_terms() raises:
    """A type sold only as a Capacity Block (no zone offering, no on-demand
    price) has capacity-block offers, one per offering, in zone then id order,
    with the offering's terms and its upfront fee spread over its instance
    hours (209 cents for the fee 100.005 over two instances for a day, 20000
    for 86400 over 18), and no quota and no quota read, when `purchase` lists
    `capacity-block`; an offering of a type the account does not list adds
    nothing. It catches a block priced as a lump, or a quota read for a
    block."""
    var fake = FakeEc2()
    fake.add_instance_type(_grace_type("p9e-sample.36xlarge"))
    fake.add_block_offering(_block("cb-b", "p9e-sample.36xlarge", ZONE_B, 18, "86400"))
    fake.add_block_offering(_block("cb-a", "p9e-sample.36xlarge", ZONE_B, 2, "100.005"))
    fake.add_block_offering(_block("cb-x", "p9.unknown", ZONE_A, 1, "1"))
    fake.set_quota(QuotaFamily.P, PurchaseKind.OnDemand, VcpuQuota(limit=1, in_use=Optional[UInt32]()))
    var answer = _catalog(fake, _settings(_strs("on-demand", "spot", "capacity-block")))
    assert_equal(len(answer.notes), 0)
    assert_equal(len(answer.offers), 2)
    var first = answer.offers[0].copy()
    assert_equal(first.id, "p9e-sample.36xlarge/capacity-block/cb-a")
    assert_equal(first.price_cents_per_hour.value(), UInt64(209))
    assert_equal(first.block.value().offering, "cb-a")
    assert_equal(first.block.value().start_unix_seconds, UInt64(1_800_000_000))
    assert_equal(first.block.value().duration_minutes, UInt64(24 * 60))
    assert_equal(first.block.value().upfront_cents, UInt64(10001))
    assert_equal(first.block.value().instances, UInt32(2))
    var second = answer.offers[1].copy()
    assert_equal(second.id, "p9e-sample.36xlarge/capacity-block/cb-b")
    assert_equal(second.price_cents_per_hour.value(), UInt64(20000))
    assert_equal(second.block.value().upfront_cents, UInt64(8_640_000))
    assert_equal(second.block.value().instances, UInt32(18))
    for offer in answer.offers:
        assert_true(offer.purchase.value() == Purchase.CapacityBlock())
        assert_false(Bool(offer.quota))
        assert_equal(offer.arch, "arm64")
    assert_equal(_count(fake, Action.GetServiceQuota()), 0)


def test_a_catalog_without_capacity_block_reads_no_offering() raises:
    """When `purchase` does not list `capacity-block` the type sold only as a
    block has no offer and the offerings are not read. It catches an unlisted
    option offered, or a read that is made for nothing."""
    var fake = FakeEc2()
    fake.add_instance_type(_grace_type("p9e-sample.36xlarge"))
    fake.add_block_offering(_block("cb-a", "p9e-sample.36xlarge", ZONE_B, 2, "100.005"))
    assert_equal(len(_offers(fake, _strs("on-demand", "spot"))), 0)
    assert_equal(_count(fake, Action.DescribeCapacityBlockOfferings()), 0)


def test_the_settings_refuse_an_option_the_provider_does_not_sell_and_a_block_without_a_length() raises:
    """The settings refuse an option the provider does not sell, naming it,
    and `capacity-block` with no length or a length of zero. It catches an
    unsupported value accepted."""
    var reserved = _refused(_strs("reserved"), Optional[UInt32]())
    assert_true(reserved.value() == SettingsError.Purchase("reserved"))
    var none = _refused(_strs("capacity-block"), Optional[UInt32]())
    assert_true(none.value() == SettingsError.BlockHours())
    var zero = _refused(_strs("capacity-block"), Optional[UInt32](0))
    assert_true(zero.value() == SettingsError.BlockHours())


def test_the_configured_block_length_reaches_the_port() raises:
    """The block length the settings name (`capacity_block_hours`) is the
    length the catalog asks `DescribeCapacityBlockOfferings` for: 48 hours,
    then 24 for a catalog set to 24. It catches a length that is fixed,
    defaulted, or not passed to the port."""
    var fake = _priced()
    var hours: List[UInt32] = [48, 24]
    for h in hours:
        var blocks = Ec2CatalogSettings.new(REGION, _strs("capacity-block"), Optional[List[String]](), Optional[UInt32](h))
        _ = _catalog(fake, blocks)
    var asked = fake.block_hours_asked()
    assert_equal(len(asked), 2)
    assert_equal(asked[0], UInt32(48))
    assert_equal(asked[1], UInt32(24))


def _ordered(forward: Bool) -> FakeEc2:
    """The fake of the ordering test, its answers added in the order `forward`
    says."""
    var fake = FakeEc2()
    var types = List[InstanceTypeInfo]()
    types.append(_a100_type("p9.24xlarge"))
    types.append(_grace_type("p9e-sample.36xlarge"))
    var names = List[String]()
    var zones = List[String]()
    var type_names: List[String] = ["p9.24xlarge", "p9e-sample.36xlarge"]
    var zone_names: List[String] = [ZONE_A, ZONE_B, ZONE_C]
    for name in type_names:
        for zone in zone_names:
            names.append(name)
            zones.append(zone)
    var blocks = List[BlockOffering]()
    blocks.append(_block("cb-2", "p9e-sample.36xlarge", ZONE_B, 1, "10"))
    blocks.append(_block("cb-1", "p9e-sample.36xlarge", ZONE_B, 1, "10"))
    blocks.append(_block("cb-3", "p9e-sample.36xlarge", ZONE_A, 1, "10"))
    if not forward:
        types.reverse()
        names.reverse()
        zones.reverse()
        blocks.reverse()
    for info in types:
        fake.add_instance_type(info.copy())
    for i in range(len(names)):
        fake.add_zone_offering(names[i], zones[i])
        fake.add_spot_price(names[i], zones[i], "1.25")
    for offering in blocks:
        fake.add_block_offering(offering.copy())
    fake.add_on_demand_price("p9.24xlarge", "3")
    fake.add_on_demand_price("p9e-sample.36xlarge", "9")
    return fake^


def test_offer_order_is_stable() raises:
    """The same answers in another order give an identical offer list, and the
    order is instance type, zone, the configured purchase order, then
    offering; a type listed twice gives its offers once. It catches an order
    that depends on the API's page order."""
    var purchase = _strs("spot", "capacity-block", "on-demand")
    var one = _offers(_ordered(True), purchase)
    var other = _offers(_ordered(False), purchase)
    assert_true(_same(one, other))
    var want: List[String] = [
        "p9.24xlarge/spot@" + ZONE_A,
        "p9.24xlarge/on-demand@" + ZONE_A,
        "p9.24xlarge/spot@" + ZONE_B,
        "p9.24xlarge/on-demand@" + ZONE_B,
    ]
    for i in range(len(want)):
        assert_equal(one[i].id + "@" + one[i].zone.value(), want[i])
    var zone_b = List[String]()
    for offer in one:
        if offer.id.startswith("p9e") and offer.zone.value() == ZONE_B:
            zone_b.append(offer.id)
    var want_b: List[String] = [
        "p9e-sample.36xlarge/spot",
        "p9e-sample.36xlarge/capacity-block/cb-1",
        "p9e-sample.36xlarge/capacity-block/cb-2",
        "p9e-sample.36xlarge/on-demand",
    ]
    assert_equal(len(zone_b), len(want_b))
    for i in range(len(want_b)):
        assert_equal(zone_b[i], want_b[i])
    var twice = _ordered(True)
    twice.add_instance_type(_a100_type("p9.24xlarge"))
    assert_true(_same(_offers(twice, purchase), one))


def _reads_only(action: Action) -> Bool:
    var readers = List[Action]()
    readers.append(Action.DescribeInstanceTypes())
    readers.append(Action.DescribeInstanceTypeOfferings())
    readers.append(Action.GetProducts())
    readers.append(Action.DescribeSpotPriceHistory())
    readers.append(Action.GetServiceQuota())
    readers.append(Action.DescribeCapacityBlockOfferings())
    readers.append(Action.DescribeInstances())
    readers.append(Action.DescribeCapacityReservations())
    for reader in readers:
        if reader == action:
            return True
    return False


def test_a_full_catalog_only_reads_each_call_once_in_the_configured_region() raises:
    """A full catalog (every purchase option, quotas) makes only calls that
    read, each once except the quota (one per family and option), all in the
    configured region, in a fixed order, and no write action is a reader. It
    catches a write call added to the port without notice, or a call to
    another region."""
    var fake = _priced()
    fake.add_block_offering(_block("cb-1", "p9.24xlarge", ZONE_A, 1, "1"))
    _ = _catalog(fake, _settings(_strs("on-demand", "spot", "capacity-block")))
    var calls = fake.calls()
    for call in calls:
        assert_true(_reads_only(call.action))
        assert_equal(call.region.as_str(), REGION)
    assert_false(_reads_only(Action.RunInstances()))
    assert_false(_reads_only(Action.TerminateInstances()))
    assert_false(_reads_only(Action.PurchaseCapacityBlock()))
    assert_true(_reads_only(Action.DescribeCapacityReservations()))
    var want: List[String] = [
        "DescribeInstanceTypes",
        "DescribeInstanceTypeOfferings",
        "GetProducts",
        "DescribeSpotPriceHistory",
        "DescribeCapacityBlockOfferings",
        "GetServiceQuota",
        "GetServiceQuota",
    ]
    assert_equal(len(calls), len(want))
    for i in range(len(want)):
        assert_equal(calls[i].action.name(), want[i])


def test_a_region_that_is_not_a_code_is_refused_by_the_settings() raises:
    """A region that is empty, upper case, with an underscore or 33 characters
    long is refused as `SettingsError.Region`; one of 30 characters is kept and
    reads back as given. It catches a region rewritten or let through."""
    var bad: List[String] = ["", "Region-One", "region_one", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"]
    for region in bad:
        var refused = _refused_region(region)
        assert_true(Bool(refused), region)
        assert_true(refused.value() == SettingsError.Region(), region)
    var long = String("a1-a1-a1-a1-a1-a1-a1-a1-a1-a1-")
    var kept = Ec2CatalogSettings.new(long, _strs("spot"), Optional[List[String]](), Optional[UInt32]())
    assert_equal(kept.region().as_str(), long)


def test_a_purchase_list_is_kept_in_order_and_checked_once() raises:
    """An empty purchase list is refused as no purchase; an option listed
    twice is refused naming it; the options of a good list are kept in the
    order given; a block length is kept only when `capacity-block` is listed
    (no offering is read otherwise). It catches a list that is reordered,
    deduplicated in silence, or a length that survives without its option."""
    var empty = _refused(List[String](), Optional[UInt32]())
    assert_true(empty.value() == SettingsError.NoPurchase())
    var twice = _refused(_strs("spot", "on-demand", "spot"), Optional[UInt32]())
    assert_true(twice.value() == SettingsError.PurchaseTwice("spot"))
    var kept = Ec2CatalogSettings.new(REGION, _strs("spot", "on-demand"), Optional[List[String]](), Optional[UInt32](24))
    var purchase = kept.purchase()
    assert_equal(len(purchase), 2)
    assert_true(purchase[0] == PurchaseKind.Spot)
    assert_true(purchase[1] == PurchaseKind.OnDemand)
    assert_equal(kept.region().as_str(), REGION)
    assert_true(kept.region() == Region.new(REGION))
    var fake = _priced()
    fake.add_block_offering(_block("cb-1", "p9.24xlarge", ZONE_A, 1, "1"))
    for offer in _catalog(fake, kept).offers:
        assert_false(Bool(offer.block))
    assert_equal(_count(fake, Action.DescribeCapacityBlockOfferings()), 0)


def main() raises:
    test_a_failed_read_fails_the_whole_catalog_naming_the_action_and_the_code()
    test_every_kind_of_failure_is_an_error_with_its_own_words()
    test_a_block_priced_in_another_currency_is_an_answer_that_cannot_be_read()
    test_an_account_empty_on_purpose_answers_an_empty_catalog()
    test_quota_is_read_into_the_offer_and_never_filters_it()
    test_a_failed_quota_read_keeps_the_offers_without_a_quota()
    test_the_allow_list_selects_and_the_default_is_gpu_types_only()
    test_a_type_sold_only_as_a_capacity_block_has_block_offers_with_terms()
    test_a_catalog_without_capacity_block_reads_no_offering()
    test_the_settings_refuse_an_option_the_provider_does_not_sell_and_a_block_without_a_length()
    test_the_configured_block_length_reaches_the_port()
    test_offer_order_is_stable()
    test_a_full_catalog_only_reads_each_call_once_in_the_configured_region()
    test_a_region_that_is_not_a_code_is_refused_by_the_settings()
    test_a_purchase_list_is_kept_in_order_and_checked_once()
    print("test_catalog: PASS")
