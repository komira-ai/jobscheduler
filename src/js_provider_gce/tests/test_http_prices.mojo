# =============================================================================
# test_http_prices.mojo: the price list of the real client (the Cloud Billing
# catalog's SKUs), the SKU table, and the catalog over the client.
#
# The port of the last seven tests of crates/js-provider-gce/tests/http/
# catalog.rs (prices_are_requested_in_dollars_and_walk_every_page,
# a_sku_walk_that_repeats_fails_or_ends_early_is_not_a_price_list,
# every_row_of_the_sku_table_reads_its_sku_on_demand_and_spot,
# a_sku_the_catalog_does_not_read_is_left_out,
# a_unit_price_is_read_in_every_shape_the_catalog_writes_it,
# a_sku_with_an_unreadable_price_is_unreadable and
# the_catalog_over_the_client_returns_priced_offers) and of the three unit tests
# of src/http/skus.rs (every_row_reads_its_description,
# the_rows_have_distinct_words_and_items, a_description_no_row_reads_has_no_item).
# The scripted transport of the Rust crate is a server on the loopback address
# (port 0), see test_credential.mojo for the API.
#
# The API these tests assume, besides test_credential.mojo's (js_provider_gce/
# http_skus.mojo):
#   sku_rows() -> List[SkuRow]: the 16 rows of the table, SkuRow(words: String,
#     item: PricedItem) Copyable; `item(description: String) ->
#     Optional[PricedItem]`: the item a description names, plain or after a
#     Spot lead-in, when it ends ` running in <region group>` and a row has its
#     words before that.
#   The prices are read from GET /v1/services/6F81-5844-456A/skus with the query
#   `currencyCode=USD&pageSize=5000` and, on the next page, `&pageToken=<token>`.
#   A SKU's price is the tiered rate that starts at zero (or states no start)
#   of its first pricing; the client's own refusals are exact `Unreadable`
#   texts: `skus is missing`, `a SKU has no tiered rates`, `a SKU has no rate
#   that starts at zero`, `a rate has no unit price`, `a unit price has no
#   currency`. Units or nanos that the decoder cannot read, and a start that is
#   not a number, are `Unreadable` with komira's decode text (the written form
#   begins `the answer cannot be read: `).
#   loopback.mojo: the catalog makes blocking calls, so it runs as a
#   `ServerLeg` of js_provider_lambdalabs.loopback (`CannedServer.serve(mut
#   leg)`, `run(mut self) raises`).
#
# Catches: a walk that stops at the first page, a request for another service
# or currency, a short price list returned for a failed walk, a row that does
# not read its SKU, a Spot lead-in not stripped, a unit price taken from another
# SKU, tier or pricing, a SKU of another region priced as this one, a
# commitment priced as on demand, an unread SKU that fails the walk, a zero
# that is read as an error, a price that defaults to zero, a prefix match that
# reads a neighbouring SKU, and a price that does not reach the offer.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_provider_lambdalabs.loopback import ServerLeg

from js_provider_gce.catalog import CatalogAnswer, GceCatalog, GceCatalogSettings
from js_provider_gce.credential import Credentials, TokenTime
from js_provider_gce.error import ApiError
from js_provider_gce.http_gce import Endpoints, HttpGce
from js_provider_gce.http_skus import SkuRow, item, sku_rows
from js_provider_gce.log import GceLog
from js_provider_gce.loopback import Ask, Asked, CannedServer, Reply, Seen, ask
from js_provider_gce.model import (
    AcceleratorTypeName,
    Money,
    PricedItem,
    Region,
    SeriesName,
    SkuPrice,
    UsageType,
    Zone,
)

comptime _TOKEN_ROUTE = "GET /computeMetadata/v1/instance/service-accounts/default/token"
comptime _SKUS = "GET /v1/services/6F81-5844-456A/skus?currencyCode=USD&pageSize=5000"
comptime _SKUS_TARGET = "/v1/services/6F81-5844-456A/skus?currencyCode=USD&pageSize=5000"
comptime _COMPUTE = "/compute/v1/projects/sample-project"
comptime _NOW: Int64 = 1_793_836_800 + 3_661
comptime _PATIENT_MS: Int = 30000
comptime _UNREADABLE = "the answer cannot be read: "
# The description of an N1 core SKU, and of an N1 memory SKU.
comptime _CORE = "N1 Predefined Instance Core running in Americas"
comptime _RAM = "N1 Predefined Instance Ram running in Americas"


def _region() raises -> Region:
    return Zone.new("region-one-a").region()


def _server() raises -> CannedServer:
    var server = CannedServer.plain()
    var token = '{"access_token":"example-access-token","expires_in":3600,"token_type":"Bearer"}'
    server.on(_TOKEN_ROUTE, Reply.json(200, token))
    return server^


def _client(server: CannedServer) raises -> HttpGce:
    return HttpGce.new(
        Credentials.metadata_at(String("127.0.0.1:", Int(server.port()))),
        Endpoints.at("127.0.0.1", server.port()),
        _PATIENT_MS,
        TokenTime.manual(_NOW),
    )


def _error_body(code: Int, reason: String) -> String:
    return String(
        '{"error":{"code":',
        code,
        ',"message":"private text","status":"STATUS_TEXT","errors":[{"reason":"',
        reason,
        '","message":"private text"}]}}',
    )


# --- the answers, written by hand --------------------------------------------


def _rate(units: String, nanos: Int) -> String:
    """A rate that starts at zero with the price `units` (the JSON text of the
    units, or none) and `nanos`."""
    return String(
        '{"startUsageAmount":0,"unitPrice":{"currencyCode":"USD","units":"', units, '","nanos":', nanos, "}}"
    )


def _pricing(rates: String) -> String:
    return String('[{"pricingExpression":{"usageUnit":"h","tieredRates":', rates, "}}]")


def _regions(*names: String) -> String:
    var out = String("[")
    for i in range(len(names)):
        if i > 0:
            out += ","
        out += String('"', names[i], '"')
    return out + "]"


def _sku_with(description: String, usage: String, regions: String, pricing: String) -> String:
    return String(
        '{"name":"services/6F81-5844-456A/skus/AAAA-0000-0000","skuId":"AAAA-0000-0000","description":"',
        description,
        '","category":{"serviceDisplayName":"Compute Engine","resourceFamily":"Compute",',
        '"resourceGroup":"N1Standard","usageType":"',
        usage,
        '"},"serviceRegions":',
        regions,
        ',"pricingInfo":',
        pricing,
        "}",
    )


def _sku(description: String, usage: String, regions: String, nanos: Int) -> String:
    return _sku_with(description, usage, regions, _pricing("[" + _rate("0", nanos) + "]"))


def _here(description: String, nanos: Int) -> String:
    """An on-demand SKU offered in `region-one`."""
    return _sku(description, "OnDemand", _regions("region-one"), nanos)


def _core_sku(rates: String) -> String:
    """A SKU of `N1 Predefined Instance Core` in the region with `rates`."""
    return _sku_with(_CORE, "OnDemand", _regions("region-one"), _pricing(rates))


def _page(skus: List[String], next: Optional[String] = None) -> String:
    var out = String('{"skus":[')
    for i in range(len(skus)):
        if i > 0:
            out += ","
        out += skus[i]
    out += "]"
    if next:
        out += String(',"nextPageToken":"', next.value(), '"')
    return out + "}"


def _one(sku: String) -> List[String]:
    var out = List[String]()
    out.append(sku)
    return out^


def _usd(units: String, nanos: Int32) -> Money:
    return Money(currency="USD", units=units, nanos=nanos)


def _cores(series: String) -> PricedItem:
    return PricedItem.Cores(SeriesName(series))


def _memory(series: String) -> PricedItem:
    return PricedItem.Memory(SeriesName(series))


def _gpu(name: String) -> PricedItem:
    return PricedItem.Accelerator(AcceleratorTypeName(name))


def _prices_of(*pages: String) raises -> Asked:
    """`prices` against a server that answers the pages in order."""
    var server = _server()
    for page in pages:
        server.on(_SKUS, Reply.json(200, page))
    return ask(server, _client(server), Ask.prices(_region()))


def _core_prices(rates: String) raises -> Asked:
    return _prices_of(_page(_one(_core_sku(rates))))


def _says(got: Asked, text: String) -> Bool:
    return Bool(got.error) and got.error.value() == ApiError.Unreadable(text)


def _unreadable(got: Asked) -> Bool:
    return Bool(got.error) and String(got.error.value()).startswith(_UNREADABLE)


def test_prices_are_requested_in_dollars_and_walk_every_page() raises:
    """`prices` is a walk over the Compute Engine service's SKUs in US dollars
    with the largest page size, the second request carrying the first answer's
    `nextPageToken`, and the SKUs of both pages are read in order."""
    var server = _server()
    server.on(_SKUS, Reply.json(200, _page(_one(_here(_CORE, 31_611_000)), Optional[String]("page2"))))
    server.on(_SKUS + "&pageToken=page2", Reply.json(200, _page(_one(_here(_RAM, 4_237_000)))))
    var got = ask(server, _client(server), Ask.prices(_region()))
    assert_false(Bool(got.error))
    assert_equal(len(got.prices), 2)
    assert_true(got.prices[0] == SkuPrice(item=_cores("n1"), usage=UsageType.OnDemand, unit_price=_usd("0", 31_611_000)))
    assert_true(got.prices[1] == SkuPrice(item=_memory("n1"), usage=UsageType.OnDemand, unit_price=_usd("0", 4_237_000)))
    var calls = List[Seen]()
    for seen in server.seen():
        if seen.target.startswith("/v1/"):
            calls.append(seen.copy())
    assert_equal(len(calls), 2)
    assert_equal(calls[0].method, "GET")
    assert_equal(calls[0].target, _SKUS_TARGET)
    assert_equal(calls[1].target, _SKUS_TARGET + "&pageToken=page2")
    assert_equal(calls[0].header("authorization").value(), "Bearer example-access-token")


def test_a_sku_walk_that_repeats_fails_or_ends_early_is_not_a_price_list() raises:
    """A SKU walk whose token repeats is incomplete, an empty token ends the
    walk, a failing page fails the walk with its error, and an answer with no
    `skus` is unreadable: never a short price list."""
    var repeating = _server()
    repeating.on(_SKUS, Reply.json(200, _page(_one(_here(_CORE, 1)), Optional[String]("same"))))
    repeating.on(_SKUS + "&pageToken=same", Reply.json(200, _page(_one(_here(_CORE, 1)), Optional[String]("same"))))
    var stuck = ask(repeating, _client(repeating), Ask.prices(_region()))
    assert_true(Bool(stuck.error))
    assert_true(stuck.error.value() == ApiError.Incomplete())
    assert_equal(len(stuck.prices), 0)
    var ended = _server()
    ended.on(_SKUS, Reply.json(200, _page(_one(_here(_CORE, 1)), Optional[String](""))))
    var one = ask(ended, _client(ended), Ask.prices(_region()))
    assert_false(Bool(one.error))
    assert_equal(len(one.prices), 1)
    var failing = _server()
    failing.on(_SKUS, Reply.json(200, _page(_one(_here(_CORE, 1)), Optional[String]("page2"))))
    failing.on(_SKUS + "&pageToken=page2", Reply.json(403, _error_body(403, "PERMISSION_DENIED")))
    var denied = ask(failing, _client(failing), Ask.prices(_region()))
    assert_true(Bool(denied.error))
    assert_true(denied.error.value() == ApiError.answered("PERMISSION_DENIED"))
    assert_equal(len(denied.prices), 0)
    assert_true(_says(_prices_of('{"nextPageToken":""}'), "skus is missing"))


def _table() -> List[SkuRow]:
    """The descriptions of the SKU table as the catalog words them, and what
    each prices."""
    var rows = List[SkuRow]()
    rows.append(SkuRow(words="N1 Predefined Instance Core", item=_cores("n1")))
    rows.append(SkuRow(words="N1 Predefined Instance Ram", item=_memory("n1")))
    rows.append(SkuRow(words="A2 Instance Core", item=_cores("a2")))
    rows.append(SkuRow(words="A2 Instance Ram", item=_memory("a2")))
    rows.append(SkuRow(words="G4 Instance Core", item=_cores("g4")))
    rows.append(SkuRow(words="G4 Instance Ram", item=_memory("g4")))
    rows.append(SkuRow(words="Nvidia Tesla T4 GPU", item=_gpu("nvidia-tesla-t4")))
    rows.append(SkuRow(words="Nvidia Tesla P4 GPU", item=_gpu("nvidia-tesla-p4")))
    rows.append(SkuRow(words="Nvidia Tesla V100 GPU", item=_gpu("nvidia-tesla-v100")))
    rows.append(SkuRow(words="Nvidia Tesla A100 GPU", item=_gpu("nvidia-tesla-a100")))
    rows.append(SkuRow(words="Nvidia Tesla A100 80GB GPU", item=_gpu("nvidia-a100-80gb")))
    rows.append(SkuRow(words="Nvidia L4 GPU", item=_gpu("nvidia-l4")))
    rows.append(SkuRow(words="Nvidia H100 80GB GPU", item=_gpu("nvidia-h100-80gb")))
    rows.append(SkuRow(words="Nvidia H100 Mega 80GB GPU", item=_gpu("nvidia-h100-mega-80gb")))
    rows.append(SkuRow(words="Nvidia RTX PRO 6000 GPU", item=_gpu("nvidia-rtx-pro-6000")))
    rows.append(SkuRow(words="Nvidia B200 GPU", item=_gpu("nvidia-b200")))
    return rows^


def test_every_row_of_the_sku_table_reads_its_sku_on_demand_and_spot() raises:
    """Every row of the SKU table is read, on demand as a plain description and
    as Spot after the words `Spot Preemptible ` (and the older `Preemptible `),
    each into the item it prices with the usage type of its category and its
    own unit price."""
    var leads: List[String] = ["", "Spot Preemptible ", "Preemptible "]
    var categories: List[String] = ["OnDemand", "Preemptible", "Preemptible"]
    var usages = List[UsageType]()
    usages.append(UsageType.OnDemand)
    usages.append(UsageType.Preemptible)
    usages.append(UsageType.Preemptible)
    var table = _table()
    var skus = List[String]()
    var expected = List[SkuPrice]()
    for index in range(len(table)):
        var nanos = index + 1
        for lead in range(3):
            var description = leads[lead] + table[index].words + " running in Americas"
            skus.append(_sku(description, categories[lead], _regions("region-one"), nanos))
            expected.append(
                SkuPrice(item=table[index].item.copy(), usage=usages[lead], unit_price=_usd("0", Int32(nanos)))
            )
    var got = _prices_of(_page(skus))
    assert_false(Bool(got.error))
    assert_equal(len(got.prices), len(expected))
    for i in range(len(expected)):
        assert_true(got.prices[i] == expected[i], String(i))


def test_a_sku_the_catalog_does_not_read_is_left_out() raises:
    """A SKU is left out, never an error, when it is not offered in the region
    (even if its price is unreadable), when its usage type is a commitment or
    is missing, when it has no description, when no row reads its description
    (storage, a virtual workstation accelerator, words that do not say where it
    runs), and when it lists no regions; a SKU offered in several regions is
    kept."""
    var skus = List[String]()
    skus.append(
        _sku_with("N1 Predefined Instance Core running in Europe", "OnDemand", _regions("region-two"), "[]")
    )
    skus.append(_sku(_CORE, "Commit1Yr", _regions("region-one"), 2))
    skus.append(_sku(_CORE, "Commit3Yr", _regions("region-one"), 2))
    skus.append(_sku(_CORE, "", _regions("region-one"), 3))
    skus.append(_sku("", "OnDemand", _regions("region-one"), 4))
    skus.append(_sku(_CORE, "OnDemand", "[]", 5))
    skus.append(_here("Storage PD Capacity in Americas", 6))
    skus.append(_here("Storage PD Capacity running in Americas", 6))
    skus.append(_here("Nvidia Tesla T4 Virtual Workstation GPU running in Americas", 7))
    skus.append(_sku(_RAM, "OnDemand", _regions("region-two", "region-one"), 8))
    var got = _prices_of(_page(skus))
    assert_false(Bool(got.error))
    assert_equal(len(got.prices), 1)
    assert_true(
        got.prices[0] == SkuPrice(item=_memory("n1"), usage=UsageType.OnDemand, unit_price=_usd("0", 8))
    )


def _read(rates: String) raises -> Money:
    var got = _core_prices(rates)
    assert_false(Bool(got.error), rates)
    assert_equal(len(got.prices), 1, rates)
    return got.prices[0].unit_price.copy()


def test_a_sku_with_no_region_list_or_a_description_that_is_not_text_is_left_out() raises:
    """A SKU that has no `serviceRegions` at all, and one whose description is
    a number, are left out and are no error; a SKU after them is kept."""
    var no_regions = String(
        '{"skuId":"AAAA-0000-0001","description":"', _CORE, '","category":{"usageType":"OnDemand"},"pricingInfo":[]}'
    )
    var numeric = String(
        '{"skuId":"AAAA-0000-0002","description":5,"category":{"usageType":"OnDemand"},',
        '"serviceRegions":["region-one"],"pricingInfo":[]}',
    )
    var skus = List[String]()
    skus.append(no_regions)
    skus.append(numeric)
    skus.append(_here(_RAM, 3))
    var got = _prices_of(_page(skus))
    assert_false(Bool(got.error))
    assert_equal(len(got.prices), 1)
    assert_true(got.prices[0] == SkuPrice(item=_memory("n1"), usage=UsageType.OnDemand, unit_price=_usd("0", 3)))


def test_a_unit_price_is_read_in_every_shape_the_catalog_writes_it() raises:
    """The shapes a unit price is written in: units as a string, units as a
    number, units absent (zero), nanos absent (zero), a tier with no
    `startUsageAmount` (it starts at zero), the tier that starts at zero chosen
    from several, and the first pricing of several."""
    var currency = '"currencyCode":"USD"'
    assert_true(
        _read('[{"startUsageAmount":0,"unitPrice":{' + currency + ',"units":"2","nanos":500000000}}]')
        == _usd("2", 500_000_000)
    )
    assert_true(
        _read('[{"startUsageAmount":0,"unitPrice":{' + currency + ',"units":3,"nanos":1}}]') == _usd("3", 1)
    )
    assert_true(
        _read('[{"startUsageAmount":0,"unitPrice":{' + currency + ',"nanos":31611000}}]') == _usd("0", 31_611_000)
    )
    assert_true(_read('[{"startUsageAmount":0,"unitPrice":{' + currency + ',"units":"2"}}]') == _usd("2", 0))
    assert_true(_read('[{"unitPrice":{' + currency + ',"units":"5"}}]') == _usd("5", 0))
    assert_true(
        _read(
            '[{"startUsageAmount":100,"unitPrice":{'
            + currency
            + ',"units":"1"}},{"startUsageAmount":0.0,"unitPrice":{'
            + currency
            + ',"units":"2"}}]'
        )
        == _usd("2", 0)
    )
    var two_pricings = (
        '[{"pricingExpression":{"tieredRates":[{"startUsageAmount":0,"unitPrice":{'
        + currency
        + ',"units":"7"}}]}},{"pricingExpression":{"tieredRates":[{"startUsageAmount":0,"unitPrice":{'
        + currency
        + ',"units":"9"}}]}}]'
    )
    var got = _prices_of(_page(_one(_sku_with(_CORE, "OnDemand", _regions("region-one"), two_pricings))))
    assert_false(Bool(got.error))
    assert_true(got.prices[0].unit_price == _usd("7", 0))


def test_a_sku_with_an_unreadable_price_is_unreadable() raises:
    """A SKU the catalog reads whose price cannot be read is unreadable and
    says why: no pricing, no rate that starts at zero (no rates, only a tier
    above zero), a rate with no unit price, a unit price with no currency; and
    units that are not a whole number, nanos that are not a 32-bit whole
    number and a start that is not a number are unreadable; a price never
    defaults to zero."""
    var currency = '"currencyCode":"USD"'
    var no_rates = _prices_of(_page(_one(_sku_with(_CORE, "OnDemand", _regions("region-one"), "[]"))))
    assert_true(_says(no_rates, "a SKU has no tiered rates"))
    assert_true(_says(_core_prices("[]"), "a SKU has no tiered rates"))
    var above = '[{"startUsageAmount":100,"unitPrice":{' + currency + "}}]"
    assert_true(_says(_core_prices(above), "a SKU has no rate that starts at zero"))
    assert_true(_says(_core_prices('[{"startUsageAmount":0}]'), "a rate has no unit price"))
    assert_true(
        _says(_core_prices('[{"startUsageAmount":0,"unitPrice":{"units":"1"}}]'), "a unit price has no currency")
    )
    var decode: List[String] = [
        '[{"startUsageAmount":"zero","unitPrice":{' + currency + "}}]",
        '[{"startUsageAmount":0,"unitPrice":{' + currency + ',"units":true}}]',
        '[{"startUsageAmount":0,"unitPrice":{' + currency + ',"units":1.5}}]',
        '[{"startUsageAmount":0,"unitPrice":{' + currency + ',"nanos":"x"}}]',
        '[{"startUsageAmount":0,"unitPrice":{' + currency + ',"nanos":5000000000}}]',
    ]
    for rates in decode:
        var got = _core_prices(rates)
        assert_true(_unreadable(got), rates)
        assert_equal(len(got.prices), 0, rates)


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


def test_the_catalog_over_the_client_returns_priced_offers() raises:
    """The catalog over the client reads machine types, accelerator types,
    prices and quotas in that order, each as the request its call makes, and
    returns the priced offer: an A2 type with one A100 at 12 vCPUs and 85 GiB,
    priced from the three SKUs at whole cents rounded up (12 x 0.10 + 85 x 0.01
    + 1.00 = 3.05 dollars an hour), with no note."""
    var zone = "region-one-a"
    var machines = String(
        '{"id":"projects/sample-project/aggregated/list","items":{"zones/region-one-a":{"machineTypes":[',
        '{"name":"a2-highgpu-1g","zone":"region-one-a","guestCpus":12,"memoryMb":87040,',
        '"accelerators":[{"guestAcceleratorType":"nvidia-tesla-a100","guestAcceleratorCount":1}],',
        '"architecture":"X86_64"}]}}}',
    )
    var accelerators = String(
        '{"id":"projects/sample-project/aggregated/list","items":{"zones/region-one-a":{"acceleratorTypes":[',
        '{"name":"nvidia-tesla-a100","zone":"region-one-a","description":"made-up","maximumCardsPerInstance":16}]}}}',
    )
    var skus = List[String]()
    skus.append(_here("A2 Instance Core running in Americas", 100_000_000))
    skus.append(_here("A2 Instance Ram running in Americas", 10_000_000))
    skus.append(
        _sku_with(
            "Nvidia Tesla A100 GPU running in Americas",
            "OnDemand",
            _regions("region-one"),
            _pricing('[{"startUsageAmount":0,"unitPrice":{"currencyCode":"USD","units":"1","nanos":0}}]'),
        )
    )
    skus.append(_sku("A2 Instance Core running in Americas", "Commit1Yr", _regions("region-one"), 1))
    var quotas = '{"quotas":[{"metric":"CPUS","limit":100,"usage":0}]}'
    var server = _server()
    server.on("GET " + _COMPUTE + "/aggregated/machineTypes?maxResults=500", Reply.json(200, machines))
    server.on("GET " + _COMPUTE + "/aggregated/acceleratorTypes?maxResults=500", Reply.json(200, accelerators))
    server.on(_SKUS, Reply.json(200, _page(skus)))
    server.on("GET " + _COMPUTE + "/regions/region-one", Reply.json(200, quotas))
    var purchase: List[String] = ["on-demand"]
    var zones: List[String] = [zone]
    var settings = GceCatalogSettings.new("sample-project", zones, purchase, Optional[List[String]]())
    var leg = _CatalogLeg(GceCatalog[HttpGce](_client(server), settings.copy(), GceLog.silent()))
    server.serve(leg)
    assert_false(Bool(leg.failure), leg.failure.value() if leg.failure else "")
    assert_true(Bool(leg.answer))
    var answer = leg.answer.value().copy()
    assert_equal(len(answer.notes), 0)
    assert_equal(len(answer.offers), 1)
    var offer = answer.offers[0].copy()
    assert_equal(offer.id, "a2-highgpu-1g/on-demand")
    assert_equal(offer.zone.value(), zone)
    assert_equal(offer.arch, "x86_64")
    assert_equal(offer.price_cents_per_hour.value(), UInt64(305))
    var targets = List[String]()
    for seen in server.seen():
        if seen.target.startswith(_COMPUTE) or seen.target.startswith("/v1/"):
            targets.append(seen.target)
    assert_equal(len(targets), 4)
    assert_equal(targets[0], _COMPUTE + "/aggregated/machineTypes?maxResults=500")
    assert_equal(targets[1], _COMPUTE + "/aggregated/acceleratorTypes?maxResults=500")
    assert_equal(targets[2], _SKUS_TARGET)
    assert_equal(targets[3], _COMPUTE + "/regions/region-one")


def test_every_row_reads_its_description() raises:
    """Every row of the table reads the description that names it, plain and
    after each lead-in of a Spot SKU, as the item the row stands for."""
    var rows = sku_rows()
    assert_equal(len(rows), 16)
    var leads: List[String] = ["", "Spot Preemptible ", "Preemptible "]
    for row in rows:
        for lead in leads:
            var description = lead + row.words + " running in Americas"
            var found = item(description)
            assert_true(Bool(found), description)
            assert_true(found.value() == row.item, description)


def test_the_rows_have_distinct_words_and_items() raises:
    """No two rows share their words or their item."""
    var rows = sku_rows()
    for i in range(len(rows)):
        for j in range(i + 1, len(rows)):
            assert_true(rows[i].words != rows[j].words, rows[i].words)
            assert_false(rows[i].item == rows[j].item, rows[i].words)


def test_a_description_no_row_reads_has_no_item() raises:
    """A description no row reads has no item: words that do not end in the
    region group, words that match no row, and a row's words with others
    added."""
    assert_false(Bool(item("N1 Predefined Instance Core")))
    assert_false(Bool(item("Storage PD Capacity running in Americas")))
    assert_false(Bool(item("Nvidia Tesla A100 GPU 2x running in Americas")))
    assert_false(Bool(item("")))


def main() raises:
    test_prices_are_requested_in_dollars_and_walk_every_page()
    test_a_sku_walk_that_repeats_fails_or_ends_early_is_not_a_price_list()
    test_every_row_of_the_sku_table_reads_its_sku_on_demand_and_spot()
    test_a_sku_the_catalog_does_not_read_is_left_out()
    test_a_sku_with_no_region_list_or_a_description_that_is_not_text_is_left_out()
    test_a_unit_price_is_read_in_every_shape_the_catalog_writes_it()
    test_a_sku_with_an_unreadable_price_is_unreadable()
    test_the_catalog_over_the_client_returns_priced_offers()
    test_every_row_reads_its_description()
    test_the_rows_have_distinct_words_and_items()
    test_a_description_no_row_reads_has_no_item()
    print("test_http_prices: PASS")
