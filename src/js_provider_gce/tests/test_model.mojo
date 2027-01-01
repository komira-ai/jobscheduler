# =============================================================================
# test_model.mojo: the records of the cloud's answers: project, region and
# zone names, the type names, and the priced items.
#
# The port of the Project and Zone half of
# settings_are_checked_once_and_name_their_key and the names at the end of
# an_error_is_classified_by_its_reason (crates/js-provider-gce/tests/
# settings.rs). The catalog-settings half is test_settings.mojo. The derives
# of `Ord` and `Eq` of the Rust records are the tests of ordering and equality
# below: the price table of the package is searched by them.
#
# Catches: a project or zone that accepts what the cloud refuses (or the
# reverse) at an edge, a region cut at the wrong dash, a name that is
# rewritten on its way through, and priced items that compare out of the order
# the price table assumes.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_provider_gce.error import SettingsError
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
    SeriesName,
    SkuPrice,
    UsageType,
    Zone,
)


def _rep(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def _project_refused(text: String) -> Optional[SettingsError]:
    try:
        _ = Project.new(text)
    except e:
        return Optional[SettingsError](e^)
    return Optional[SettingsError]()


def _zone_refused(text: String) -> Optional[SettingsError]:
    try:
        _ = Zone.new(text)
    except e:
        return Optional[SettingsError](e^)
    return Optional[SettingsError]()


def test_a_project_is_six_to_thirty_letters_digits_and_dashes() raises:
    """A project id is 6 to 30 lower-case letters, digits and `-`, starting
    with a letter and not ending with `-`; the edges 5 and 6, 30 and 31, a
    leading digit, a trailing dash, upper case and `_` are each decided
    where the cloud decides them, and a refusal is the project refusal."""
    var bad: List[String] = [
        "",
        "short",
        "1sample",
        "-sample",
        "sample-",
        "Sample-project",
        "sample_project",
        "sample.project",
        "sample project",
        "sämple-project",
        _rep("a", 31),
        _rep("a", 5),
    ]
    for text in bad:
        var refused = _project_refused(text)
        assert_true(Bool(refused), text)
        assert_true(refused.value() == SettingsError.Project(), text)
    var good: List[String] = [
        "sample",
        "a1-b2-c3",
        "sample-project",
        "a--b--c",
        _rep("a", 6),
        _rep("a", 30),
    ]
    for text in good:
        var project = Project.new(text)
        assert_equal(project.as_str(), text)
        assert_equal(String(project), text)


def test_a_zone_is_dashed_lower_case_words_of_at_most_63() raises:
    """A zone is lower-case words of letters and digits joined by single
    dashes with at least one dash, at most 63 characters: no dash, an empty
    word, a leading or trailing dash, upper case, `_` and 64 characters are
    each refused naming the text, and 63 is kept."""
    var bad: List[String] = [
        "",
        "zone",
        "Zone-a",
        "zone-A",
        "zone--a",
        "-zone-a",
        "zone-a-",
        "zone_one-a",
        "zone.one-a",
        "zone one-a",
        "-",
        _rep("z", 62) + "-a",
    ]
    for text in bad:
        var refused = _zone_refused(text)
        assert_true(Bool(refused), text)
        assert_true(refused.value() == SettingsError.Zone(text), text)
    var good: List[String] = ["a-b", "region-one-a", "us-central1-a", "a1-2b-3", _rep("z", 61) + "-a"]
    for text in good:
        var zone = Zone.new(text)
        assert_equal(zone.as_str(), text)
        assert_equal(String(zone), text)
    assert_equal(Zone.new(_rep("z", 61) + "-a").as_str().byte_length(), 63)


def test_a_zone_names_its_region() raises:
    """A zone's region is its name without the last dash and the word after
    it, and reads back as text and as its written form."""
    var named = Zone.new("us-sample1-b")
    assert_equal(named.as_str(), "us-sample1-b")
    assert_equal(String(named), "us-sample1-b")
    var region = named.region()
    assert_equal(region.as_str(), "us-sample1")
    assert_equal(String(region), "us-sample1")
    assert_equal(Zone.new("a-b").region().as_str(), "a")
    assert_equal(Zone.new("a-b-c-d").region().as_str(), "a-b-c")
    assert_true(Zone.new("region-one-a").region() == Zone.new("region-one-b").region())
    assert_true(Zone.new("region-one-a").region() != Zone.new("region-two-a").region())
    assert_true(Zone.new("region-one-a") == Zone.new("region-one-a"))
    assert_true(Zone.new("region-one-a") != Zone.new("region-one-b"))
    assert_true(Zone.new("region-one-a") < Zone.new("region-one-b"))


def test_names_read_back_as_written() raises:
    """The machine type, accelerator type and architecture names hand back
    the text they were made from and write it; the project reads back too."""
    var machine = MachineTypeName("a3-megagpu-8g")
    assert_equal(machine.as_str(), "a3-megagpu-8g")
    assert_equal(String(machine), "a3-megagpu-8g")
    var accelerator = AcceleratorTypeName("nvidia-l4")
    assert_equal(accelerator.as_str(), "nvidia-l4")
    assert_equal(String(accelerator), "nvidia-l4")
    var arch = ArchName("ARCHITECTURE_UNSPECIFIED")
    assert_equal(arch.as_str(), "ARCHITECTURE_UNSPECIFIED")
    assert_true(MachineTypeName("a") == MachineTypeName("a"))
    assert_true(MachineTypeName("a") != MachineTypeName("b"))
    assert_true(MachineTypeName("a") < MachineTypeName("b"))
    assert_true(AcceleratorTypeName("a") != AcceleratorTypeName("b"))
    assert_true(ArchName("X86_64") == ArchName("X86_64"))
    assert_true(ArchName("X86_64") != ArchName("ARM64"))
    assert_true(Project.new("sample-project") == Project.new("sample-project"))
    assert_true(Project.new("sample-project") != Project.new("sample-other"))
    assert_true(Project.new("sample-a") < Project.new("sample-b"))


def test_the_records_of_the_answers_are_equal_by_value() raises:
    """A machine type, an accelerator type, a money amount and a quota metric
    are equal when every field is, and differ when one field does (a count, an
    architecture present or absent, a quota usage present or absent)."""
    var accelerators = List[AttachedAccelerator]()
    accelerators.append(AttachedAccelerator(AcceleratorTypeName("nvidia-l4"), UInt32(1)))
    var same = MachineTypeInfo(
        name=MachineTypeName("g2-standard-4"),
        zone=Zone.new("region-one-a"),
        vcpus=UInt32(4),
        memory_mib=UInt64(16384),
        accelerators=accelerators.copy(),
        arch=Optional[ArchName](ArchName("X86_64")),
    )
    var twin = same.copy()
    assert_true(same == twin)
    var other_count = same.copy()
    other_count.accelerators = List[AttachedAccelerator]()
    other_count.accelerators.append(AttachedAccelerator(AcceleratorTypeName("nvidia-l4"), UInt32(2)))
    assert_true(same != other_count)
    var no_arch = same.copy()
    no_arch.arch = Optional[ArchName]()
    assert_true(same != no_arch)
    var other_zone = same.copy()
    other_zone.zone = Zone.new("region-one-b")
    assert_true(same != other_zone)
    var card = AcceleratorTypeInfo(
        name=AcceleratorTypeName("nvidia-tesla-t4"), zone=Zone.new("region-one-a"), max_per_instance=UInt32(4)
    )
    assert_true(card == card.copy())
    var more = card.copy()
    more.max_per_instance = UInt32(8)
    assert_true(card != more)
    assert_true(Money(currency="USD", units="2", nanos=Int32(500000000)) == Money("USD", "2", Int32(500000000)))
    assert_true(Money("USD", "2", Int32(0)) != Money("USD", "3", Int32(0)))
    assert_true(Money("USD", "2", Int32(0)) != Money("EUR", "2", Int32(0)))
    assert_true(Money("USD", "2", Int32(0)) != Money("USD", "2", Int32(1)))
    var with_usage = QuotaMetric(metric="CPUS", limit=UInt64(24), usage=Optional[UInt64](UInt64(3)))
    assert_true(with_usage == with_usage.copy())
    assert_true(with_usage != QuotaMetric("CPUS", UInt64(24), Optional[UInt64]()))
    assert_true(with_usage != QuotaMetric("CPUS", UInt64(25), Optional[UInt64](UInt64(3))))
    assert_true(with_usage != QuotaMetric("GPUS", UInt64(24), Optional[UInt64](UInt64(3))))


def test_prices_and_series_values_are_ordered_and_equal_by_value() raises:
    """Priced items order cores before memory before accelerators and, within
    one kind, by name; a usage type orders on-demand before preemptible; a
    series name orders by text; a sku price is equal when its item, usage and
    unit price are."""
    var n1 = SeriesName("n1")
    var n2 = SeriesName("n2")
    assert_true(n1 == SeriesName("n1"))
    assert_true(n1 != n2)
    assert_true(n1 < n2)
    var t4 = AcceleratorTypeName("nvidia-tesla-t4")
    var v100 = AcceleratorTypeName("nvidia-tesla-v100")
    var ascending = List[PricedItem]()
    ascending.append(PricedItem.Cores(SeriesName("n1")))
    ascending.append(PricedItem.Cores(SeriesName("n2")))
    ascending.append(PricedItem.Memory(SeriesName("n1")))
    ascending.append(PricedItem.Memory(SeriesName("n2")))
    ascending.append(PricedItem.Accelerator(t4))
    ascending.append(PricedItem.Accelerator(v100))
    for i in range(len(ascending)):
        assert_true(ascending[i] == ascending[i].copy(), String(i))
        for j in range(i + 1, len(ascending)):
            assert_true(ascending[i] < ascending[j], String(i) + " < " + String(j))
            assert_true(ascending[i] != ascending[j], String(i) + " != " + String(j))
            assert_false(ascending[j] < ascending[i], String(j) + " < " + String(i))
    assert_true(UsageType.OnDemand == UsageType.OnDemand)
    assert_true(UsageType.OnDemand != UsageType.Preemptible)
    assert_true(UsageType.OnDemand < UsageType.Preemptible)
    var price = SkuPrice(
        item=PricedItem.Cores(SeriesName("n1")),
        usage=UsageType.OnDemand,
        unit_price=Money("USD", "0", Int32(31611000)),
    )
    assert_true(price == price.copy())
    var spot = price.copy()
    spot.usage = UsageType.Preemptible
    assert_true(price != spot)
    var dearer = price.copy()
    dearer.unit_price = Money("USD", "0", Int32(31611001))
    assert_true(price != dearer)
    var memory = price.copy()
    memory.item = PricedItem.Memory(SeriesName("n1"))
    assert_true(price != memory)


def main() raises:
    test_a_project_is_six_to_thirty_letters_digits_and_dashes()
    test_a_zone_is_dashed_lower_case_words_of_at_most_63()
    test_a_zone_names_its_region()
    test_names_read_back_as_written()
    test_the_records_of_the_answers_are_equal_by_value()
    test_prices_and_series_values_are_ordered_and_equal_by_value()
    print("test_model: PASS")
