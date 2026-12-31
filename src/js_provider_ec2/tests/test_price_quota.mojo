# =============================================================================
# test_price_quota.mojo: prices in US cents per hour read from decimal text
# with integer arithmetic, and the running-vCPU quota family of an instance
# type.
#
# The port of the four unit tests of crates/js-provider-ec2/src/price.rs and
# of the unit test of crates/js-provider-ec2/src/quota.rs
# (each_family_counts_against_its_documented_quota).
#
# The API these tests assume (js_provider_ec2/price.mojo, quota.mojo):
#   cents_from_decimal(text: String) raises ApiError -> UInt64   (Rust `cents`)
#   on_demand(prices: List[TypePrice]) raises ApiError -> List[TypeCents]
#   spot(prices: List[ZonePrice]) raises ApiError -> List[ZoneCents]
#     TypeCents(instance_type, cents), ZoneCents(instance_type, zone, cents):
#     the Rust BTreeMaps as lists sorted by key, one entry per key, the higher
#     price when a key is priced twice.
#   upfront(offering: BlockOffering) raises ApiError -> UInt64
#   hourly_share(upfront_cents: UInt64, instances: UInt32, minutes: UInt64)
#     -> Optional[UInt64]
#   QuotaFamily comptime values Standard, Dl, F, GAndVt, Hpc, HighMemory, Inf, P,
#     Trn, X (Equatable, Writable); quota_family(InstanceType) ->
#     Optional[QuotaFamily]; quota_rows() -> List[QuotaRow] with `prefix: String`
#     and `family: QuotaFamily` (the 19 rows of the Rust ROWS table, in its order).
#   TypePrice, ZonePrice and BlockOffering are in model.mojo; their fields are the
#     Rust fields in order, `instance_count: UInt32`, `start_unix_seconds: UInt64`,
#     `duration_minutes: UInt64`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_provider_ec2.error import ApiError
from js_provider_ec2.model import BlockOffering, InstanceType, TypePrice, Zone, ZonePrice
from js_provider_ec2.price import (
    cents_from_decimal,
    hourly_share,
    on_demand,
    spot,
    upfront,
)
from js_provider_ec2.quota import QuotaFamily, quota_family, quota_rows


def _max() -> UInt64:
    return ~UInt64(0)


def _unreadable(text: String) -> Optional[ApiError]:
    try:
        _ = cents_from_decimal(text)
    except e:
        return Optional[ApiError](e^)
    return Optional[ApiError]()


def _is_unreadable(text: String) -> Bool:
    var refused = _unreadable(text)
    return Bool(refused) and refused.value().is_unreadable()


def test_decimal_dollars_become_cents_rounded_up() raises:
    """A decimal text of dollars is read as cents, a fraction of a cent
    rounded up: `1.5000` is 150, `32.7726` is 3278, `0.0010` is 1, `0.07` is
    7, `2` and `2.` are 200, `0.0700000001` is 8, and the largest price that
    fits is kept exactly. It catches float drift, truncation, and a fraction
    read as zero."""
    var texts: List[String] = [
        "1.5000",
        "32.7726",
        "0.0010",
        "0.07",
        "0.1",
        "2",
        "2.",
        "0.0000",
        "0.0700000001",
        "32.7726000000",
        "184467440737095516.15",
    ]
    var want: List[UInt64] = [150, 3278, 1, 7, 10, 200, 200, 0, 8, 3278, _max()]
    for i in range(len(texts)):
        assert_equal(cents_from_decimal(texts[i]), want[i], texts[i])


def test_text_that_is_not_a_decimal_is_unreadable() raises:
    """Text that is not a decimal of dollars is unreadable and never a price:
    empty, a bare `.`, a leading `.`, a sign, an exponent, letters, two points,
    spaces, and numbers whose cents do not fit 64 bits (in the dollars and in
    the rounding). The error quotes the text in full."""
    var bad: List[String] = [
        "",
        ".",
        ".5",
        "-1",
        "+1",
        "1e3",
        "abc",
        "1.2.3",
        " 1",
        "1,5",
        "NaN",
        "99999999999999999999999",
        "184467440737095517",
        "184467440737095516.16",
    ]
    for text in bad:
        assert_true(_is_unreadable(text), text)
    var refused = _unreadable("1e3")
    assert_true(refused.value() == ApiError.Unreadable('"1e3" is not a price in US dollars'))
    assert_equal(String(refused.value()), 'the answer cannot be read: "1e3" is not a price in US dollars')


def test_a_price_given_twice_takes_the_higher() raises:
    """A type or a zone priced twice takes the higher price, whichever comes
    first; a table has one entry per key, ordered by key; an unreadable price
    fails the whole table."""
    var kind = InstanceType("p5.48xlarge")
    var zone = Zone("zone-a")
    var orders: List[List[String]] = [["1", "2"], ["2", "1"]]
    for order in orders:
        var type_prices = List[TypePrice]()
        var zone_prices = List[ZonePrice]()
        for usd in order:
            type_prices.append(TypePrice(kind.copy(), usd))
            zone_prices.append(ZonePrice(kind.copy(), zone.copy(), usd))
        var by_type = on_demand(type_prices)
        assert_equal(len(by_type), 1)
        assert_true(by_type[0].instance_type == kind)
        assert_equal(by_type[0].cents, UInt64(200))
        var by_zone = spot(zone_prices)
        assert_equal(len(by_zone), 1)
        assert_true(by_zone[0].instance_type == kind)
        assert_true(by_zone[0].zone == zone)
        assert_equal(by_zone[0].cents, UInt64(200))
    var bad_type = List[TypePrice]()
    bad_type.append(TypePrice(kind.copy(), "x"))
    var bad_zone = List[ZonePrice]()
    bad_zone.append(ZonePrice(kind.copy(), zone.copy(), "x"))
    var type_refused = False
    try:
        _ = on_demand(bad_type)
    except e:
        type_refused = e.is_unreadable()
    assert_true(type_refused)
    var zone_refused = False
    try:
        _ = spot(bad_zone)
    except e:
        zone_refused = e.is_unreadable()
    assert_true(zone_refused)


def test_prices_are_listed_in_the_order_of_their_keys() raises:
    """Whatever the order of the answer, a table lists its types, and its
    (type, zone) pairs, in the order of their names."""
    var type_prices = List[TypePrice]()
    type_prices.append(TypePrice(InstanceType("p5.48xlarge"), "3"))
    type_prices.append(TypePrice(InstanceType("g5.xlarge"), "1"))
    type_prices.append(TypePrice(InstanceType("m7.large"), "2"))
    var by_type = on_demand(type_prices)
    assert_equal(len(by_type), 3)
    assert_equal(by_type[0].instance_type.as_str(), "g5.xlarge")
    assert_equal(by_type[0].cents, UInt64(100))
    assert_equal(by_type[1].instance_type.as_str(), "m7.large")
    assert_equal(by_type[1].cents, UInt64(200))
    assert_equal(by_type[2].instance_type.as_str(), "p5.48xlarge")
    assert_equal(by_type[2].cents, UInt64(300))
    var zone_prices = List[ZonePrice]()
    zone_prices.append(ZonePrice(InstanceType("m7.large"), Zone("zone-b"), "2"))
    zone_prices.append(ZonePrice(InstanceType("m7.large"), Zone("zone-a"), "1"))
    zone_prices.append(ZonePrice(InstanceType("g5.xlarge"), Zone("zone-b"), "3"))
    var by_zone = spot(zone_prices)
    assert_equal(len(by_zone), 3)
    assert_equal(by_zone[0].instance_type.as_str(), "g5.xlarge")
    assert_equal(by_zone[1].zone.as_str(), "zone-a")
    assert_equal(by_zone[2].zone.as_str(), "zone-b")
    assert_equal(len(on_demand(List[TypePrice]())), 0)
    assert_equal(len(spot(List[ZonePrice]())), 0)


def _offering(currency: String) -> BlockOffering:
    return BlockOffering(
        id="cb-1",
        instance_type=InstanceType("p5.48xlarge"),
        zone=Zone("zone-a"),
        instance_count=1,
        start_unix_seconds=0,
        duration_minutes=60,
        upfront_fee="31.464",
        currency=currency,
    )


def test_a_block_price_is_spread_over_its_instance_hours() raises:
    """A block's price per instance hour is its upfront price over its
    instance hours, rounded up; a block of no instance, no time, or numbers
    that overflow has none; a block priced in another currency is unreadable,
    naming the block and the currency."""
    assert_equal(hourly_share(240000, 2, 24 * 60).value(), UInt64(5000))
    assert_equal(hourly_share(100, 3, 60).value(), UInt64(34))
    assert_false(Bool(hourly_share(100, 0, 60)))
    assert_false(Bool(hourly_share(100, 1, 0)))
    assert_false(Bool(hourly_share(_max(), 1, 60)))
    assert_false(Bool(hourly_share(1, ~UInt32(0), _max())))
    assert_equal(upfront(_offering("USD")), UInt64(3147))
    var refused = False
    try:
        _ = upfront(_offering("EUR"))
    except e:
        refused = e == ApiError.Unreadable('capacity block cb-1 is priced in "EUR", not USD')
    assert_true(refused)


def test_a_block_fee_that_is_not_a_decimal_is_unreadable() raises:
    """A block whose fee is not a decimal of dollars is unreadable, as any
    other price text."""
    var offering = _offering("USD")
    offering.upfront_fee = "free"
    var refused = False
    try:
        _ = upfront(offering)
    except e:
        refused = e == ApiError.Unreadable('"free" is not a price in US dollars')
    assert_true(refused)


def _of(name: String) -> Optional[QuotaFamily]:
    return quota_family(InstanceType(name))


def _is(name: String, family: QuotaFamily) -> Bool:
    var found = _of(name)
    return Bool(found) and found.value() == family


def test_each_family_counts_against_its_documented_quota() raises:
    """Every row of the table is reached by a family that starts with its
    prefix and nothing longer, and the longest prefix wins where two rows
    start a name: `inf2` is Inf and `i4i` Standard, `dl1` is DL and `d3`
    Standard, `hpc7g` is HPC and `h1` Standard, `trn1` is Trn and `t3`
    Standard, `vt1` and `g5` are G and VT, `p6e-gb200` is P. A family no row
    starts has none. It catches a row that maps to another quota, or a match
    that takes the first prefix instead of the longest."""
    var rows = quota_rows()
    assert_equal(len(rows), 19)
    for row in rows:
        assert_true(_is(row.prefix + "9.large", row.family), row.prefix)
    assert_true(_is("inf2.xlarge", QuotaFamily.Inf))
    assert_true(_is("i4i.large", QuotaFamily.Standard))
    assert_true(_is("im4gn.large", QuotaFamily.Standard))
    assert_true(_is("dl1.24xlarge", QuotaFamily.Dl))
    assert_true(_is("d3.xlarge", QuotaFamily.Standard))
    assert_true(_is("hpc7g.16xlarge", QuotaFamily.Hpc))
    assert_true(_is("h1.2xlarge", QuotaFamily.Standard))
    assert_true(_is("trn1.32xlarge", QuotaFamily.Trn))
    assert_true(_is("t3.micro", QuotaFamily.Standard))
    assert_true(_is("vt1.3xlarge", QuotaFamily.GAndVt))
    assert_true(_is("g5.xlarge", QuotaFamily.GAndVt))
    assert_true(_is("p6e-gb200.36xlarge", QuotaFamily.P))
    assert_true(_is("u-6tb1.metal", QuotaFamily.HighMemory))
    assert_true(_is("x2idn.16xlarge", QuotaFamily.X))
    assert_true(_is("f2.12xlarge", QuotaFamily.F))
    assert_true(_is("p5", QuotaFamily.P))
    assert_false(Bool(_of("q1.large")))
    assert_false(Bool(_of("")))


def main() raises:
    test_decimal_dollars_become_cents_rounded_up()
    test_text_that_is_not_a_decimal_is_unreadable()
    test_a_price_given_twice_takes_the_higher()
    test_prices_are_listed_in_the_order_of_their_keys()
    test_a_block_price_is_spread_over_its_instance_hours()
    test_a_block_fee_that_is_not_a_decimal_is_unreadable()
    test_each_family_counts_against_its_documented_quota()
    print("test_price_quota: PASS")
