# =============================================================================
# test_error.mojo: what a call or the settings can fail with, and the words of
# the cloud's methods.
#
# The port of an_error_is_classified_by_its_reason
# (crates/js-provider-gce/tests/settings.rs), of
# only_the_clouds_reason_says_not_found_or_already_exists and
# the_launch_calls_carry_the_clouds_method_names
# (tests/offline/launch.rs), and of the error texts that tests/offline and
# tests/http assert in passing. An `ApiError` is one struct with a `kind` and
# a reason or text; a `SettingsError` is one struct whose static constructors
# carry the Rust variant names.
#
# Catches: a classification that reads message text or drops the reason, a
# "gone" read from a timeout, an error text that quotes the cloud, a settings
# refusal that does not name its key, and a method named in a log under
# another spelling than the cloud's.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Purchase

from js_provider_gce.api import Method, PurchaseKind
from js_provider_gce.error import ApiError, CallError, ErrorReason, SettingsError


def _rep(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def _purchase_refused(text: String) -> Optional[SettingsError]:
    try:
        _ = PurchaseKind.parse(text)
    except e:
        return Optional[SettingsError](e^)
    return Optional[SettingsError]()


def test_an_error_is_classified_by_its_reason() raises:
    """Each documented throttle reason is throttled, each denial reason is
    denied, any other reason is refused, and each keeps the reason it was
    given; an error that carries no reason says so."""
    var throttled: List[String] = ["rateLimitExceeded", "RATE_LIMIT_EXCEEDED"]
    for reason in throttled:
        assert_equal(ApiError.answered(reason).kind, ApiError.THROTTLED)
    var denied: List[String] = ["forbidden", "PERMISSION_DENIED", "authError", "UNAUTHENTICATED"]
    for reason in denied:
        assert_equal(ApiError.answered(reason).kind, ApiError.DENIED)
    var other = ApiError.answered("ZONE_RESOURCE_POOL_EXHAUSTED")
    assert_equal(other.kind, ApiError.REFUSED)
    assert_true(Bool(other.reason()))
    assert_equal(other.reason().value().as_str(), "ZONE_RESOURCE_POOL_EXHAUSTED")
    var listed: List[String] = ["rateLimitExceeded", "forbidden", "backendError"]
    for reason in listed:
        assert_equal(String(ApiError.answered(reason).reason().value()), reason)
    # A reason that is only listed in one case is not read in another.
    assert_equal(ApiError.answered("ratelimitexceeded").kind, ApiError.REFUSED)
    assert_equal(ApiError.answered("Forbidden").kind, ApiError.REFUSED)
    assert_equal(ApiError.answered("").kind, ApiError.REFUSED)
    var reasonless = List[ApiError]()
    reasonless.append(ApiError.Transport(""))
    reasonless.append(ApiError.Unreadable(""))
    reasonless.append(ApiError.Incomplete())
    reasonless.append(ApiError.Timeout())
    reasonless.append(ApiError.NoCredential())
    for error in reasonless:
        assert_false(Bool(error.reason()))


def test_a_reason_keeps_only_printable_ascii_up_to_eighty() raises:
    """A reason drops spaces, control characters and anything beyond ASCII,
    and is cut to 80 characters; a reason of exactly 80 is kept whole."""
    assert_equal(ErrorReason.new("bad reason é\n").as_str(), "badreason")
    assert_equal(ErrorReason.new(_rep("x", 100)).as_str().byte_length(), 80)
    assert_equal(ErrorReason.new(_rep("x", 80)).as_str(), _rep("x", 80))
    assert_equal(ErrorReason.new(_rep("x", 81)).as_str(), _rep("x", 80))
    assert_equal(ErrorReason.new("").as_str(), "")
    assert_equal(ErrorReason.new("a!~b").as_str(), "a!~b")
    assert_equal(String(ErrorReason.new("rateLimitExceeded")), "rateLimitExceeded")
    assert_true(ErrorReason.new("a") == ErrorReason.new("a"))
    assert_true(ErrorReason.new("a") != ErrorReason.new("b"))
    # The reason an answer gives is kept as a reason, not as message text.
    assert_equal(String(ApiError.answered("bad reason\n")), "refused (badreason)")


def test_only_the_clouds_reason_says_not_found_or_already_exists() raises:
    """Only an answer with the reason `notFound` is a not-found and only one
    with `alreadyExists` is an already-exists, whatever else the error says;
    a timeout, a missing credential, an incomplete answer and a text that
    merely holds the word are neither; `authError` and `UNAUTHENTICATED` are
    denials."""
    var missing = ApiError.answered("notFound")
    assert_true(missing.is_not_found())
    assert_false(missing.is_already_exists())
    var taken = ApiError.answered("alreadyExists")
    assert_true(taken.is_already_exists())
    assert_false(taken.is_not_found())
    var others = List[ApiError]()
    others.append(ApiError.Timeout())
    others.append(ApiError.NoCredential())
    others.append(ApiError.Incomplete())
    others.append(ApiError.Transport("notFound"))
    others.append(ApiError.Unreadable("alreadyExists"))
    others.append(ApiError.answered("rateLimitExceeded"))
    others.append(ApiError.answered("forbidden"))
    others.append(ApiError.answered("backendError"))
    for other in others:
        assert_false(other.is_not_found(), String(other))
        assert_false(other.is_already_exists(), String(other))
    assert_false(Bool(ApiError.Timeout().reason()))
    assert_false(Bool(ApiError.NoCredential().reason()))
    assert_equal(String(ApiError.Timeout()), "the call timed out")
    assert_equal(String(ApiError.NoCredential()), "no credential is available")
    var authn: List[String] = ["authError", "UNAUTHENTICATED"]
    for reason in authn:
        assert_equal(ApiError.answered(reason).kind, ApiError.DENIED, reason)


def test_each_api_error_is_written_as_its_words() raises:
    """Each error is written as the sentence of its kind, with the cloud's
    reason where it carries one and the client's own text where it carries
    one; two errors are equal when their kind and what they carry are."""
    assert_equal(String(ApiError.answered("rateLimitExceeded")), "throttled (rateLimitExceeded)")
    assert_equal(String(ApiError.answered("forbidden")), "denied (forbidden)")
    assert_equal(String(ApiError.answered("quotaExceeded")), "refused (quotaExceeded)")
    assert_equal(String(ApiError.Throttled(ErrorReason.new("x"))), "throttled (x)")
    assert_equal(String(ApiError.Denied(ErrorReason.new("y"))), "denied (y)")
    assert_equal(String(ApiError.Refused(ErrorReason.new("z"))), "refused (z)")
    assert_equal(String(ApiError.Transport("reset")), "cannot talk to the cloud: reset")
    assert_equal(String(ApiError.Unreadable("x is missing")), "the answer cannot be read: x is missing")
    assert_equal(String(ApiError.Incomplete()), "the answer is not complete")
    assert_equal(String(ApiError.Timeout()), "the call timed out")
    assert_equal(String(ApiError.NoCredential()), "no credential is available")
    assert_true(ApiError.Timeout() == ApiError.Timeout())
    assert_true(ApiError.Timeout() != ApiError.NoCredential())
    assert_true(ApiError.answered("a") == ApiError.answered("a"))
    assert_true(ApiError.answered("a") != ApiError.answered("b"))
    assert_true(ApiError.Transport("a") != ApiError.Unreadable("a"))
    assert_true(ApiError.Transport("a") != ApiError.Transport("b"))
    assert_true(ApiError.Throttled(ErrorReason.new("a")) != ApiError.Refused(ErrorReason.new("a")))


def test_a_call_error_names_the_method_then_the_error() raises:
    """A call error is written `<method> failed: <error>` with the cloud's
    spelling of the method."""
    var timed = CallError(Method.MachineTypes, ApiError.Timeout())
    assert_equal(String(timed), "machineTypes.aggregatedList failed: the call timed out")
    var denied = CallError(Method.Prices, ApiError.answered("forbidden"))
    assert_equal(String(denied), "services.skus.list failed: denied (forbidden)")
    var quota = CallError(Method.RegionQuotas, ApiError.Incomplete())
    assert_equal(String(quota), "regions.get failed: the answer is not complete")
    assert_true(timed.method == Method.MachineTypes)
    assert_true(timed.error == ApiError.Timeout())
    assert_true(timed == CallError(Method.MachineTypes, ApiError.Timeout()))
    assert_true(timed != CallError(Method.AcceleratorTypes, ApiError.Timeout()))
    assert_true(timed != CallError(Method.MachineTypes, ApiError.Incomplete()))


def test_settings_errors_name_their_key() raises:
    """Each settings refusal is written with the configuration key it is
    about, in the words the configuration's reader sees."""
    assert_equal(
        String(SettingsError.Project()),
        (
            "project: not a project id (6 to 30 lower-case letters, digits and '-', starting "
            "with a letter and not ending with '-')"
        ),
    )
    assert_equal(String(SettingsError.NoZone()), "zones: lists no zone")
    assert_equal(
        String(SettingsError.Zone("x")),
        "zones: \"x\" is not a zone name (a region name, '-' and a zone letter)",
    )
    assert_equal(String(SettingsError.ZoneTwice("x")), "zones: \"x\" is listed twice")
    assert_equal(String(SettingsError.NoPurchase()), "purchase: lists no purchase option")
    assert_equal(
        String(SettingsError.Purchase("x")),
        "purchase: \"x\" is not one of on-demand, spot",
    )
    assert_equal(String(SettingsError.PurchaseTwice("spot")), "purchase: \"spot\" is listed twice")
    assert_true(SettingsError.Zone("a") == SettingsError.Zone("a"))
    assert_true(SettingsError.Zone("a") != SettingsError.Zone("b"))
    assert_true(SettingsError.Zone("a") != SettingsError.ZoneTwice("a"))
    assert_true(SettingsError.Project() == SettingsError.Project())
    assert_true(SettingsError.Project() != SettingsError.NoZone())


def test_the_launch_calls_carry_the_clouds_method_names() raises:
    """Each launch call is named as the cloud spells its API method, as
    written by `name` and by the written form."""
    assert_equal(Method.InsertInstance.name(), "instances.insert")
    assert_equal(Method.GetInstance.name(), "instances.get")
    assert_equal(Method.DeleteInstance.name(), "instances.delete")
    assert_equal(Method.ListInstances.name(), "instances.aggregatedList")
    assert_equal(Method.GetOperation.name(), "zoneOperations.get")
    assert_equal(String(Method.InsertInstance), "instances.insert")
    assert_equal(String(Method.GetInstance), "instances.get")
    assert_equal(String(Method.DeleteInstance), "instances.delete")
    assert_equal(String(Method.ListInstances), "instances.aggregatedList")
    assert_equal(String(Method.GetOperation), "zoneOperations.get")


def test_the_catalog_calls_carry_the_clouds_method_names() raises:
    """Each catalog call is named as the cloud spells its API method, and no
    two calls share a name or a value."""
    assert_equal(Method.MachineTypes.name(), "machineTypes.aggregatedList")
    assert_equal(Method.AcceleratorTypes.name(), "acceleratorTypes.aggregatedList")
    assert_equal(Method.Prices.name(), "services.skus.list")
    assert_equal(Method.RegionQuotas.name(), "regions.get")
    assert_equal(String(Method.Prices), "services.skus.list")
    assert_true(Method.MachineTypes == Method.MachineTypes)
    assert_true(Method.MachineTypes != Method.AcceleratorTypes)
    assert_true(Method.InsertInstance != Method.GetInstance)


def test_purchase_kinds_parse_and_spell_both_ways() raises:
    """The two purchase options are spelled `on-demand` and `spot`, parse from
    exactly those words, and state the purchase of an offer; any other text,
    in another case or empty, is refused as a purchase naming the text."""
    assert_equal(PurchaseKind.OnDemand.name(), "on-demand")
    assert_equal(PurchaseKind.Spot.name(), "spot")
    assert_true(PurchaseKind.parse("on-demand") == PurchaseKind.OnDemand)
    assert_true(PurchaseKind.parse("spot") == PurchaseKind.Spot)
    assert_true(PurchaseKind.OnDemand != PurchaseKind.Spot)
    assert_true(PurchaseKind.OnDemand.purchase() == Purchase.OnDemand())
    assert_true(PurchaseKind.Spot.purchase() == Purchase.Spot())
    var bad: List[String] = ["", "Spot", "SPOT", "on_demand", "ondemand", " spot", "reserved"]
    for text in bad:
        var refused = _purchase_refused(text)
        assert_true(Bool(refused), text)
        assert_true(refused.value() == SettingsError.Purchase(text), text)


def main() raises:
    test_an_error_is_classified_by_its_reason()
    test_a_reason_keeps_only_printable_ascii_up_to_eighty()
    test_only_the_clouds_reason_says_not_found_or_already_exists()
    test_each_api_error_is_written_as_its_words()
    test_a_call_error_names_the_method_then_the_error()
    test_settings_errors_name_their_key()
    test_the_launch_calls_carry_the_clouds_method_names()
    test_the_catalog_calls_carry_the_clouds_method_names()
    test_purchase_kinds_parse_and_spell_both_ways()
    print("test_error: PASS")
