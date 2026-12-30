"""A machine of a series with a price for its vCPUs and none for its memory is
not priced."""

from std.testing import assert_false

from js_provider_gce.api import PurchaseKind
from js_provider_gce.model import MachineTypeName, Money, PricedItem, SeriesName, SkuPrice, UsageType
from js_provider_gce.model import AttachedAccelerator
from js_provider_gce.price import Prices


def test_a_machine_with_no_memory_price_is_not_priced() raises:
    var skus = List[SkuPrice]()
    skus.append(
        SkuPrice(
            item=PricedItem.Cores(SeriesName("n1")),
            usage=UsageType.OnDemand,
            unit_price=Money(currency="USD", units="0", nanos=31611000),
        )
    )
    var prices = Prices.read(skus)
    var cents = prices.hourly(
        MachineTypeName("n1-standard-4"),
        UInt32(4),
        UInt64(15) * 1024,
        Optional[AttachedAccelerator](),
        PurchaseKind.OnDemand,
    )
    assert_false(Bool(cents))


def main() raises:
    test_a_machine_with_no_memory_price_is_not_priced()
    print("test_price_edges: PASS")
