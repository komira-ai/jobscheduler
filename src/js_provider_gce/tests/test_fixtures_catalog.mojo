# =============================================================================
# test_fixtures_catalog.mojo: the catalog side of the documented answers: the
# machine types, accelerator types, region quotas and SKUs of the Compute
# Engine and Cloud Billing APIs, one file each in tests/fixtures/api, read by
# the package's own client and catalog.
#
# The port of the eight tests of crates/js-provider-gce/tests/fixtures_parse/
# catalog.rs. The files are written from the providers' published response
# shapes, not captured from an account (tests/fixtures/README.md says so per
# file). The scripted transport of the Rust crate is a server on the loopback
# address (port 0) that answers each route with the bytes of one file; the
# public `HttpGce` sends each call and parses the file with the code that parses
# a live answer. Nothing here copies a parser. See test_credential.mojo for the
# API, test_http_catalog.mojo and test_http_prices.mojo for the requests (the
# query of an aggregated list is `maxResults=500` and `pageToken`, with no
# partial-success flag).
#
# Catches: a page token read from the wrong key, a page dropped from the merge,
# a unit changed on the way to the record, a warning scope read as a list or a
# failure, a zone read from the wrong form, a limit read as a name, a float left
# as a float, a usage dropped, a SKU of another region kept, a commitment read
# as on demand, the wrong tier read, a page lost, a fixture edited to a unit the
# arithmetic does not handle, a memory price taken per MiB instead of per GiB,
# truncation in place of rounding up, a price lost on the way to the offer, a
# MiB read as bytes, an architecture lost, and the quota of the wrong metric.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from json import parse_json_value

from js_provider_lambdalabs.loopback import ServerLeg

from js_elastic import Offer, PriceUnit, Purchase, Quota, QuotaLimit

from js_provider_gce.catalog import CatalogAnswer, GceCatalog, GceCatalogSettings
from js_provider_gce.credential import Credentials, TokenTime
from js_provider_gce.http_gce import Endpoints, HttpGce
from js_provider_gce.log import GceLog
from js_provider_gce.loopback import Ask, Asked, CannedServer, Reply, Seen, ask
from js_provider_gce.model import (
    AcceleratorTypeInfo,
    AcceleratorTypeName,
    ArchName,
    AttachedAccelerator,
    MachineTypeInfo,
    MachineTypeName,
    Money,
    PricedItem,
    Project,
    QuotaMetric,
    Region,
    SeriesName,
    SkuPrice,
    UsageType,
    Zone,
)

comptime _DIR: String = "src/js_provider_gce/tests/fixtures/api/"
comptime _TOKEN_ROUTE = "GET /computeMetadata/v1/instance/service-accounts/default/token"
comptime _COMPUTE = "/compute/v1/projects/example-project"
comptime _TYPES = "/compute/v1/projects/example-project/aggregated/machineTypes?maxResults=500"
comptime _ACCELERATORS = "/compute/v1/projects/example-project/aggregated/acceleratorTypes?maxResults=500"
comptime _REGION = "/compute/v1/projects/example-project/regions/us-central1"
comptime _SKUS = "/v1/services/6F81-5844-456A/skus?currencyCode=USD&pageSize=5000"
comptime _PAGE_1 = "EXAMPLE-PAGE-TOKEN-1"
comptime _PAGE_2 = "EXAMPLE-PAGE-TOKEN-2"
comptime _PROJECT = "example-project"
comptime _ZONE_A = "us-central1-a"
comptime _ZONE_B = "us-central1-b"
comptime _ZONE_F = "us-central1-f"
comptime _NOW: Int64 = 1_793_836_800 + 3_661
comptime _PATIENT_MS: Int = 30000


def _fixture(name: String) raises -> String:
    with open(_DIR + name, "r") as f:
        return f.read()


def _project() raises -> Project:
    return Project.new(_PROJECT)


def _zone(name: String) raises -> Zone:
    return Zone.new(name)


def _region() raises -> Region:
    return _zone(_ZONE_A).region()


def _json(body: String) -> Reply:
    return Reply.json(200, body)


def _server() raises -> CannedServer:
    """A server for the token and for every route the catalog reads, each
    answered with its fixture."""
    var server = CannedServer.plain()
    var token = '{"access_token":"example-access-token","expires_in":3600,"token_type":"Bearer"}'
    server.on(_TOKEN_ROUTE, Reply.json(200, token))
    server.on("GET " + _TYPES, _json(_fixture("machine_types_aggregated_page1.json")))
    server.on("GET " + _TYPES + "&pageToken=" + _PAGE_1, _json(_fixture("machine_types_aggregated_page2.json")))
    server.on("GET " + _ACCELERATORS, _json(_fixture("accelerator_types_aggregated.json")))
    server.on("GET " + _REGION, _json(_fixture("regions_get_us_central1.json")))
    server.on("GET " + _SKUS, _json(_fixture("billing_skus_page1.json")))
    server.on("GET " + _SKUS + "&pageToken=" + _PAGE_2, _json(_fixture("billing_skus_page2.json")))
    return server^


def _client(server: CannedServer) raises -> HttpGce:
    return HttpGce.new(
        Credentials.metadata_at(String("127.0.0.1:", Int(server.port()))),
        Endpoints.at("127.0.0.1", server.port()),
        _PATIENT_MS,
        TokenTime.manual(_NOW),
    )


def _api_targets(server: CannedServer) -> List[String]:
    """The targets of the requests to the APIs, in order."""
    var out = List[String]()
    for seen in server.seen():
        if seen.target.startswith("/compute/") or seen.target.startswith("/v1/"):
            out.append(seen.target)
    return out^


def _info(
    name: String, zone: String, vcpus: UInt32, memory_mib: UInt64, gpu: String, count: UInt32, arch: String
) raises -> MachineTypeInfo:
    """A machine type; `gpu` names its one built-in accelerator type, or none;
    `arch` is the stated architecture, or none."""
    var accelerators = List[AttachedAccelerator]()
    if gpu != "":
        accelerators.append(AttachedAccelerator(type_name=AcceleratorTypeName(gpu), count=count))
    var stated = Optional[ArchName]()
    if arch != "":
        stated = Optional[ArchName](ArchName(arch))
    return MachineTypeInfo(
        name=MachineTypeName(name),
        zone=_zone(zone),
        vcpus=vcpus,
        memory_mib=memory_mib,
        accelerators=accelerators^,
        arch=stated^,
    )


def _sorted(var rows: List[MachineTypeInfo]) -> List[MachineTypeInfo]:
    """`rows` ordered by name and zone, which is not the order the cloud lists
    them in."""
    for i in range(1, len(rows)):
        var j = i
        while j > 0 and (
            rows[j].name.as_str() < rows[j - 1].name.as_str()
            or (rows[j].name.as_str() == rows[j - 1].name.as_str() and rows[j].zone.as_str() < rows[j - 1].zone.as_str())
        ):
            var moved = rows[j].copy()
            rows[j] = rows[j - 1].copy()
            rows[j - 1] = moved^
            j -= 1
    return rows^


def test_machine_types_in_two_pages_are_merged_and_read_field_by_field() raises:
    """`machineTypes.aggregatedList` over the two fixture pages is two requests
    (the second carrying the first page's token), the rows of both pages are
    merged, and each row is read field by field: the name, the zone, the vCPUs,
    the memory in MiB (`memoryMb`), the built-in accelerators and the stated
    architecture (an A2 states `X86_64`, a T2A `ARM64`, an N1 none); the scope
    of a zone nobody asked for is not read."""
    var server = _server()
    var zones = List[Zone]()
    zones.append(_zone(_ZONE_A))
    zones.append(_zone(_ZONE_B))
    var got = ask(server, _client(server), Ask.machine_types(_project(), zones))
    assert_false(Bool(got.error))
    var rows = _sorted(got.machine_types.copy())
    var a100 = "nvidia-tesla-a100"
    var expected = List[MachineTypeInfo]()
    expected.append(_info("a2-highgpu-1g", _ZONE_A, 12, 87040, a100, 1, "X86_64"))
    expected.append(_info("a2-highgpu-1g", _ZONE_B, 12, 87040, a100, 1, "X86_64"))
    expected.append(_info("n1-standard-4", _ZONE_A, 4, 15360, "", 0, ""))
    expected.append(_info("n1-standard-4", _ZONE_B, 4, 15360, "", 0, ""))
    expected.append(_info("t2a-standard-4", _ZONE_B, 4, 16384, "", 0, "ARM64"))
    assert_equal(len(rows), len(expected))
    for i in range(len(expected)):
        assert_true(rows[i] == expected[i], rows[i].name.as_str() + " in " + rows[i].zone.as_str())
    var targets = _api_targets(server)
    assert_equal(len(targets), 2)
    assert_equal(targets[0], _TYPES)
    assert_equal(targets[1], _TYPES + "&pageToken=" + _PAGE_1)


def test_a_zone_whose_scope_holds_only_a_warning_has_no_machine_types() raises:
    """A requested zone whose scope holds only a `NO_RESULTS_ON_PAGE` warning
    has no rows and no error, on every page."""
    var server = _server()
    var zones = List[Zone]()
    zones.append(_zone(_ZONE_F))
    var got = ask(server, _client(server), Ask.machine_types(_project(), zones))
    assert_false(Bool(got.error))
    assert_equal(len(got.machine_types), 0)
    assert_equal(len(_api_targets(server)), 2)


def _accelerator(name: String, zone: String, max: UInt32) raises -> AcceleratorTypeInfo:
    return AcceleratorTypeInfo(
        name=AcceleratorTypeName(name), zone=_zone(zone), max_per_instance=max
    )


def test_accelerator_types_are_read_from_their_zone_urls() raises:
    """`acceleratorTypes.aggregatedList` reads each type's name, its zone (a URL
    in this answer) and `maximumCardsPerInstance`, and skips the warning-only
    scope of a requested zone."""
    var server = _server()
    var zones = List[Zone]()
    zones.append(_zone(_ZONE_A))
    zones.append(_zone(_ZONE_B))
    zones.append(_zone(_ZONE_F))
    var got = ask(server, _client(server), Ask.accelerator_types(_project(), zones))
    assert_false(Bool(got.error))
    assert_equal(len(got.accelerator_types), 3)
    assert_true(got.accelerator_types[0] == _accelerator("nvidia-tesla-a100", _ZONE_A, 16))
    assert_true(got.accelerator_types[1] == _accelerator("nvidia-tesla-t4", _ZONE_A, 4))
    assert_true(got.accelerator_types[2] == _accelerator("nvidia-tesla-t4", _ZONE_B, 4))
    var targets = _api_targets(server)
    assert_equal(len(targets), 1)
    assert_equal(targets[0], _ACCELERATORS)


def _quota(metric: String, limit: UInt64, usage: UInt64) -> QuotaMetric:
    return QuotaMetric(metric=metric, limit=limit, usage=Optional[UInt64](usage))


def test_region_quotas_are_read_as_whole_numbers() raises:
    """`regions.get` is one request to the region and every quota is read with
    its metric, its limit and its usage as whole numbers, though the answer
    writes them with a fraction of zero (`24.0`)."""
    var server = _server()
    var got = ask(server, _client(server), Ask.region_quotas(_project(), _region()))
    assert_false(Bool(got.error))
    var expected = List[QuotaMetric]()
    expected.append(_quota("CPUS", 24, 4))
    expected.append(_quota("PREEMPTIBLE_CPUS", 0, 0))
    expected.append(_quota("DISKS_TOTAL_GB", 4096, 100))
    expected.append(_quota("N2_CPUS", 24, 0))
    expected.append(_quota("NVIDIA_T4_GPUS", 4, 0))
    expected.append(_quota("PREEMPTIBLE_NVIDIA_T4_GPUS", 2, 0))
    expected.append(_quota("NVIDIA_A100_GPUS", 8, 1))
    expected.append(_quota("PREEMPTIBLE_NVIDIA_A100_GPUS", 16, 0))
    assert_equal(len(got.quotas), len(expected))
    for i in range(len(expected)):
        assert_true(got.quotas[i] == expected[i], expected[i].metric)
    var targets = _api_targets(server)
    assert_equal(len(targets), 1)
    assert_equal(targets[0], _REGION)


def _price(var item: PricedItem, usage: UsageType, units: String, nanos: Int32) -> SkuPrice:
    return SkuPrice(item=item^, usage=usage, unit_price=Money(currency="USD", units=units, nanos=nanos))


def _cores(series: String) -> PricedItem:
    return PricedItem.Cores(SeriesName(series))


def _memory(series: String) -> PricedItem:
    return PricedItem.Memory(SeriesName(series))


def _gpu(name: String) -> PricedItem:
    return PricedItem.Accelerator(AcceleratorTypeName(name))


def test_skus_in_two_pages_are_filtered_and_read_with_their_unit_prices() raises:
    """`services.skus.list` over the two fixture pages is two requests in US
    dollars at the largest page size (the second carrying the first page's
    token), and of the fifteen SKUs only the twelve the catalog prices are kept,
    each with its item, its usage type and its unit price as text units and
    nanos. Left out are the same words offered in another region, a one-year
    commitment and a storage SKU. A tiered SKU gives the rate that starts at
    zero, and a rate with no `startUsageAmount` starts at zero."""
    var server = _server()
    var got = ask(server, _client(server), Ask.prices(_region()))
    assert_false(Bool(got.error))
    var od = UsageType.OnDemand
    var spot = UsageType.Preemptible
    var expected = List[SkuPrice]()
    expected.append(_price(_cores("n1"), od, "0", 31_611_000))
    expected.append(_price(_memory("n1"), od, "0", 4_237_000))
    expected.append(_price(_cores("n1"), spot, "0", 6_655_000))
    expected.append(_price(_memory("n1"), spot, "0", 892_000))
    expected.append(_price(_gpu("nvidia-tesla-t4"), od, "0", 350_000_000))
    expected.append(_price(_gpu("nvidia-tesla-t4"), spot, "0", 110_000_000))
    expected.append(_price(_cores("a2"), od, "0", 33_174_000))
    expected.append(_price(_memory("a2"), od, "0", 4_446_000))
    expected.append(_price(_cores("a2"), spot, "0", 9_952_000))
    expected.append(_price(_memory("a2"), spot, "0", 1_334_000))
    expected.append(_price(_gpu("nvidia-tesla-a100"), od, "2", 933_908_000))
    expected.append(_price(_gpu("nvidia-tesla-a100"), spot, "1", 100_000_000))
    assert_equal(len(got.prices), len(expected))
    for i in range(len(expected)):
        assert_true(got.prices[i] == expected[i], String(i))
    var targets = _api_targets(server)
    assert_equal(len(targets), 2)
    assert_equal(targets[0], _SKUS)
    assert_equal(targets[1], _SKUS + "&pageToken=" + _PAGE_2)


def test_the_priced_skus_state_the_units_the_arithmetic_assumes() raises:
    """The SKUs the catalog keeps state the unit it divides by: the memory SKUs
    per gibibyte-hour (`GiBy.h`), which the price arithmetic turns into a price
    per MiB, and every core and accelerator SKU per hour (`h`). The client
    reads descriptions and does not read `usageUnit`, so this pins the fixtures
    to the assumption the price arithmetic makes."""
    var checked = 0
    var names: List[String] = ["billing_skus_page1.json", "billing_skus_page2.json"]
    for name in names:
        var page = parse_json_value(_fixture(name))
        var skus = page.get("skus")
        for i in range(skus.array_len()):
            var sku = skus.element_at(i)
            var description = sku.get("description").as_string()
            var unit = (
                sku.get("pricingInfo").element_at(0).get("pricingExpression").get("usageUnit").as_string()
            )
            var expected = String("")
            if "Instance Ram" in description:
                expected = "GiBy.h"
            elif "Instance Core" in description or "GPU" in description:
                expected = "h"
            else:
                continue
            assert_equal(unit, expected, description)
            checked += 1
    # Fifteen SKUs less the storage SKU and the commitment: thirteen, one of
    # them the other region's core SKU.
    assert_equal(checked, 13)


struct _CatalogLeg(ServerLeg):
    """The catalog's call, made on the client thread of a duet."""

    var catalog: GceCatalog[HttpGce]
    var answer: Optional[CatalogAnswer]
    var failure: Optional[String]

    def __init__(out self, var catalog: GceCatalog[HttpGce]):
        self.catalog = catalog^
        self.answer = None
        self.failure = None

    def run(mut self) raises:
        try:
            self.answer = Optional[CatalogAnswer](self.catalog.catalog())
        except e:
            self.failure = Optional[String](String(e))


def _catalog_over_the_fixtures(mut server: CannedServer) raises -> CatalogAnswer:
    """The catalog over the client and the fixtures: the machine types (two
    pages), the accelerator types, the prices (two pages) and the region's
    quotas, with the zones, the provisioning models and the allow list the
    offers below are checked against."""
    var zones: List[String] = [_ZONE_A, _ZONE_B]
    var purchase: List[String] = ["on-demand", "spot"]
    var allowed: List[String] = ["n1-standard-4", "a2-highgpu-1g", "t2a-standard-4"]
    var settings = GceCatalogSettings.new(_PROJECT, zones, purchase, Optional[List[String]](allowed^))
    var leg = _CatalogLeg(GceCatalog[HttpGce](_client(server), settings.copy(), GceLog.silent()))
    server.serve(leg)
    assert_false(Bool(leg.failure), leg.failure.value() if leg.failure else "")
    assert_true(Bool(leg.answer))
    return leg.answer.value().copy()


struct _Row(Copyable, Movable):
    var id: String
    var on_demand: Optional[UInt64]
    var spot: Optional[UInt64]

    def __init__(out self, id: String, on_demand: Optional[UInt64], spot: Optional[UInt64]):
        self.id = id
        self.on_demand = on_demand
        self.spot = spot


def _row(id: String, on_demand: Int, spot: Int) -> _Row:
    return _Row(id, Optional[UInt64](UInt64(on_demand)), Optional[UInt64](UInt64(spot)))


def test_the_catalog_over_the_fixtures_prices_each_offer_in_cents_per_hour() raises:
    """The catalog over the fixtures calls the API in its order (machine types
    with the second page's token, accelerator types, SKUs with the second page's
    token, the region once), leaves no note, and states 22 offers whose price
    in whole US cents per hour is the sum of the parts rounded up: an N1
    four-vCPU type at 0.189999 dollars (19 cents), with a T4 at 0.539999 (54),
    with two at 0.889999 (89) and four at 1.589999 (159); Spot at exactly 4,
    15, 26 and 48 cents; an A2 with one A100 at 3.705998 (371) and as Spot at
    1.332814 (134); and a T2A, whose series the price table does not list, with
    no price."""
    var server = _server()
    var answer = _catalog_over_the_fixtures(server)
    assert_equal(len(answer.notes), 0)
    var targets = _api_targets(server)
    assert_equal(len(targets), 6)
    assert_equal(targets[0], _TYPES)
    assert_equal(targets[1], _TYPES + "&pageToken=" + _PAGE_1)
    assert_equal(targets[2], _ACCELERATORS)
    assert_equal(targets[3], _SKUS)
    assert_equal(targets[4], _SKUS + "&pageToken=" + _PAGE_2)
    assert_equal(targets[5], _REGION)
    var a2 = List[_Row]()
    a2.append(_row("a2-highgpu-1g", 371, 134))
    var n1 = List[_Row]()
    n1.append(_row("n1-standard-4", 19, 4))
    n1.append(_row("n1-standard-4+nvidia-tesla-t4x1", 54, 15))
    n1.append(_row("n1-standard-4+nvidia-tesla-t4x2", 89, 26))
    n1.append(_row("n1-standard-4+nvidia-tesla-t4x4", 159, 48))
    var t2a = List[_Row]()
    t2a.append(_Row("t2a-standard-4", Optional[UInt64](), Optional[UInt64]()))
    var ids = List[String]()
    var zones = List[String]()
    var prices = List[Optional[UInt64]]()
    var both: List[String] = [_ZONE_A, _ZONE_B]
    var only_b: List[String] = [_ZONE_B]
    var groups = List[List[_Row]]()
    groups.append(a2.copy())
    groups.append(n1.copy())
    groups.append(t2a.copy())
    for g in range(3):
        var in_zones = both.copy() if g < 2 else only_b.copy()
        for zone in in_zones:
            for row in groups[g]:
                ids.append(row.id + "/on-demand")
                zones.append(zone)
                prices.append(row.on_demand)
                ids.append(row.id + "/spot")
                zones.append(zone)
                prices.append(row.spot)
    assert_equal(len(answer.offers), 22)
    assert_equal(len(ids), 22)
    for i in range(22):
        var offer = answer.offers[i].copy()
        assert_equal(offer.id, ids[i], String(i))
        assert_equal(offer.zone.value(), zones[i], String(i))
        assert_true(offer.price_cents_per_hour == prices[i], offer.id + " in " + zones[i])
        assert_true(offer.price_unit == PriceUnit.UsCents)


def _the_offer(offers: List[Offer], id: String, zone: String) raises -> Offer:
    var found = List[Offer]()
    for offer in offers:
        if offer.id == id and Bool(offer.zone) and offer.zone.value() == zone:
            found.append(offer.copy())
    assert_equal(len(found), 1, id + " in " + zone)
    return found[0].copy()


def _limit(limit: UInt32, in_use: UInt32) -> Optional[QuotaLimit]:
    return Optional[QuotaLimit](QuotaLimit(limit=limit, in_use=Optional[UInt32](in_use)))


def test_offers_state_their_size_architecture_accelerator_and_quota() raises:
    """For five offers, what the offer states beyond its price: the vCPUs in
    thousandths, the memory in bytes from `memoryMb` as MiB, no disk, the
    architecture (stated by the A2 and the T2A, from the series table for the
    N1), the purchase option, the accelerator with its count and, for the A100,
    its memory per GPU, and the quota the region lists. A Spot N1 counts
    against the standard vCPU quota because the region's preemptible limit is
    zero; a Spot T4 counts against the preemptible GPU limit; an A2 has no vCPU
    quota row; a T2A has no quota."""
    var server = _server()
    var offers = _catalog_over_the_fixtures(server).offers.copy()
    var n1 = _the_offer(offers, "n1-standard-4/on-demand", _ZONE_A)
    assert_equal(n1.cpu_millis, UInt64(4000))
    assert_equal(n1.memory_bytes, UInt64(15360) << 20)
    assert_equal(n1.disk_bytes, UInt64(0))
    assert_equal(n1.arch, "x86_64")
    assert_equal(n1.os, "linux")
    assert_false(Bool(n1.accelerator))
    assert_true(n1.purchase.value() == Purchase.OnDemand())
    assert_true(n1.available)
    assert_true(n1.quota.value() == Quota(vcpus=_limit(24, 4), accelerators=Optional[QuotaLimit]()))

    var n1_spot = _the_offer(offers, "n1-standard-4/spot", _ZONE_B)
    assert_true(n1_spot.purchase.value() == Purchase.Spot())
    assert_true(n1_spot.quota.value() == Quota(vcpus=_limit(24, 4), accelerators=Optional[QuotaLimit]()))

    var t4 = _the_offer(offers, "n1-standard-4+nvidia-tesla-t4x2/spot", _ZONE_A)
    var accelerator = t4.accelerator.value().copy()
    assert_equal(accelerator.model.as_str(), "nvidia-tesla-t4")
    assert_equal(accelerator.count, UInt32(2))
    assert_false(Bool(accelerator.memory_per_device))
    assert_true(t4.quota.value() == Quota(vcpus=_limit(24, 4), accelerators=_limit(2, 0)))

    var a2 = _the_offer(offers, "a2-highgpu-1g/on-demand", _ZONE_B)
    assert_equal(a2.cpu_millis, UInt64(12_000))
    assert_equal(a2.memory_bytes, UInt64(87040) << 20)
    assert_equal(a2.arch, "x86_64")
    var a100 = a2.accelerator.value().copy()
    assert_equal(a100.model.as_str(), "nvidia-a100")
    assert_equal(a100.count, UInt32(1))
    assert_equal(a100.memory_per_device.value(), UInt64(40) << 30)
    assert_true(a2.quota.value() == Quota(vcpus=Optional[QuotaLimit](), accelerators=_limit(8, 1)))

    var t2a = _the_offer(offers, "t2a-standard-4/on-demand", _ZONE_B)
    assert_equal(t2a.arch, "arm64")
    assert_equal(t2a.cpu_millis, UInt64(4000))
    assert_equal(t2a.memory_bytes, UInt64(16384) << 20)
    assert_false(Bool(t2a.price_cents_per_hour))
    assert_false(Bool(t2a.quota))


def main() raises:
    test_machine_types_in_two_pages_are_merged_and_read_field_by_field()
    test_a_zone_whose_scope_holds_only_a_warning_has_no_machine_types()
    test_accelerator_types_are_read_from_their_zone_urls()
    test_region_quotas_are_read_as_whole_numbers()
    test_skus_in_two_pages_are_filtered_and_read_with_their_unit_prices()
    test_the_priced_skus_state_the_units_the_arithmetic_assumes()
    test_the_catalog_over_the_fixtures_prices_each_offer_in_cents_per_hour()
    test_offers_state_their_size_architecture_accelerator_and_quota()
    print("test_fixtures_catalog: PASS")
