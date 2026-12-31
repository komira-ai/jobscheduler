# =============================================================================
# test_error.mojo: what a call or the settings can fail with, and the words of
# the calls: the cloud's error code, the classification of an answered error,
# the texts of every error, the names of the actions and of the purchase
# options.
#
# The port of the unit test of crates/js-provider-ec2/src/error.rs
# (only_the_not_found_code_is_a_not_found), of an_error_is_classified_by_its_code
# and of the texts and the purchase-option spellings of
# settings_are_checked_once_and_name_their_key (crates/js-provider-ec2/tests/
# catalog.rs), and of the_block_actions_carry_the_clouds_names
# (crates/js-provider-ec2/tests/offline/block.rs). The Rust `thiserror` text of
# each error is the text of `String(error)`.
#
# The API these tests assume (js_provider_ec2/error.mojo, api.mojo):
#   ErrorCode.new(code: String) -> ErrorCode          (never raises; drops every
#                                                      byte that is not printable
#                                                      ASCII, keeps 80)
#   ErrorCode.as_str(self) -> String
#   ApiError static constructors Throttled(code), Denied(code), Refused(code),
#     Transport(text), Unreadable(text), Incomplete(), Timeout(), NoCredential();
#     ApiError.answered(code: String) -> ApiError; code(self) -> Optional[ErrorCode];
#     is_not_found(self) -> Bool; is_throttled / is_denied / is_refused /
#     is_transport / is_unreadable / is_incomplete / is_timeout / is_no_credential.
#   CallError(action: Action, error: ApiError); SettingsError static constructors
#     Region(), NoPurchase(), Purchase(text), PurchaseTwice(text), BlockHours().
#   Action static constructors named as the Rust variants; name(self) -> String.
#   PurchaseKind OnDemand / Spot / CapacityBlock (comptime values);
#     name(self) -> String; PurchaseKind.parse(text) raises SettingsError;
#     purchase(self) -> js_elastic.Purchase.
# All of them are Equatable and Writable.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Purchase

from js_provider_ec2.api import Action, PurchaseKind
from js_provider_ec2.error import ApiError, CallError, ErrorCode, SettingsError


def _rep(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def _no_code(error: ApiError) -> Bool:
    return not Bool(error.code())


def _parse_refused(text: String) -> Optional[SettingsError]:
    try:
        _ = PurchaseKind.parse(text)
    except e:
        return Optional[SettingsError](e^)
    return Optional[SettingsError]()


def test_an_error_code_keeps_only_printable_ascii_and_at_most_80_characters() raises:
    """A code drops every space, control character and non-ASCII character,
    and is cut to 80 characters."""
    assert_equal(ErrorCode.new("Bad Codeé\n").as_str(), "BadCode")
    assert_equal(ErrorCode.new("RequestLimitExceeded").as_str(), "RequestLimitExceeded")
    assert_equal(ErrorCode.new("").as_str(), "")
    assert_equal(ErrorCode.new(" \t\n").as_str(), "")
    assert_equal(ErrorCode.new("InvalidInstanceID.NotFound").as_str(), "InvalidInstanceID.NotFound")
    assert_equal(ErrorCode.new(_rep("x", 100)).as_str(), _rep("x", 80))
    assert_equal(ErrorCode.new(_rep("x", 80)).as_str(), _rep("x", 80))
    assert_equal(ErrorCode.new(_rep("x", 79)).as_str(), _rep("x", 79))
    # The cut counts kept characters, not input characters.
    assert_equal(ErrorCode.new(_rep("x ", 100)).as_str(), _rep("x", 80))
    assert_equal(String(ErrorCode.new("AuthFailure")), "AuthFailure")
    assert_true(ErrorCode.new("a") == ErrorCode.new("a"))
    assert_true(ErrorCode.new("a") != ErrorCode.new("b"))


def test_a_throttle_code_is_throttled_with_its_code() raises:
    """Each of the three documented throttle codes is a throttle that carries
    the code."""
    var codes: List[String] = [
        "RequestLimitExceeded",
        "ThrottlingException",
        "TooManyRequestsException",
    ]
    for code in codes:
        var error = ApiError.answered(code)
        assert_true(error.is_throttled(), code)
        assert_false(error.is_denied(), code)
        assert_false(error.is_refused(), code)
        assert_equal(error.code().value().as_str(), code)
        assert_equal(String(error.code().value()), code)
        assert_true(error == ApiError.Throttled(ErrorCode.new(code)), code)


def test_a_denial_code_is_denied_with_its_code() raises:
    """Each of the five documented denial codes is a denial that carries the
    code."""
    var codes: List[String] = [
        "AuthFailure",
        "UnauthorizedOperation",
        "OptInRequired",
        "Blocked",
        "AccessDeniedException",
    ]
    for code in codes:
        var error = ApiError.answered(code)
        assert_true(error.is_denied(), code)
        assert_false(error.is_throttled(), code)
        assert_false(error.is_refused(), code)
        assert_equal(error.code().value().as_str(), code)
        assert_true(error == ApiError.Denied(ErrorCode.new(code)), code)


def test_any_other_code_is_refused_with_its_code() raises:
    """A code that is not a throttle or a denial is a refusal that carries the
    code; the class is chosen on the code as kept (printable ASCII), so a
    listed code with a space in it is still its class."""
    var other = ApiError.answered("InsufficientInstanceCapacity")
    assert_true(other.is_refused())
    assert_equal(other.code().value().as_str(), "InsufficientInstanceCapacity")
    var unlisted: List[String] = ["", "Throttling", "requestlimitexceeded", "SomethingNew"]
    for code in unlisted:
        assert_true(ApiError.answered(code).is_refused(), code)
    assert_true(ApiError.answered("Request Limit Exceeded").is_throttled())
    assert_true(ApiError.answered("Auth Failure").is_denied())
    assert_equal(ApiError.answered(_rep("y", 100)).code().value().as_str(), _rep("y", 80))


def test_an_error_with_no_code_says_so() raises:
    """A transport error, an unreadable answer, an incomplete one, a timeout
    and a missing credential carry no code and are not a not-found."""
    var codeless = List[ApiError]()
    codeless.append(ApiError.Transport(""))
    codeless.append(ApiError.Unreadable(""))
    codeless.append(ApiError.Incomplete())
    codeless.append(ApiError.Timeout())
    codeless.append(ApiError.NoCredential())
    for error in codeless:
        assert_true(_no_code(error))
        assert_false(error.is_not_found())
    assert_true(ApiError.Transport("x").is_transport())
    assert_true(ApiError.Unreadable("x").is_unreadable())
    assert_true(ApiError.Incomplete().is_incomplete())
    assert_true(ApiError.Timeout().is_timeout())
    assert_true(ApiError.NoCredential().is_no_credential())
    assert_false(ApiError.Timeout().is_incomplete())


def test_only_the_not_found_code_is_a_not_found() raises:
    """Only the answer `InvalidInstanceID.NotFound` is a not-found: not another
    code of the same family, not an error with no code; the timeout and the
    missing credential carry no code and print their own words."""
    assert_true(ApiError.answered("InvalidInstanceID.NotFound").is_not_found())
    assert_false(ApiError.answered("InvalidInstanceID.Malformed").is_not_found())
    assert_false(ApiError.answered("InvalidInstanceID.NotFound.Extra").is_not_found())
    assert_false(ApiError.answered("").is_not_found())
    assert_false(ApiError.Timeout().is_not_found())
    assert_false(ApiError.NoCredential().is_not_found())
    assert_false(ApiError.Incomplete().is_not_found())
    assert_equal(String(ApiError.Timeout()), "the call timed out")
    assert_equal(
        String(ApiError.NoCredential()),
        "no credential: set the provider-standard variables or give the machine an instance role",
    )


def test_every_error_prints_its_own_words() raises:
    """The text of each kind of error, by exact equality; no two kinds share
    their words, and the cloud's message text is never part of any."""
    var words = List[String]()
    words.append(String(ApiError.answered("RequestLimitExceeded")))
    words.append(String(ApiError.answered("AuthFailure")))
    words.append(String(ApiError.answered("InsufficientInstanceCapacity")))
    words.append(String(ApiError.Transport("connection reset")))
    words.append(String(ApiError.Unreadable("no <instancesSet> in the answer")))
    words.append(String(ApiError.Incomplete()))
    words.append(String(ApiError.Timeout()))
    words.append(String(ApiError.NoCredential()))
    assert_equal(words[0], "throttled (RequestLimitExceeded)")
    assert_equal(words[1], "denied (AuthFailure)")
    assert_equal(words[2], "refused (InsufficientInstanceCapacity)")
    assert_equal(words[3], "cannot talk to the cloud: connection reset")
    assert_equal(words[4], "the answer cannot be read: no <instancesSet> in the answer")
    assert_equal(words[5], "the answer is not complete")
    assert_equal(words[6], "the call timed out")
    assert_equal(
        words[7],
        "no credential: set the provider-standard variables or give the machine an instance role",
    )
    for i in range(len(words)):
        for j in range(i + 1, len(words)):
            assert_true(words[i] != words[j], words[i])


def test_a_call_error_names_its_action_and_its_error() raises:
    """A failed call of the catalog prints as `<action> failed: <error>`."""
    var failed = CallError(Action.DescribeInstanceTypes(), ApiError.Timeout())
    assert_equal(String(failed), "DescribeInstanceTypes failed: the call timed out")
    var denied = CallError(Action.GetProducts(), ApiError.answered("AccessDeniedException"))
    assert_equal(String(denied), "GetProducts failed: denied (AccessDeniedException)")
    assert_true(failed == CallError(Action.DescribeInstanceTypes(), ApiError.Timeout()))
    assert_true(failed != CallError(Action.GetProducts(), ApiError.Timeout()))
    assert_true(failed != CallError(Action.DescribeInstanceTypes(), ApiError.Incomplete()))


def test_every_settings_refusal_names_its_configuration_key() raises:
    """The text of each refusal of the settings, by exact equality."""
    assert_equal(
        String(SettingsError.Region()),
        "region: not a region code (lower-case letters, digits and '-', 1 to 32)",
    )
    assert_equal(String(SettingsError.NoPurchase()), "purchase: lists no purchase option")
    assert_equal(
        String(SettingsError.Purchase("x")),
        'purchase: "x" is not one of on-demand, spot, capacity-block',
    )
    assert_equal(String(SettingsError.PurchaseTwice("spot")), 'purchase: "spot" is listed twice')
    assert_equal(
        String(SettingsError.BlockHours()),
        "capacity_block_hours: capacity-block needs a length of at least one hour",
    )
    assert_true(SettingsError.Purchase("x") == SettingsError.Purchase("x"))
    assert_true(SettingsError.Purchase("x") != SettingsError.Purchase("y"))
    assert_true(SettingsError.Purchase("spot") != SettingsError.PurchaseTwice("spot"))
    assert_true(SettingsError.Region() != SettingsError.NoPurchase())


def test_the_actions_carry_the_clouds_names() raises:
    """Every action names itself as the cloud spells the API call, and prints
    the same."""
    var actions = List[Action]()
    var names = List[String]()
    actions.append(Action.DescribeInstanceTypes())
    names.append("DescribeInstanceTypes")
    actions.append(Action.DescribeInstanceTypeOfferings())
    names.append("DescribeInstanceTypeOfferings")
    actions.append(Action.GetProducts())
    names.append("GetProducts")
    actions.append(Action.DescribeSpotPriceHistory())
    names.append("DescribeSpotPriceHistory")
    actions.append(Action.GetServiceQuota())
    names.append("GetServiceQuota")
    actions.append(Action.DescribeCapacityBlockOfferings())
    names.append("DescribeCapacityBlockOfferings")
    actions.append(Action.RunInstances())
    names.append("RunInstances")
    actions.append(Action.DescribeInstances())
    names.append("DescribeInstances")
    actions.append(Action.TerminateInstances())
    names.append("TerminateInstances")
    actions.append(Action.PurchaseCapacityBlock())
    names.append("PurchaseCapacityBlock")
    actions.append(Action.DescribeCapacityReservations())
    names.append("DescribeCapacityReservations")
    for i in range(len(actions)):
        assert_equal(actions[i].name(), names[i])
        assert_equal(String(actions[i]), names[i])
        for j in range(i + 1, len(actions)):
            assert_true(actions[i] != actions[j], names[i])
    assert_true(Action.RunInstances() == Action.RunInstances())


def test_a_purchase_option_is_spelled_the_way_the_configuration_spells_it() raises:
    """Each purchase option names itself, parses back from its name and states
    the offer purchase it stands for; any other text is refused naming the
    text."""
    assert_equal(PurchaseKind.OnDemand.name(), "on-demand")
    assert_equal(PurchaseKind.Spot.name(), "spot")
    assert_equal(PurchaseKind.CapacityBlock.name(), "capacity-block")
    assert_true(PurchaseKind.parse("on-demand") == PurchaseKind.OnDemand)
    assert_true(PurchaseKind.parse("spot") == PurchaseKind.Spot)
    assert_true(PurchaseKind.parse("capacity-block") == PurchaseKind.CapacityBlock)
    assert_true(PurchaseKind.OnDemand.purchase() == Purchase.OnDemand())
    assert_true(PurchaseKind.Spot.purchase() == Purchase.Spot())
    assert_true(PurchaseKind.CapacityBlock.purchase() == Purchase.CapacityBlock())
    var bad: List[String] = ["", "reserved", "Spot", "on_demand", "capacity block"]
    for text in bad:
        var refused = _parse_refused(text)
        assert_true(Bool(refused), text)
        assert_true(refused.value() == SettingsError.Purchase(text), text)


def main() raises:
    test_an_error_code_keeps_only_printable_ascii_and_at_most_80_characters()
    test_a_throttle_code_is_throttled_with_its_code()
    test_a_denial_code_is_denied_with_its_code()
    test_any_other_code_is_refused_with_its_code()
    test_an_error_with_no_code_says_so()
    test_only_the_not_found_code_is_a_not_found()
    test_every_error_prints_its_own_words()
    test_a_call_error_names_its_action_and_its_error()
    test_every_settings_refusal_names_its_configuration_key()
    test_the_actions_carry_the_clouds_names()
    test_a_purchase_option_is_spelled_the_way_the_configuration_spells_it()
    print("test_error: PASS")
