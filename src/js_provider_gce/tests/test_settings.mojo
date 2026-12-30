# =============================================================================
# test_settings.mojo: what each key of the catalog's settings accepts and
# refuses, checked once and naming its key.
#
# The port of the catalog-settings half of
# settings_are_checked_once_and_name_their_key (crates/js-provider-gce/tests/
# settings.rs). Its Project and Zone half is test_model.mojo, the texts of the
# refusals are test_error.mojo, the purchase words are test_error.mojo.
#
# The API these tests assume (js_provider_gce/catalog.mojo):
#   GceCatalogSettings.new(project: String, zones: List[String], purchase:
#     List[String], allowed_machine_types: Optional[List[String]]) raises
#     SettingsError -> GceCatalogSettings; Copyable, Equatable;
#     project(self) -> Project; zones(self) -> List[Zone]; purchase(self) ->
#     List[PurchaseKind]; allowed(self) -> Optional[List[MachineTypeName]]: the
#     names sorted ascending with no repeat (the Rust BTreeSet).
# The checks run in the order of the Rust function: the project, then each
# zone (a bad name, then a repeat), then each purchase word (an unknown word,
# then a repeat), and only then an empty zone list before an empty purchase
# list.
#
# Catches: an allow list that keeps a repeated name, a key that accepts what it should refuse or the reverse, a refusal
# that names another key or the wrong text, a repeated zone or purchase word
# that is merged instead of refused, and accessors that reorder what was
# configured.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_provider_gce.api import PurchaseKind
from js_provider_gce.catalog import GceCatalogSettings
from js_provider_gce.error import SettingsError
from js_provider_gce.model import MachineTypeName, Zone


comptime PROJECT = "sample-project"
comptime OTHER_ZONE = "region-two-a"


def _rep(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def _list(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item)
    return out^


def _zones() -> List[String]:
    return _list("region-one-a", "region-one-b", "region-one-c")


def _new(project: String, zones: List[String], purchase: List[String]) raises -> GceCatalogSettings:
    return GceCatalogSettings.new(project, zones, purchase, Optional[List[String]]())


def _refused(project: String, zones: List[String], purchase: List[String]) -> Optional[SettingsError]:
    try:
        _ = GceCatalogSettings.new(project, zones, purchase, Optional[List[String]]())
    except e:
        return Optional[SettingsError](e^)
    return Optional[SettingsError]()


def _is(found: Optional[SettingsError], want: SettingsError, what: String) raises:
    assert_true(Bool(found), what + ": a refusal is expected")
    assert_true(found.value() == want, what + ": " + String(found.value()))


def test_the_project_key_is_checked_first() raises:
    """A project that is not a project id (too short or long, a leading digit, a
    trailing `-`, upper case, `_`) is refused as the project, whatever else the
    settings hold; the ids that are one are kept as given."""
    var bad: List[String] = [
        "",
        "short",
        "1sample",
        "sample-",
        "Sample-project",
        "sample_project",
        _rep("a", 31),
    ]
    for project in bad:
        _is(_refused(project, _zones(), _list("spot")), SettingsError.Project(), project)
        _is(_refused(project, List[String](), List[String]()), SettingsError.Project(), "first: " + project)
    var good: List[String] = ["sample", "a1-b2-c3", _rep("a", 30)]
    for project in good:
        assert_equal(_new(project, _zones(), _list("spot")).project().as_str(), project)


def test_each_zone_is_a_zone_name_and_listed_once() raises:
    """A zone that is not a zone name (no `-`, upper case, an empty word, a
    leading or trailing `-`, `_`, too long) is refused naming the text, an empty
    list of zones is refused as no zone, and a zone listed twice is refused
    naming it, wherever the second one stands."""
    var bad: List[String] = ["", "zone", "Zone-a", "zone--a", "-zone-a", "zone-a-", "zone_one-a", _rep("z", 62) + "-a"]
    for name in bad:
        _is(_refused(PROJECT, _list(name), _list("spot")), SettingsError.Zone(name), "zone " + name)
        _is(_refused(PROJECT, _list("region-one-a", name), _list("spot")), SettingsError.Zone(name), "second " + name)
    _is(_refused(PROJECT, List[String](), _list("spot")), SettingsError.NoZone(), "no zone")
    _is(
        _refused(PROJECT, _list("region-one-a", "region-one-b", "region-one-a"), _list("spot")),
        SettingsError.ZoneTwice("region-one-a"),
        "a zone twice",
    )
    _is(
        _refused(PROJECT, _list("region-one-a", "region-one-a"), _list("spot")),
        SettingsError.ZoneTwice("region-one-a"),
        "two zones the same",
    )
    assert_equal(len(_new(PROJECT, _list(_rep("z", 61) + "-a"), _list("spot")).zones()), 1)


def test_each_purchase_word_is_known_and_listed_once() raises:
    """An empty purchase list is refused as no purchase option, a word that is
    not `on-demand` or `spot` (any other option the cloud sells, another case)
    is refused naming the word, and a word listed twice is refused naming it;
    an unknown word is found before an empty zone list and an empty zone list
    before an empty purchase list."""
    _is(_refused(PROJECT, _zones(), List[String]()), SettingsError.NoPurchase(), "no purchase")
    var unknown: List[String] = ["capacity-block", "reserved", "flex-start", "Spot", "on_demand", "", "ondemand"]
    for word in unknown:
        _is(_refused(PROJECT, _zones(), _list(word)), SettingsError.Purchase(word), "word " + word)
        _is(_refused(PROJECT, _zones(), _list("spot", word)), SettingsError.Purchase(word), "second " + word)
    _is(
        _refused(PROJECT, _zones(), _list("spot", "on-demand", "spot")),
        SettingsError.PurchaseTwice("spot"),
        "spot twice",
    )
    _is(
        _refused(PROJECT, _zones(), _list("on-demand", "on-demand")),
        SettingsError.PurchaseTwice("on-demand"),
        "on-demand twice",
    )
    _is(_refused(PROJECT, List[String](), _list("bogus")), SettingsError.Purchase("bogus"), "word before zones")
    _is(_refused(PROJECT, List[String](), List[String]()), SettingsError.NoZone(), "zones before purchase")


def test_the_accessors_keep_what_was_configured_in_its_order() raises:
    """A good settings answers its project, its zones and its purchase options
    in the order they were configured, and the allow list when there is one."""
    var kept = _new(PROJECT, _list("region-one-b", OTHER_ZONE), _list("spot", "on-demand"))
    assert_equal(kept.project().as_str(), PROJECT)
    assert_equal(String(kept.project()), PROJECT)
    var zones = kept.zones()
    assert_equal(len(zones), 2)
    assert_true(zones[0] == Zone.new("region-one-b"))
    assert_true(zones[1] == Zone.new(OTHER_ZONE))
    var purchase = kept.purchase()
    assert_equal(len(purchase), 2)
    assert_true(purchase[0] == PurchaseKind.Spot)
    assert_true(purchase[1] == PurchaseKind.OnDemand)
    assert_false(Bool(kept.allowed()))
    var one = _list("on-demand")
    assert_true(_new(PROJECT, _zones(), one).purchase()[0] == PurchaseKind.OnDemand)


def test_the_allow_list_is_kept_as_given_and_does_not_change_the_checks() raises:
    """An allow list is kept as a set of names (sorted, a name given twice kept
    once), an empty one is a list that allows nothing (not the absence of a
    list), and a refusal of any other key is the same with it."""
    var names = _list("n2-standard-4", "a2-highgpu-2g", "n2-standard-4")
    var settings = GceCatalogSettings.new(PROJECT, _zones(), _list("spot"), Optional[List[String]](names.copy()))
    var allowed = settings.allowed()
    assert_true(Bool(allowed))
    assert_equal(len(allowed.value()), 2)
    assert_true(allowed.value()[0] == MachineTypeName("a2-highgpu-2g"))
    assert_true(allowed.value()[1] == MachineTypeName("n2-standard-4"))
    var empty = GceCatalogSettings.new(PROJECT, _zones(), _list("spot"), Optional[List[String]](List[String]()))
    assert_true(Bool(empty.allowed()))
    assert_equal(len(empty.allowed().value()), 0)
    var refused = False
    try:
        _ = GceCatalogSettings.new(PROJECT, List[String](), _list("spot"), Optional[List[String]](names.copy()))
    except e:
        refused = e == SettingsError.NoZone()
    assert_true(refused)
    assert_true(
        _new(PROJECT, _zones(), _list("spot"))
        == GceCatalogSettings.new(PROJECT, _zones(), _list("spot"), Optional[List[String]]())
    )
    assert_true(_new(PROJECT, _zones(), _list("spot")) != _new(PROJECT, _zones(), _list("on-demand")))
    assert_true(_new(PROJECT, _zones(), _list("spot")) != settings)


def main() raises:
    test_the_project_key_is_checked_first()
    test_each_zone_is_a_zone_name_and_listed_once()
    test_each_purchase_word_is_known_and_listed_once()
    test_the_accessors_keep_what_was_configured_in_its_order()
    test_the_allow_list_is_kept_as_given_and_does_not_change_the_checks()
    print("test_settings: PASS")
